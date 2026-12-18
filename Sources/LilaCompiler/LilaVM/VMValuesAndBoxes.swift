// VMValuesAndBoxes.swift
//
// Runtime and compile-time VM value representation (`VMValue`), reflection
// descriptors, heap/region/sync/invocation/thread boxes, and `VMCallFrame`.

import Foundation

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

/// Per-instance region heap backing internal `link T` (`multiple mut ptr T`) nodes inside an `isolated object`.
/// Confined to the owning execution context (isolated objects are single-owner values, transferable only via `single ptr` moves).
public final class VMRegionHeap: @unchecked Sendable {
    private final class SlotEntry {
        var value: VMValue
        var alive: Bool
        init(value: VMValue) {
            self.value = value
            self.alive = true
        }
    }

    private var slots: [SlotEntry] = []
    public private(set) var allocationsSinceGC: Int = 0

    public init() {}

    public func allocate(_ value: VMValue) -> Int {
        let id = slots.count
        slots.append(SlotEntry(value: value))
        allocationsSinceGC += 1
        return id
    }

    public func readSlot(_ id: Int) throws -> VMValue {
        guard id >= 0 && id < slots.count && slots[id].alive else {
            throw LilaRuntimeError.invalidControlFlow("internal link target is no longer live")
        }
        return slots[id].value
    }

    public func readSlotIfAlive(_ id: Int) -> VMValue? {
        guard id >= 0 && id < slots.count && slots[id].alive else {
            return nil
        }
        return slots[id].value
    }

    public func writeSlot(_ id: Int, value: VMValue) throws {
        guard id >= 0 && id < slots.count && slots[id].alive else {
            throw LilaRuntimeError.invalidControlFlow("internal link target is no longer live")
        }
        slots[id].value = value
    }

    public func isAlive(_ id: Int) -> Bool {
        id >= 0 && id < slots.count && slots[id].alive
    }

    public func resetGCCounter() {
        allocationsSinceGC = 0
    }

    public func evictUnreachable(keeping reachable: Set<Int>) -> [VMValue] {
        var evicted: [VMValue] = []
        for (id, entry) in slots.enumerated() where entry.alive && !reachable.contains(id) {
            evicted.append(entry.value)
            entry.value = .void
            entry.alive = false
        }
        return evicted
    }

    public func disposeAll() -> [VMValue] {
        var evicted: [VMValue] = []
        for entry in slots where entry.alive {
            evicted.append(entry.value)
            entry.value = .void
            entry.alive = false
        }
        return evicted
    }
}

public struct VMRegionSlotRef: Equatable, Sendable {
    public let region: VMRegionHeap
    public let slotID: Int

    public static func == (lhs: VMRegionSlotRef, rhs: VMRegionSlotRef) -> Bool {
        lhs.region === rhs.region && lhs.slotID == rhs.slotID
    }
}

public indirect enum VMRef: @unchecked Sendable, Equatable {
    case frameReg(frame: VMCallFrame, reg: IRReg)
    case global(storage: VMGlobalStorage, id: IRGlobalID)
    case captureCell(VMCaptureCell)
    case heapBox(VMHeapBox)
    case regionSlot(VMRegionSlotRef)
    case syncBoxField(box: VMSynchronizedBox, fieldIndex: Int)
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
        case (.regionSlot(let a), .regionSlot(let b)):
            return a == b
        case (.syncBoxField(let b1, let i1), .syncBoxField(let b2, let i2)):
            return b1 === b2 && i1 == i2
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
    case regionSlot(VMRegionSlotRef)
    case ref(VMRef)

    public var asVMRef: VMRef {
        switch self {
        case .heapBox(let b): return .heapBox(b)
        case .regionSlot(let s): return .regionSlot(s)
        case .ref(let r): return r
        }
    }

    public static func == (lhs: VMPointerTarget, rhs: VMPointerTarget) -> Bool {
        switch (lhs, rhs) {
        case (.heapBox(let a), .heapBox(let b)):
            return a === b
        case (.regionSlot(let a), .regionSlot(let b)):
            return a == b
        case (.ref(let a), .ref(let b)):
            return a == b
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

    private func extendIfNeeded(to count: Int) {
        if values.count < count {
            let delta = count - values.count
            values.append(contentsOf: Array(repeating: nil, count: delta))
            moved.append(contentsOf: Array(repeating: false, count: delta))
        }
    }

    public func ensureCapacity(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        extendIfNeeded(to: count)
    }

    public func get(_ id: IRGlobalID) -> VMValue? {
        lock.lock()
        defer { lock.unlock() }
        guard id >= 0 && id < values.count else { return nil }
        return values[id]
    }

    public func snapshotValues() -> [VMValue] {
        lock.lock()
        defer { lock.unlock() }
        var result: [VMValue] = []
        for (idx, val) in values.enumerated() where !moved[idx] {
            if let val {
                result.append(val)
            }
        }
        return result
    }

    public func set(_ id: IRGlobalID, value: VMValue) {
        lock.lock()
        defer { lock.unlock() }
        extendIfNeeded(to: id + 1)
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
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'take'")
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
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'take'")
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
    case objectVal(typeID: IRTypeID, fields: [VMValue], region: VMRegionHeap? = nil)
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
        case (.objectVal(let t1, let f1, _), .objectVal(let t2, let f2, _)): return t1 == t2 && f1 == f2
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

    public static func equals(
        _ lhs: VMValue,
        _ rhs: VMValue,
        module: BytecodeModule,
        readRef: ((VMRef) -> VMValue)? = nil
    ) -> Bool {
        switch (lhs, rhs) {
        case (.objectVal(let t1, let f1, _), .objectVal(let t2, let f2, _)):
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
                        if !equals(a, b, module: module, readRef: readRef) { return false }
                    default:
                        return false
                    }
                }
                return true
            }
            if name.hasPrefix("\(LilaStdlibNames.slice)__mono<"),
               let bufIdx = module.objects[t1].fieldIndex(named: "buf"),
               let offIdx = module.objects[t1].fieldIndex(named: "offset"),
               let lenIdx = module.objects[t1].fieldIndex(named: "len"),
               case .int64(let off1) = f1[offIdx],
               case .int64(let off2) = f2[offIdx],
               case .int64(let len1) = f1[lenIdx],
               case .int64(let len2) = f2[lenIdx],
               case .pointer(_, let ptr1) = f1[bufIdx],
               case .pointer(_, let ptr2) = f2[bufIdx] {
                func extractBuf(_ target: VMPointerTarget) -> [VMValue?]? {
                    let val: VMValue?
                    switch target {
                    case .heapBox(let box): val = box.value
                    case .regionSlot(let s): val = s.region.readSlotIfAlive(s.slotID)
                    case .ref(let r): val = readRef?(r)
                    }
                    if case .buffer(let elems, _) = val { return elems }
                    return nil
                }
                if let b1 = extractBuf(ptr1), let b2 = extractBuf(ptr2) {
                    guard len1 == len2, len1 >= 0, off1 >= 0, off2 >= 0 else { return false }
                    let count = Int(len1)
                    let start1 = Int(off1)
                    let start2 = Int(off2)
                    guard start1 + count <= b1.count && start2 + count <= b2.count else { return false }
                    for i in 0..<count {
                        switch (b1[start1 + i], b2[start2 + i]) {
                        case (.none, .none): continue
                        case (.some(let a), .some(let b)):
                            if !equals(a, b, module: module, readRef: readRef) { return false }
                        default:
                            return false
                        }
                    }
                    return true
                }
            }
            return f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module, readRef: readRef) }

        case (.structVal(let t1, let f1), .structVal(let t2, let f2)):
            return t1 == t2 && f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module, readRef: readRef) }

        case (.unionVal(let t1, let v1, let f1), .unionVal(let t2, let v2, let f2)):
            return t1 == t2 && v1 == v2 && f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module, readRef: readRef) }

        case (.pointer(let k1, let target1), .pointer(let k2, let target2)) where k1.isLocal && k2.isLocal:
            func derefLocal(_ target: VMPointerTarget) -> VMValue? {
                switch target {
                case .heapBox(let box): return box.value
                case .regionSlot(let s): return s.region.readSlotIfAlive(s.slotID)
                case .ref(let r): return readRef?(r)
                }
            }
            if let v1 = derefLocal(target1), let v2 = derefLocal(target2) {
                return equals(v1, v2, module: module, readRef: readRef)
            }
            return target1 == target2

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
        case .objectVal(let tid, _, _), .syncObject(let tid, _): return tid < module.objects.count ? module.objects[tid].name : "Object"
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
            case .regionSlot(let s):
                let innerName = s.region.readSlotIfAlive(s.slotID)?.typeName(in: module) ?? "Any"
                return "\(kind.modifierDescription) \(innerName)"
            case .ref: return "\(kind.modifierDescription) Ref"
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
        case .objectVal(let tid, let fields, _):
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
            case .regionSlot(let s):
                return s.region.readSlotIfAlive(s.slotID)?.format(in: module, readRef: readRef) ?? "<link>"
            case .ref(let r):
                return readRef?(r).format(in: module, readRef: readRef) ?? "<ref>"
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
        func cmpFloat<T: FloatingPoint>(_ a: T, _ b: T) -> Int64 {
            if a == b { return 0 }
            if a.isNaN { return b.isNaN ? 0 : 1 }
            if b.isNaN { return -1 }
            return a < b ? -1 : 1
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
        case (.float32(let a), .float32(let b)): return cmpFloat(a, b)
        case (.float64(let a), .float64(let b)): return cmpFloat(a, b)
        case (.string(let a), .string(let b)): return cmp(a, b)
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
    public var pushedRegionCount: Int = 0

    // Return target metadata
    public let dstReg: IRReg?
    public let isDropFrame: Bool
    public let lazyGlobalID: IRGlobalID?
    public let invocationBorrowedDrops: [VMValue]

    public init(
        funcID: IRFuncID,
        function: BytecodeFunction,
        captures: [VMCaptureCell],
        dstReg: IRReg?,
        isDropFrame: Bool = false,
        lazyGlobalID: IRGlobalID? = nil,
        invocationBorrowedDrops: [VMValue] = []
    ) {
        self.funcID = funcID
        self.function = function
        self.registers = Array(repeating: .void, count: max(1, function.registerCount))
        self.captures = captures
        self.dstReg = dstReg
        self.isDropFrame = isDropFrame
        self.lazyGlobalID = lazyGlobalID
        self.invocationBorrowedDrops = invocationBorrowedDrops
    }
}

