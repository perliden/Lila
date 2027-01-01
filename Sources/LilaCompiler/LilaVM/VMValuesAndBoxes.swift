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

/// Task-transfer contract for the unchecked-`Sendable` VM value/box types below:
/// mutable boxes, cells, refs, and frames are owned by one task at a time and are
/// never accessed concurrently. Cross-task handoff is legal only by consuming a
/// one-shot invocation payload under `VMInvocationBox.lock` or by using the
/// lock-protected handles (`VMThreadHandleBox`, `VMSynchronizedBox`,
/// `VMGlobalStorage`); after handoff the sender must drop every alias to moved
/// boxes/cells/values. See `LilaVM.spawnUncheckedThread` for the runtime boundary.

/// Heap box for a `single ptr` allocation or invocation/thread payload.
/// Sendability is unchecked because the box is VM-task-confined: `value` and
/// `isCleanedUp` have no internal lock, so ownership may cross tasks only by a
/// unique move/consume and no two tasks may mutate the same box concurrently.
/// Shared state must be reached through lock-protected boxes stored inside it.
public final class VMHeapBox: @unchecked Sendable {
    public var value: VMValue
    public var isCleanedUp: Bool = false

    public init(_ value: VMValue) {
        self.value = value
    }
}

/// Stable identity shared by value copies of one VM buffer. Concurrent
/// read-modify-write updates through slices synchronize per buffer instead of
/// through a process-wide mutation lock.
public final class VMBufferIdentity: @unchecked Sendable {
    let lock = NSRecursiveLock()

    /// Shared immutable identity for zero-capacity buffers created without backing storage.
    static let empty = VMBufferIdentity()

    public init() {}
}

/// Shared mutable backing state for `MoveSlice<T>` ranges. Sendability is
/// unchecked because all slot reads/writes are serialized by `lock` and disjoint
/// ranges only drop their own slots.
public final class VMMoveRootBox: @unchecked Sendable {
    let lock = NSRecursiveLock()
    var elements: [VMValue?]
    var capacity: Int

    init(elements: [VMValue?], capacity: Int) {
        self.elements = elements
        self.capacity = capacity
    }

    /// Shared read-only root for empty MoveSlice ranges. No indexed operation can
    /// mutate it because cursor/end ranges over it are always empty.
    static let empty = VMMoveRootBox(elements: [], capacity: 0)
}

/// Mutable cell captured by a closure. Sendability is unchecked because cells
/// are task-confined and move (never share) with a closure/invocation payload;
/// after `VMInvocationBox.consume()` hands cells to a worker task, the sender
/// must not read or write them, so mutation stays single-task at all times.
public final class VMCaptureCell: @unchecked Sendable {
    public var value: VMValue

    public init(_ value: VMValue) {
        self.value = value
    }
}

/// Shared synchronized-object storage. Sendability is unchecked because `fields` is
/// guarded by `fieldsLock`; `monitor` implements the language lock protocol and is
/// itself thread-safe.
public final class VMSynchronizedBox: @unchecked Sendable {
    public let monitor = LilaReentrantMonitor()
    private let fieldsLock = NSLock()
    private var fields: [VMValue]

    public init(fields: [VMValue]) {
        self.fields = fields
    }

    public func getField(_ index: Int) throws -> VMValue {
        fieldsLock.lock()
        defer { fieldsLock.unlock() }
        guard fields.indices.contains(index) else {
            throw LilaRuntimeError.invalidControlFlow("synchronized object field index \(index) out of bounds")
        }
        return fields[index]
    }

    public func setField(_ index: Int, value: VMValue) throws {
        fieldsLock.lock()
        defer { fieldsLock.unlock() }
        guard fields.indices.contains(index) else {
            throw LilaRuntimeError.invalidControlFlow("synchronized object field index \(index) out of bounds")
        }
        fields[index] = value
    }

    /// Returns a consistent snapshot of field values for GC reachability scans.
    func snapshotFields() -> [VMValue] {
        fieldsLock.lock()
        defer { fieldsLock.unlock() }
        return fields
    }
}

/// One-shot invocation payload. Sendability is unchecked because all metadata is
/// immutable after init, the mutable `consumed` flag is guarded by `lock`, and
/// `consume()` is the single cross-task ownership-transfer point for the
/// task-confined `captures`/`args` payloads (at most one consumer ever receives
/// them).
public final class VMInvocationBox: @unchecked Sendable {
    public let funcID: IRFuncID
    private let captures: [VMCaptureCell]
    private let args: [VMValue]
    public let returnType: LilaType
    public let effects: LilaEffectSet
    private let lock = NSLock()
    private var consumed: Bool = false

    public var isPure: Bool { effects.isPure }

    public init(
        funcID: IRFuncID,
        captures: [VMCaptureCell],
        args: [VMValue],
        returnType: LilaType,
        effects: LilaEffectSet
    ) {
        self.funcID = funcID
        self.captures = captures
        self.args = args
        self.returnType = returnType
        self.effects = effects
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

    /// Snapshots payload roots while this invocation is still owned by the
    /// scanning VM. Once consumed, a worker task owns `captures`/`args`, so
    /// GC must not traverse their task-confined cells concurrently.
    func unconsumedPayloadForGC() -> (captures: [VMCaptureCell], args: [VMValue])? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        return (captures, args)
    }
}

/// Handle shared between the owning VM and a detached worker task. Sendability is
/// unchecked because the backing `task` and lifecycle `state` are guarded by `lock`.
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
        case .completed, .failed, .joined:
            return false
        }
    }

    public func markFailed(with error: Error) {
        lock.lock()
        defer { lock.unlock() }
        // Do not clobber terminal states (a detached or already-joined handle must
        // stay closed even if the worker task reports its failure afterwards).
        switch state {
        case .running, .joining:
            state = .failed(error)
            self.task = nil
        case .completed, .failed, .joined, .detached:
            break
        }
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
        case .joining, .joined, .detached:
            throw LilaRuntimeError.invalidControlFlow("thread handle already joined or detached")
        }
    }

    public func endJoin() {
        lock.lock()
        defer { lock.unlock() }
        // A failed join leaves `state == .failed`; mark the handle consumed just like
        // the immediate-error path in `beginJoin`.
        switch state {
        case .joining, .failed:
            state = .joined
        case .running, .completed, .joined, .detached:
            break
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
        case .joining, .failed, .joined, .detached:
            return nil
        }
    }

    /// Returns the completed result while this handle still owns it (before join/detach).
    func snapshotCompletedValue() -> VMValue? {
        lock.lock()
        defer { lock.unlock() }
        if case .completed(let value) = state {
            return value
        }
        return nil
    }
}

/// Per-instance region heap backing internal `link T` (`multiple mut ptr T`) nodes inside an `isolated object`.
/// Sendability is unchecked because the heap is confined to the owning execution context (isolated objects are
/// single-owner values, transferable only via `single ptr` moves), so slot/GC state is never shared concurrently.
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

    private func slotIfAlive(_ id: Int) -> SlotEntry? {
        guard id >= 0 && id < slots.count else { return nil }
        let entry = slots[id]
        return entry.alive ? entry : nil
    }

    private func requireLiveSlot(_ id: Int) throws -> SlotEntry {
        guard let entry = slotIfAlive(id) else {
            throw LilaRuntimeError.invalidControlFlow("internal link target is no longer live")
        }
        return entry
    }

    public func allocate(_ value: VMValue) -> Int {
        let id = slots.count
        slots.append(SlotEntry(value: value))
        allocationsSinceGC += 1
        return id
    }

    public func readSlot(_ id: Int) throws -> VMValue {
        return try requireLiveSlot(id).value
    }

    public func readSlotIfAlive(_ id: Int) -> VMValue? {
        return slotIfAlive(id)?.value
    }

    public func writeSlot(_ id: Int, value: VMValue) throws {
        let slot = try requireLiveSlot(id)
        slot.value = value
    }

    public func isAlive(_ id: Int) -> Bool {
        slotIfAlive(id) != nil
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

/// Reference into VM-owned storage (frame registers, globals, capture cells, heap
/// boxes, or region slots). Sendability is unchecked because refs stay confined to
/// the owning VM task for their whole lifetime; `frameReg` refs in particular
/// alias a frame owned by that task and must never be retained or dereferenced
/// from another task.
public indirect enum VMRef: @unchecked Sendable, Equatable {
    case frameReg(frame: VMCallFrame, reg: IRReg)
    case global(storage: VMGlobalStorage, id: IRGlobalID)
    case captureCell(VMCaptureCell)
    case heapBox(VMHeapBox)
    case regionSlot(VMRegionSlotRef)
    case syncBoxField(box: VMSynchronizedBox, fieldIndex: Int)
    case field(parent: VMRef, fieldIndex: Int)
    case bufferElement(parent: VMRef, index: Int)
    case moveRootElement(box: VMMoveRootBox, index: Int)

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
        case (.moveRootElement(let b1, let i1), .moveRootElement(let b2, let i2)):
            return b1 === b2 && i1 == i2
        default:
            return false
        }
    }
}

/// Target of a VM pointer. Sendability is unchecked for the same reason as `VMRef`:
/// targets are task-confined, and any cross-task payload moves through a unique
/// `single ptr`/one-shot invocation handoff rather than concurrent aliasing.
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

/// Shared global variable table. Sendability is unchecked because `values` and
/// `moved` are guarded by `lock` (spawned threads may share one storage instance).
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

    /// Caller must hold `lock`.
    private func unmovedValue(_ id: IRGlobalID, name: String) throws -> VMValue {
        guard id >= 0 && id < values.count, let value = values[id] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard !moved[id] else {
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'take'")
        }
        return value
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
        let value = try unmovedValue(id, name: name)
        moved[id] = true
        return value
    }

    public func markMoved(_ id: IRGlobalID, name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        _ = try unmovedValue(id, name: name)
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

/// Runtime/comptime VM value. Sendability is unchecked because payloads include
/// task-confined mutable boxes (`VMHeapBox`, `VMCaptureCell`, `VMInvocationBox`,
/// ...). Moving a value across tasks is valid only under VM ownership/move rules:
/// scalar payloads copy freely, lock-protected handles (`VMSynchronizedBox`,
/// `VMThreadHandleBox`, `VMGlobalStorage`) share safely, and task-confined pointers,
/// closures, captures, and refs transfer only as unique moved/consumed payloads.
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
    case buffer(elements: [VMValue?], capacity: Int, identity: VMBufferIdentity = VMBufferIdentity())
    case moveRoot(VMMoveRootBox)
    case channelHandle(VMChannelHandleBox)
    case pipeControlHandle(VMPipeControlBox)
    case pendingHandle(VMParallelTaskBox)
    case function(funcID: IRFuncID)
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
    case methodReference(String)

    private static func dereferencePointerTarget(
        _ target: VMPointerTarget,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> VMValue? {
        switch target {
        case .heapBox(let box): return box.value
        case .regionSlot(let s): return s.region.readSlotIfAlive(s.slotID)
        case .ref(let r): return try readRef?(r)
        }
    }

    private static func dereferencedFieldValue(
        _ value: VMValue,
        module: BytecodeModule,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> VMValue {
        switch value {
        case .pointer(let kind, let target):
            switch target {
            case .heapBox(let box):
                return box.value
            case .regionSlot(let slot):
                guard let resolved = slot.region.readSlotIfAlive(slot.slotID) else {
                    throw LilaRuntimeError.invalidControlFlow(
                        "\(kind.modifierDescription) pointer targets reclaimed storage"
                    )
                }
                return resolved
            case .ref(let ref):
                guard let readRef else {
                    throw LilaRuntimeError.invalidControlFlow(
                        "cannot dereference \(kind.modifierDescription) pointer without frame context"
                    )
                }
                return try readRef(ref)
            }
        case .ref(let ref):
            guard let readRef else {
                throw LilaRuntimeError.invalidControlFlow("cannot read Ref value without frame context")
            }
            return try readRef(ref)
        default:
            return value
        }
    }

    private static func bufferFieldValue(
        _ value: VMValue,
        module: BytecodeModule,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> (elements: [VMValue?], capacity: Int) {
        let resolved = try dereferencedFieldValue(value, module: module, readRef: readRef)
        switch resolved {
        case .buffer(let elements, let capacity, _):
            return (elements, capacity)
        case .pointer, .ref:
            return try bufferFieldValue(resolved, module: module, readRef: readRef)
        default:
            throw LilaRuntimeError.typeMismatch(
                expected: "buffer-backed field",
                actual: resolved.typeName(in: module)
            )
        }
    }

    private static func stringFieldValue(
        _ value: VMValue,
        module: BytecodeModule,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        let resolved = try dereferencedFieldValue(value, module: module, readRef: readRef)
        switch resolved {
        case .string(let text):
            return text
        case .pointer, .ref:
            return try stringFieldValue(resolved, module: module, readRef: readRef)
        default:
            throw LilaRuntimeError.typeMismatch(
                expected: "String-backed field",
                actual: resolved.typeName(in: module)
            )
        }
    }

    private static func requireFieldIndex(
        _ index: Int?,
        field: String,
        layoutName: String
    ) throws -> Int {
        guard let index else {
            throw LilaRuntimeError.invalidControlFlow(
                "malformed layout '\(layoutName)': missing required field '\(field)'"
            )
        }
        return index
    }

    private static func requireFieldValue(
        _ fields: [VMValue],
        at index: Int,
        layoutName: String,
        field: String
    ) throws -> VMValue {
        guard index >= 0 && index < fields.count else {
            throw LilaRuntimeError.invalidControlFlow(
                "layout '\(layoutName)' field '\(field)' index \(index) out of bounds for \(fields.count) values"
            )
        }
        return fields[index]
    }

    private static func requireInt64Field(
        _ value: VMValue,
        field: String,
        layoutName: String,
        module: BytecodeModule
    ) throws -> Int64 {
        guard case .int64(let intValue) = value else {
            throw LilaRuntimeError.typeMismatch(
                expected: "Int64 field '\(field)' of \(layoutName)",
                actual: value.typeName(in: module)
            )
        }
        return intValue
    }

    private static func sliceSubrange(
        offset: Int64,
        length: Int64,
        elementCount: Int
    ) -> Range<Int>? {
        guard offset >= 0, length >= 0,
              offset <= Int64(elementCount),
              length <= Int64(elementCount) - offset else {
            return nil
        }
        let start = Int(offset)
        return start..<(start + Int(length))
    }

    private static func stringSliceSubrange(
        offset: Int64,
        length: Int64,
        base: String
    ) -> Range<String.UTF8View.Index>? {
        let byteCount = base.utf8.count
        guard offset >= 0, length >= 0,
              offset <= Int64(byteCount),
              length <= Int64(byteCount) - offset else {
            return nil
        }
        let start = base.utf8.index(base.utf8.startIndex, offsetBy: Int(offset))
        let end = base.utf8.index(start, offsetBy: Int(length))
        return start..<end
    }

    private static func equalsObject(
        typeID1 t1: IRTypeID,
        typeID2 t2: IRTypeID,
        fields1 f1: [VMValue],
        fields2 f2: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> Bool {
        guard t1 == t2 else { return false }
        if let info = metadata.objectInfo(for: t1) {
            switch info.displayKind {
            case .array(let storageField, let lenField, _):
                let storageIdx = try requireFieldIndex(storageField, field: "storage", layoutName: info.name)
                let lenIdx = try requireFieldIndex(lenField, field: "len", layoutName: info.name)
                let len1 = try requireInt64Field(
                    requireFieldValue(f1, at: lenIdx, layoutName: info.name, field: "len"),
                    field: "len", layoutName: info.name, module: module
                )
                let len2 = try requireInt64Field(
                    requireFieldValue(f2, at: lenIdx, layoutName: info.name, field: "len"),
                    field: "len", layoutName: info.name, module: module
                )
                guard len1 == len2, len1 >= 0 else { return false }
                let buf1 = try bufferFieldValue(
                    requireFieldValue(f1, at: storageIdx, layoutName: info.name, field: "storage"),
                    module: module, readRef: readRef
                ).elements
                let buf2 = try bufferFieldValue(
                    requireFieldValue(f2, at: storageIdx, layoutName: info.name, field: "storage"),
                    module: module, readRef: readRef
                ).elements
                guard let range = sliceSubrange(offset: 0, length: len1, elementCount: min(buf1.count, buf2.count)) else {
                    return false
                }
                for i in range {
                    switch (buf1[i], buf2[i]) {
                    case (.none, .none): continue
                    case (.some(let a), .some(let b)):
                        if try !equals(a, b, module: module, metadata: metadata, readRef: readRef) { return false }
                    default:
                        return false
                    }
                }
                return true

            case .slice(let bufField, let offField, let lenField),
                 .mutSlice(let bufField, let offField, let lenField):
                let bufIdx = try requireFieldIndex(bufField, field: "buf", layoutName: info.name)
                let offIdx = try requireFieldIndex(offField, field: "offset", layoutName: info.name)
                let lenIdx = try requireFieldIndex(lenField, field: "len", layoutName: info.name)
                let off1 = try requireInt64Field(
                    requireFieldValue(f1, at: offIdx, layoutName: info.name, field: "offset"),
                    field: "offset", layoutName: info.name, module: module
                )
                let off2 = try requireInt64Field(
                    requireFieldValue(f2, at: offIdx, layoutName: info.name, field: "offset"),
                    field: "offset", layoutName: info.name, module: module
                )
                let len1 = try requireInt64Field(
                    requireFieldValue(f1, at: lenIdx, layoutName: info.name, field: "len"),
                    field: "len", layoutName: info.name, module: module
                )
                let len2 = try requireInt64Field(
                    requireFieldValue(f2, at: lenIdx, layoutName: info.name, field: "len"),
                    field: "len", layoutName: info.name, module: module
                )
                guard len1 == len2 else { return false }
                let b1 = try bufferFieldValue(
                    requireFieldValue(f1, at: bufIdx, layoutName: info.name, field: "buf"),
                    module: module, readRef: readRef
                ).elements
                let b2 = try bufferFieldValue(
                    requireFieldValue(f2, at: bufIdx, layoutName: info.name, field: "buf"),
                    module: module, readRef: readRef
                ).elements
                guard let range1 = sliceSubrange(offset: off1, length: len1, elementCount: b1.count),
                      let range2 = sliceSubrange(offset: off2, length: len2, elementCount: b2.count) else {
                    return false
                }
                for (i, j) in zip(range1, range2) {
                    switch (b1[i], b2[j]) {
                    case (.none, .none): continue
                    case (.some(let a), .some(let b)):
                        if try !equals(a, b, module: module, metadata: metadata, readRef: readRef) { return false }
                    default:
                        return false
                    }
                }
                return true

            case .stringSlice(let baseField, let offField, let lenField):
                let baseIdx = try requireFieldIndex(baseField, field: "base", layoutName: info.name)
                let offIdx = try requireFieldIndex(offField, field: "byteOffset", layoutName: info.name)
                let lenIdx = try requireFieldIndex(lenField, field: "byteLength", layoutName: info.name)
                let base1 = try stringFieldValue(
                    requireFieldValue(f1, at: baseIdx, layoutName: info.name, field: "base"),
                    module: module, readRef: readRef
                )
                let base2 = try stringFieldValue(
                    requireFieldValue(f2, at: baseIdx, layoutName: info.name, field: "base"),
                    module: module, readRef: readRef
                )
                let off1 = try requireInt64Field(
                    requireFieldValue(f1, at: offIdx, layoutName: info.name, field: "byteOffset"),
                    field: "byteOffset", layoutName: info.name, module: module
                )
                let off2 = try requireInt64Field(
                    requireFieldValue(f2, at: offIdx, layoutName: info.name, field: "byteOffset"),
                    field: "byteOffset", layoutName: info.name, module: module
                )
                let len1 = try requireInt64Field(
                    requireFieldValue(f1, at: lenIdx, layoutName: info.name, field: "byteLength"),
                    field: "byteLength", layoutName: info.name, module: module
                )
                let len2 = try requireInt64Field(
                    requireFieldValue(f2, at: lenIdx, layoutName: info.name, field: "byteLength"),
                    field: "byteLength", layoutName: info.name, module: module
                )
                guard len1 == len2,
                      let range1 = stringSliceSubrange(offset: off1, length: len1, base: base1),
                      let range2 = stringSliceSubrange(offset: off2, length: len2, base: base2) else {
                    return false
                }
                return base1.utf8[range1].elementsEqual(base2.utf8[range2])

            case .fixedArray, .regular:
                break
            }
        }
        guard f1.count == f2.count else { return false }
        for (a, b) in zip(f1, f2) {
            if try !equals(a, b, module: module, metadata: metadata, readRef: readRef) { return false }
        }
        return true
    }

    private func formatFieldList(
        _ fields: [VMValue],
        fieldNames: [String],
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        let pairs = zip(fieldNames, fields).sorted { $0.0 < $1.0 }
        var parts: [String] = []
        parts.reserveCapacity(pairs.count)
        for (name, value) in pairs {
            parts.append("\(name): \(try value.format(in: module, metadata: metadata, readRef: readRef))")
        }
        return parts.joined(separator: ", ")
    }

    private func formatStruct(
        typeID tid: IRTypeID,
        fields: [VMValue],
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        guard let info = metadata.structInfo(for: tid) else {
            throw LilaRuntimeError.invalidControlFlow("invalid struct type id \(tid) while formatting value")
        }
        switch info.displayKind {
        case .tuple:
            var parts: [String] = []
            parts.reserveCapacity(fields.count)
            for value in fields {
                parts.append(try value.format(in: module, metadata: metadata, readRef: readRef))
            }
            return "(\(parts.joined(separator: ", ")))"
        case .range(let startField, let endField):
            let startIdx = try Self.requireFieldIndex(startField, field: "start", layoutName: info.name)
            let endIdx = try Self.requireFieldIndex(endField, field: "end", layoutName: info.name)
            let start = try Self.requireFieldValue(fields, at: startIdx, layoutName: info.name, field: "start")
            let end = try Self.requireFieldValue(fields, at: endIdx, layoutName: info.name, field: "end")
            return "\(try start.format(in: module, metadata: metadata, readRef: readRef))..<\(try end.format(in: module, metadata: metadata, readRef: readRef))"
        case .closedRange(let startField, let endField):
            let startIdx = try Self.requireFieldIndex(startField, field: "start", layoutName: info.name)
            let endIdx = try Self.requireFieldIndex(endField, field: "end", layoutName: info.name)
            let start = try Self.requireFieldValue(fields, at: startIdx, layoutName: info.name, field: "start")
            let end = try Self.requireFieldValue(fields, at: endIdx, layoutName: info.name, field: "end")
            return "\(try start.format(in: module, metadata: metadata, readRef: readRef))..\(try end.format(in: module, metadata: metadata, readRef: readRef))"
        case .regular:
            let str = try formatFieldList(
                fields,
                fieldNames: info.fieldNames,
                in: module,
                metadata: metadata,
                readRef: readRef
            )
            return "\(info.name)(\(str))"
        }
    }

    private func formatSliceObject(
        _ info: VMObjectTypeInfo,
        fields: [VMValue],
        bufferField: Int?,
        offsetField: Int?,
        lengthField: Int?,
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        let bufIdx = try Self.requireFieldIndex(bufferField, field: "buf", layoutName: info.name)
        let offIdx = try Self.requireFieldIndex(offsetField, field: "offset", layoutName: info.name)
        let lenIdx = try Self.requireFieldIndex(lengthField, field: "len", layoutName: info.name)
        let bufVal = try Self.requireFieldValue(fields, at: bufIdx, layoutName: info.name, field: "buf")
        let offsetVal = try Self.requireFieldValue(fields, at: offIdx, layoutName: info.name, field: "offset")
        let lenVal = try Self.requireFieldValue(fields, at: lenIdx, layoutName: info.name, field: "len")
        let offset = try Self.requireInt64Field(offsetVal, field: "offset", layoutName: info.name, module: module)
        let length = try Self.requireInt64Field(lenVal, field: "len", layoutName: info.name, module: module)
        let elems = try Self.bufferFieldValue(bufVal, module: module, readRef: readRef).elements
        guard let range = Self.sliceSubrange(offset: offset, length: length, elementCount: elems.count) else {
            throw LilaRuntimeError.invalidControlFlow(
                "layout '\(info.name)' has out-of-range active window offset=\(offset) len=\(length) for \(elems.count) elements"
            )
        }
        var parts: [String] = []
        parts.reserveCapacity(range.count)
        for i in range {
            if let elem = elems[i] {
                parts.append(try elem.format(in: module, metadata: metadata, readRef: readRef))
            } else {
                parts.append("<uninit>")
            }
        }
        return "[\(parts.joined(separator: ", "))]"
    }

    private func formatStringSliceObject(
        _ info: VMObjectTypeInfo,
        fields: [VMValue],
        baseField: Int?,
        byteOffsetField: Int?,
        byteLengthField: Int?,
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        let baseIdx = try Self.requireFieldIndex(baseField, field: "base", layoutName: info.name)
        let offIdx = try Self.requireFieldIndex(byteOffsetField, field: "byteOffset", layoutName: info.name)
        let lenIdx = try Self.requireFieldIndex(byteLengthField, field: "byteLength", layoutName: info.name)
        let baseVal = try Self.requireFieldValue(fields, at: baseIdx, layoutName: info.name, field: "base")
        let offVal = try Self.requireFieldValue(fields, at: offIdx, layoutName: info.name, field: "byteOffset")
        let lenVal = try Self.requireFieldValue(fields, at: lenIdx, layoutName: info.name, field: "byteLength")
        let base = try Self.stringFieldValue(baseVal, module: module, readRef: readRef)
        let offset = try Self.requireInt64Field(offVal, field: "byteOffset", layoutName: info.name, module: module)
        let length = try Self.requireInt64Field(lenVal, field: "byteLength", layoutName: info.name, module: module)
        guard let range = Self.stringSliceSubrange(offset: offset, length: length, base: base) else {
            throw LilaRuntimeError.invalidControlFlow(
                "layout '\(info.name)' has out-of-range byte window offset=\(offset) length=\(length) for \(base.utf8.count) UTF-8 bytes"
            )
        }
        return String(decoding: base.utf8[range], as: UTF8.self)
    }

    private func formatObject(
        typeID tid: IRTypeID,
        fields: [VMValue],
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)?
    ) throws -> String {
        guard let info = metadata.objectInfo(for: tid) else {
            throw LilaRuntimeError.invalidControlFlow("invalid object type id \(tid) while formatting value")
        }
        switch info.displayKind {
        case .array(let storageField, let lenField, _):
            let storageIdx = try Self.requireFieldIndex(storageField, field: "storage", layoutName: info.name)
            let lenIdx = try Self.requireFieldIndex(lenField, field: "len", layoutName: info.name)
            let lenVal = try Self.requireFieldValue(fields, at: lenIdx, layoutName: info.name, field: "len")
            let storageVal = try Self.requireFieldValue(fields, at: storageIdx, layoutName: info.name, field: "storage")
            let len = try Self.requireInt64Field(lenVal, field: "len", layoutName: info.name, module: module)
            let elems = try Self.bufferFieldValue(storageVal, module: module, readRef: readRef).elements
            let count = max(0, min(Int(len), elems.count))
            var parts: [String] = []
            parts.reserveCapacity(count)
            for i in 0..<count {
                if let elem = elems[i] {
                    parts.append(try elem.format(in: module, metadata: metadata, readRef: readRef))
                } else {
                    parts.append("<uninit>")
                }
            }
            return "[\(parts.joined(separator: ", "))]"

        case .fixedArray(let storageField):
            let storageIdx = try Self.requireFieldIndex(storageField, field: "storage", layoutName: info.name)
            let storageVal = try Self.requireFieldValue(fields, at: storageIdx, layoutName: info.name, field: "storage")
            let elems = try Self.bufferFieldValue(storageVal, module: module, readRef: readRef).elements
            var parts: [String] = []
            parts.reserveCapacity(elems.count)
            for elem in elems {
                if let elem {
                    parts.append(try elem.format(in: module, metadata: metadata, readRef: readRef))
                } else {
                    parts.append("<uninit>")
                }
            }
            return "[\(parts.joined(separator: ", "))]"

        case .slice(let bufField, let offField, let lenField),
             .mutSlice(let bufField, let offField, let lenField):
            return try formatSliceObject(
                info,
                fields: fields,
                bufferField: bufField,
                offsetField: offField,
                lengthField: lenField,
                in: module,
                metadata: metadata,
                readRef: readRef
            )

        case .stringSlice(let baseField, let offField, let lenField):
            return try formatStringSliceObject(
                info,
                fields: fields,
                baseField: baseField,
                byteOffsetField: offField,
                byteLengthField: lenField,
                in: module,
                metadata: metadata,
                readRef: readRef
            )

        case .regular:
            let str = try formatFieldList(
                fields,
                fieldNames: info.fieldNames,
                in: module,
                metadata: metadata,
                readRef: readRef
            )
            return "\(info.name)(\(str))"
        }
    }

    private func strippedFunctionName(_ fid: IRFuncID, in module: BytecodeModule) -> String {
        guard fid >= 0 && fid < module.functions.count else { return "unknown function" }
        return LilaDiagnosticFormatting.callableDisplayName(module.functions[fid].displayName)
    }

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
        case (.buffer(let e1, let c1, _), .buffer(let e2, let c2, _)): return c1 == c2 && e1 == e2
        case (.channelHandle(let a), .channelHandle(let b)): return a === b
        case (.pipeControlHandle(let a), .pipeControlHandle(let b)): return a === b
        case (.pendingHandle(let a), .pendingHandle(let b)): return a === b
        case (.function(let f1), .function(let f2)): return f1 == f2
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
        readRef: ((VMRef) throws -> VMValue)? = nil
    ) throws -> Bool {
        try equals(
            lhs,
            rhs,
            module: module,
            metadata: VMTypeMetadata(module: module),
            readRef: readRef
        )
    }

    static func equals(
        _ lhs: VMValue,
        _ rhs: VMValue,
        module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)? = nil
    ) throws -> Bool {
        switch (lhs, rhs) {
        case (.objectVal(let t1, let f1, _), .objectVal(let t2, let f2, _)):
            return try equalsObject(
                typeID1: t1,
                typeID2: t2,
                fields1: f1,
                fields2: f2,
                module: module,
                metadata: metadata,
                readRef: readRef
            )

        case (.structVal(let t1, let f1), .structVal(let t2, let f2)):
            guard t1 == t2, f1.count == f2.count else { return false }
            for (a, b) in zip(f1, f2) {
                if try !equals(a, b, module: module, metadata: metadata, readRef: readRef) { return false }
            }
            return true

        case (.unionVal(let t1, let v1, let f1), .unionVal(let t2, let v2, let f2)):
            guard t1 == t2, v1 == v2, f1.count == f2.count else { return false }
            for (a, b) in zip(f1, f2) {
                if try !equals(a, b, module: module, metadata: metadata, readRef: readRef) { return false }
            }
            return true

        case (.pointer(let k1, let target1), .pointer(let k2, let target2)) where k1.isLocal && k2.isLocal:
            if let v1 = try dereferencePointerTarget(target1, readRef: readRef),
               let v2 = try dereferencePointerTarget(target2, readRef: readRef) {
                return try equals(v1, v2, module: module, metadata: metadata, readRef: readRef)
            }
            return target1 == target2

        case (.reflectType(let a), .reflectType(let b)):
            return a == b || a.mangledName == b.mangledName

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
        case .structVal(let tid, _):
            return tid >= 0 && tid < module.structs.count
                ? LilaDiagnosticFormatting.displayName(module.structs[tid].name)
                : "Struct"
        case .objectVal(let tid, _, _), .syncObject(let tid, _):
            return tid >= 0 && tid < module.objects.count
                ? LilaDiagnosticFormatting.displayName(module.objects[tid].name)
                : "Object"
        case .unionVal(let tid, _, _):
            return tid >= 0 && tid < module.unions.count
                ? LilaDiagnosticFormatting.displayName(module.unions[tid].name)
                : "Union"
        case .buffer: return "Array"
        case .moveRoot: return "MoveRoot"
        case .channelHandle(let box): return "ChannelHandle<\(box.elementType.descriptionName)>"
        case .pipeControlHandle: return "__PipeControlHandle"
        case .pendingHandle: return "__PendingHandle"
        case .function(let fid), .closure(let fid, _):
            if fid >= 0 && fid < module.functions.count {
                let fn = module.functions[fid]
                return LilaType.function(
                    params: fn.params.map {
                        LilaFunctionParam(type: $0.type.toLilaType(), isTake: $0.isTake)
                    },
                    returnType: fn.returnType.toLilaType(),
                    effects: fn.effects.lilaEffectSet
                ).descriptionName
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
            return LilaType.invocation(returnType: box.returnType, effects: box.effects).descriptionName
        case .threadHandle(let box):
            return LilaType.threadHandle(returnType: box.returnType).descriptionName
        case .ref: return "Ref"
        case .captureCell: return "CaptureCell"
        case .reflectFieldInfo: return "ReflectFieldInfo"
        case .reflectVariantInfo: return "ReflectVariantInfo"
        case .reflectParamInfo: return "ReflectParamInfo"
        case .reflectType: return "ReflectType"
        case .invocationInfo(let d): return "Invocation<\(d.returnType.descriptionName)>"
        case .methodReference(let key): return "MethodReference<\(key)>"
        }
    }

    public func format(
        in module: BytecodeModule,
        readRef: ((VMRef) throws -> VMValue)? = nil
    ) throws -> String {
        try format(
            in: module,
            metadata: VMTypeMetadata(module: module),
            readRef: readRef
        )
    }

    func format(
        in module: BytecodeModule,
        metadata: VMTypeMetadata,
        readRef: ((VMRef) throws -> VMValue)? = nil
    ) throws -> String {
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
            return try formatStruct(
                typeID: tid,
                fields: fields,
                in: module,
                metadata: metadata,
                readRef: readRef
            )
        case .objectVal(let tid, let fields, _):
            return try formatObject(
                typeID: tid,
                fields: fields,
                in: module,
                metadata: metadata,
                readRef: readRef
            )
        case .syncObject(let tid, _):
            guard let info = metadata.objectInfo(for: tid) else { return "<synchronized ?>" }
            return "<synchronized \(LilaDiagnosticFormatting.displayName(info.name))>"
        case .unionVal(let tid, let vIdx, let fieldValues):
            guard let info = metadata.unionInfo(for: tid) else { return "<invalid-union>" }
            guard vIdx >= 0 && vIdx < info.variantNames.count else { return "<invalid-union>" }
            let variantName = info.variantNames[vIdx]
            let fieldNames = info.variantFieldNames[vIdx]
            if fieldValues.isEmpty {
                return variantName
            }
            var fieldStrs: [String] = []
            fieldStrs.reserveCapacity(min(fieldValues.count, fieldNames.count))
            for (field, value) in zip(fieldNames, fieldValues) {
                fieldStrs.append("\(field): \(try value.format(in: module, metadata: metadata, readRef: readRef))")
            }
            return "\(variantName)(\(fieldStrs.joined(separator: ", ")))"
        case .buffer(_, let cap, _):
            return "<buffer capacity=\(cap)>"
        case .moveRoot:
            return "<move root>"
        case .channelHandle:
            return "<channel handle>"
        case .pipeControlHandle:
            return "<pipe control handle>"
        case .pendingHandle:
            return "<pending handle>"
        case .function(let fid), .closure(let fid, _):
            return "<function \(strippedFunctionName(fid, in: module))>"
        case .pointer(_, let target):
            switch target {
            case .heapBox(let box):
                return try box.value.format(in: module, metadata: metadata, readRef: readRef)
            case .regionSlot(let s):
                return try s.region.readSlotIfAlive(s.slotID)?.format(in: module, metadata: metadata, readRef: readRef) ?? "<link>"
            case .ref(let r):
                if let readRef {
                    let value = try readRef(r)
                    return try value.format(in: module, metadata: metadata, readRef: readRef)
                }
                return "<ref>"
            }
        case .invocation(let box):
            let fnName = strippedFunctionName(box.funcID, in: module)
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
        case .methodReference(let key): return "<method reference \(key)>"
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
        // Leading discriminant bytes keep different value kinds in distinct hash
        // domains; these numbers are part of the runtime hash contract (do not renumber).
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

/// Immutable execution configuration; both payload types (`@Sendable` output handler
/// and `ComptimeVMHostProtocol`) are genuinely Sendable.
public enum VMExecutionMode: Sendable {
    case runtime(output: LilaRuntimeHost.OutputHandler)
    case comptime(host: ComptimeVMHostProtocol, maxSteps: Int, maxCallDepth: Int)

    public var isComptime: Bool {
        if case .comptime = self { return true }
        return false
    }
}

/// One activation frame on a single VM task's call stack. Sendability is
/// unchecked because all mutable frame state (`pc`, `registers`, `captures`,
/// monitor/drop bookkeeping) is touched only by the owning task; the conformance
/// lets `VMRef.frameReg` carry a frame reference, but such refs must stay confined
/// to that task and are never shared across tasks.
/// A VM-owned value that needs dropping after an invocation completes, paired
/// with its exact IR type so buffer storage drop contracts resolve without
/// runtime type guessing.
public struct VMBorrowedDrop {
    public let value: VMValue
    public let type: IRType

    public init(value: VMValue, type: IRType) {
        self.value = value
        self.type = type
    }
}

/// One VM call-frame register. Normal frame execution reads and writes the
/// value directly (registers are task-owned); only cross-task local-borrow
/// pointer access synchronizes through `pointerLock`.
public final class VMRegisterSlot: @unchecked Sendable {
    var value: VMValue
    let pointerLock = NSRecursiveLock()

    init(_ value: VMValue) {
        self.value = value
    }
}

/// Fixed register bank for one VM call frame. The slot array is immutable
/// after initialization, so concurrent access to disjoint borrowed registers
/// stays independent without locking the VM inner loop.
public final class VMRegisterFile: @unchecked Sendable, Sequence {
    private let slots: [VMRegisterSlot]

    init(repeating value: VMValue, count: Int) {
        self.slots = (0..<count).map { _ in VMRegisterSlot(value) }
    }

    var count: Int {
        slots.count
    }

    subscript(index: Int) -> VMValue {
        get { slots[index].value }
        set { slots[index].value = newValue }
    }

    func slot(at index: Int) -> VMRegisterSlot {
        slots[index]
    }

    public struct Iterator: IteratorProtocol {
        private let slots: [VMRegisterSlot]
        private var index = 0

        init(_ slots: [VMRegisterSlot]) {
            self.slots = slots
        }

        public mutating func next() -> VMValue? {
            guard index < slots.count else { return nil }
            defer { index += 1 }
            return slots[index].value
        }
    }

    public func makeIterator() -> Iterator {
        Iterator(slots)
    }
}

public struct VMGuardedDrop: Sendable {
    public let reg: IRReg
    public let flagReg: IRReg?
}

public final class VMCallFrame: @unchecked Sendable {
    public let funcID: IRFuncID
    public let function: BytecodeFunction
    public var pc: Int = 0
    public var registers: VMRegisterFile
    public var captures: [VMCaptureCell]
    public var heldMonitors: [VMSynchronizedBox] = []
    public var guardedDrops: [VMGuardedDrop] = []
    /// Per-frame execution counts for diagnostic token occurrence selection.
    var diagnosticOpCounts: [String: Int] = [:]
    public var pushedRegionCount: Int = 0
    /// Drop-stack boundary inherited from the innermost suspended deinit frame;
    /// nested `drainDrops()` calls must not pop actions below this index.
    var dropStackFloor: Int = 0

    // Return target metadata
    public let dstReg: IRReg?
    public let isDropFrame: Bool
    public let lazyGlobalID: IRGlobalID?
    public let lazyGlobalGroupID: Int?
    /// Grouped top-level destructuring initializers store their bindings through
    /// `storeGlobal` even during lazy comptime evaluation.
    public let allowsGlobalInitStores: Bool
    public let invocationBorrowedDrops: [VMBorrowedDrop]

    func localType(at reg: Int) -> IRType? {
        guard reg >= 0 && reg < function.localTypes.count else { return nil }
        return function.localTypes[reg]
    }

    public init(
        funcID: IRFuncID,
        function: BytecodeFunction,
        captures: [VMCaptureCell],
        dstReg: IRReg?,
        isDropFrame: Bool = false,
        lazyGlobalID: IRGlobalID? = nil,
        lazyGlobalGroupID: Int? = nil,
        allowsGlobalInitStores: Bool = false,
        invocationBorrowedDrops: [VMBorrowedDrop] = []
    ) {
        self.funcID = funcID
        self.function = function
        self.registers = VMRegisterFile(repeating: .void, count: max(1, function.registerCount))
        self.captures = captures
        self.dstReg = dstReg
        self.isDropFrame = isDropFrame
        self.lazyGlobalID = lazyGlobalID
        self.lazyGlobalGroupID = lazyGlobalGroupID
        self.allowsGlobalInitStores = allowsGlobalInitStores
        self.invocationBorrowedDrops = invocationBorrowedDrops
    }
}

