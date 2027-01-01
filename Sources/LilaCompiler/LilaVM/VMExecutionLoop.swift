// VMExecutionLoop.swift
//
// Core synchronous bytecode execution loop (`runUntilSuspend`), deterministic
// cleanup (`drainDrops`), and local region mark-and-sweep GC for `LilaVM`.

import Foundation

private let regionGCAllocationThreshold = 256

private struct VMPointerParts {
    let kind: LilaPointerKind
    let target: VMPointerTarget
}

/// Reachability marker for one region heap. All state is local to a single
/// `collectRegion` call; the marker is never shared across tasks. Internal so
/// tests can exercise reachability over boxed payloads directly.
struct RegionGCMarker {
    private enum GCWorkItem {
        case value(VMValue)
        case ref(VMRef)
    }

    private struct ForeignSlotKey: Hashable {
        let regionID: ObjectIdentifier
        let slotID: Int
    }

    private let targetRegion: VMRegionHeap
    private(set) var reachableSlots = Set<Int>()
    private var visitedForeignSlots = Set<ForeignSlotKey>()
    private var visitedBoxes = Set<ObjectIdentifier>()
    private var visitedSyncBoxes = Set<ObjectIdentifier>()
    private var visitedCells = Set<ObjectIdentifier>()
    private var worklist: [GCWorkItem] = []

    init(targetRegion: VMRegionHeap) {
        self.targetRegion = targetRegion
    }

    mutating func seedRoots(callStack: [VMCallFrame], globalValues: [VMValue], dropActions: [LilaVM.DropAction]) {
        for frame in callStack {
            for val in frame.registers {
                worklist.append(.value(val))
            }
            for cell in frame.captures {
                if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                    worklist.append(.value(cell.value))
                }
            }
        }
        for val in globalValues {
            worklist.append(.value(val))
        }
        for action in dropActions {
            switch action {
            case .dropValue(let v, _):
                worklist.append(.value(v))
            case .dropBuffer(let elements, _, _):
                for element in elements {
                    if let element {
                        worklist.append(.value(element))
                    }
                }
            case .dropFieldsAfterDeinit(let box, _, _):
                if !box.isCleanedUp && visitedBoxes.insert(ObjectIdentifier(box)).inserted {
                    worklist.append(.value(box.value))
                }
            case .disposeRegion:
                break
            }
        }
    }

    mutating func markReachable() {
        while let item = worklist.popLast() {
            switch item {
            case .value(let val):
                markValue(val)
            case .ref(let r):
                markRef(r)
            }
        }
    }

    private mutating func markValue(_ val: VMValue) {
        switch val {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64,
             .string, .bool, .void, .uninitialized,
             .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType, .invocationInfo, .methodReference, .channelHandle, .pipeControlHandle, .pendingHandle:
            break
        case .structVal(_, let fields), .objectVal(_, let fields, _), .unionVal(_, _, let fields):
            for f in fields {
                worklist.append(.value(f))
            }
        case .syncObject(_, let box):
            markSyncBox(box)
        case .buffer(let elems, _, _):
            for elem in elems {
                if let elem {
                    worklist.append(.value(elem))
                }
            }
        case .moveRoot(let box):
            box.lock.lock()
            let elems = box.elements
            box.lock.unlock()
            for elem in elems {
                if let elem {
                    worklist.append(.value(elem))
                }
            }
        case .function:
            break
        case .closure(_, let captures):
            for cell in captures {
                if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                    worklist.append(.value(cell.value))
                }
            }
        case .captureCell(let cell):
            if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                worklist.append(.value(cell.value))
            }
        case .pointer(_, let target):
            switch target {
            case .heapBox(let box):
                if !box.isCleanedUp && visitedBoxes.insert(ObjectIdentifier(box)).inserted {
                    worklist.append(.value(box.value))
                }
            case .regionSlot(let slotRef):
                enqueueSlot(slotRef)
            case .ref(let r):
                worklist.append(.ref(r))
            }
        case .invocation(let invBox):
            // A consumed invocation's cells/args belong to the worker task; only
            // traverse payloads still owned by this VM.
            if let payload = invBox.unconsumedPayloadForGC() {
                for cell in payload.captures {
                    if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                        worklist.append(.value(cell.value))
                    }
                }
                for arg in payload.args {
                    worklist.append(.value(arg))
                }
            }
        case .threadHandle(let handleBox):
            if let value = handleBox.snapshotCompletedValue() {
                worklist.append(.value(value))
            }
        case .ref(let r):
            worklist.append(.ref(r))
        }
    }

    private mutating func markSyncBox(_ box: VMSynchronizedBox) {
        if visitedSyncBoxes.insert(ObjectIdentifier(box)).inserted {
            for field in box.snapshotFields() {
                worklist.append(.value(field))
            }
        }
    }

    private mutating func markRef(_ r: VMRef) {
        switch r {
        case .frameReg(let f, let reg):
            if reg >= 0 && reg < f.registers.count {
                worklist.append(.value(f.registers[reg]))
            }
        case .global(let storage, let gid):
            if let v = storage.get(gid) {
                worklist.append(.value(v))
            }
        case .captureCell(let cell):
            if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                worklist.append(.value(cell.value))
            }
        case .heapBox(let box):
            if !box.isCleanedUp && visitedBoxes.insert(ObjectIdentifier(box)).inserted {
                worklist.append(.value(box.value))
            }
        case .regionSlot(let slotRef):
            enqueueSlot(slotRef)
        case .syncBoxField(let box, _):
            markSyncBox(box)
        case .field(let parent, _), .bufferElement(let parent, _):
            worklist.append(.ref(parent))
        case .moveRootElement(let box, let idx):
            box.lock.lock()
            let val = idx >= 0 && idx < box.elements.count ? box.elements[idx] : nil
            box.lock.unlock()
            if let val { worklist.append(.value(val)) }
        }
    }

    private mutating func enqueueSlot(_ slotRef: VMRegionSlotRef) {
        if slotRef.region === targetRegion {
            if reachableSlots.insert(slotRef.slotID).inserted,
               let slotVal = slotRef.region.readSlotIfAlive(slotRef.slotID) {
                worklist.append(.value(slotVal))
            }
        } else {
            let key = ForeignSlotKey(regionID: ObjectIdentifier(slotRef.region), slotID: slotRef.slotID)
            if visitedForeignSlots.insert(key).inserted,
               let slotVal = slotRef.region.readSlotIfAlive(slotRef.slotID) {
                worklist.append(.value(slotVal))
            }
        }
    }
}

extension LilaVM {
    // MARK: - Core Synchronous Execution Loop

    private func requireCaptureCell(_ val: VMValue, message: String = "expected capture cell") throws -> VMCaptureCell {
        guard case .captureCell(let cell) = val else {
            throw LilaRuntimeError.invalidControlFlow(message)
        }
        return cell
    }

    private func requireRef(_ val: VMValue) throws -> VMRef {
        guard case .ref(let r) = val else {
            throw LilaRuntimeError.invalidControlFlow("expected Ref")
        }
        return r
    }

    private func requirePointer(_ val: VMValue) throws -> VMPointerParts {
        guard case .pointer(let kind, let target) = val else {
            throw LilaRuntimeError.typeMismatch(expected: "pointer", actual: val.typeName(in: module))
        }
        return VMPointerParts(kind: kind, target: target)
    }

    private func requireSyncBox(_ val: VMValue) throws -> VMSynchronizedBox {
        guard case .syncObject(_, let box) = val else {
            throw LilaRuntimeError.typeMismatch(expected: "synchronized object", actual: val.typeName(in: module))
        }
        return box
    }

    private func readField(_ fieldIndex: Int, from targetVal: VMValue) throws -> VMValue {
        let value: VMValue
        switch targetVal {
        case .structVal(_, let fields), .objectVal(_, let fields, _):
            value = fields[fieldIndex]
        case .syncObject(_, let box):
            value = try box.getField(fieldIndex)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: targetVal.typeName(in: module))
        }
        if case .uninitialized = value {
            throw LilaRuntimeError.uninitializedField(
                type: targetVal.typeName(in: module),
                field: fieldName(in: targetVal, at: fieldIndex)
            )
        }
        return value
    }

    private func fieldName(in value: VMValue, at fieldIndex: Int) -> String {
        switch value {
        case .structVal(let tid, _):
            guard tid >= 0 && tid < module.structs.count else { return "field \(fieldIndex + 1)" }
            let fields = module.structs[tid].fields
            return fields.indices.contains(fieldIndex) ? fields[fieldIndex].name : "field \(fieldIndex + 1)"
        case .objectVal(let tid, _, _), .syncObject(let tid, _):
            guard tid >= 0 && tid < module.objects.count else { return "field \(fieldIndex + 1)" }
            let fields = module.objects[tid].fields
            return fields.indices.contains(fieldIndex) ? fields[fieldIndex].name : "field \(fieldIndex + 1)"
        default:
            return "field \(fieldIndex + 1)"
        }
    }

    private func enqueueAndDrain(
        _ val: VMValue,
        type: IRType? = nil,
        bufferLayout: IRBufferLayout? = nil
    ) throws {
        enqueueDrop(val, type: type, bufferLayout: bufferLayout)
        try drainDrops()
    }

    /// Schedules a value drop. Buffer values use the dedicated single traversal
    /// action driven by IR-owned storage metadata instead of per-element drops.
    func enqueueDrop(_ val: VMValue, type: IRType? = nil, bufferLayout: IRBufferLayout? = nil) {
        if case .buffer(let elements, _, _) = val {
            let layout = bufferLayout ?? resolvedBufferLayout(for: type, elements: elements)
            dropStack.append(.dropBuffer(elements: elements, layout: layout, remaining: elements.count))
            return
        }
        dropStack.append(.dropValue(val, type: type))
    }

    private func resolvedBufferLayout(for type: IRType?, elements: [VMValue?]) -> IRBufferLayout {
        if let type, case .buffer(let elementType) = type,
           let layout = module.layouts.bufferLayout(for: elementType) {
            return layout
        }
        let needsDrop = elements.contains { slot in
            guard let value = slot else { return false }
            return runtimeValueNeedsDrop(value)
        }
        return IRBufferLayout(
            elementType: .void,
            elementSize: 0,
            elementAlignment: 1,
            elementNeedsDrop: needsDrop,
            elementDestructor: .none,
            skipsUninitializedSlots: true,
            dropStrategy: needsDrop ? .traverseElements : .none
        )
    }

    private func runtimeValueNeedsDrop(_ value: VMValue) -> Bool {
        switch value {
        case .structVal(let tid, _):
            return module.structs.indices.contains(tid) && module.structs[tid].needsDrop
        case .objectVal(let tid, _, _):
            return module.objects.indices.contains(tid) && module.objects[tid].needsDrop
        case .unionVal(let tid, _, _):
            return module.unions.indices.contains(tid) && module.unions[tid].needsDrop
        case .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .closure, .invocation, .threadHandle:
            return true
        case .pointer(let kind, _):
            return kind.isSingle
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .uninitialized,
             .syncObject, .moveRoot, .ref, .captureCell, .function,
             .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType, .invocationInfo, .methodReference:
            return false
        }
    }

    func runUntilSuspend() throws -> StepResult {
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
            let diagnosticKey = LilaVM.diagnosticOpKey(op)
            let opOccurrence: Int
            if let diagnosticKey {
                let next = (frame.diagnosticOpCounts[diagnosticKey] ?? 0) + 1
                frame.diagnosticOpCounts[diagnosticKey] = next
                opOccurrence = next
            } else {
                opOccurrence = 1
            }

            do {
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
                try executeLoadGlobal(dst: dst, gid: gid, frame: frame)

            case .storeGlobal(let gid, let src):
                if mode.isComptime && !frame.allowsGlobalInitStores {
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
                let cell = try requireCaptureCell(frame.registers[cellReg])
                frame.registers[dst] = cell.value

            case .storeCell(let cellReg, let src, let dropOld):
                let cell = try requireCaptureCell(frame.registers[cellReg])
                let oldVal = cell.value
                cell.value = frame.registers[src]
                if dropOld {
                    let oldType: IRType?
                    if case .captureCell(let inner) = frame.localType(at: cellReg) {
                        oldType = inner
                    } else {
                        oldType = frame.localType(at: src)
                    }
                    try enqueueAndDrain(oldVal, type: oldType)
                }

            case .makeClosure(let dst, let funcID, let capRegs):
                if case .function = frame.localType(at: dst) {
                    frame.registers[dst] = .function(funcID: funcID)
                } else {
                    let cells: [VMCaptureCell] = try capRegs.map { r in
                        try requireCaptureCell(frame.registers[r], message: "expected capture cell for closure")
                    }
                    frame.registers[dst] = .closure(funcID: funcID, captures: cells)
                }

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
                let region: VMRegionHeap? = (typeID >= 0 && typeID < module.objects.count && module.objects[typeID].isIsolated)
                    ? VMRegionHeap()
                    : nil
                frame.registers[dst] = .objectVal(typeID: typeID, fields: vals, region: region)

            case .constructSyncObject(let dst, let typeID, let fieldRegs):
                if mode.isComptime {
                    let name = module.objects[typeID].name
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object '\(name)' cannot be constructed at compile time")
                }
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .syncObject(typeID: typeID, box: VMSynchronizedBox(fields: vals))

            case .constructUnion(let dst, let typeID, let variantIndex, let fieldRegs):
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .unionVal(typeID: typeID, variantIndex: variantIndex, fields: vals)

            case .constructBuffer(let dst, let elemRegs, let capacity):
                let evals: [VMValue?] = elemRegs.map { frame.registers[$0] }
                let finalCap = max(capacity, evals.count)
                let padded = evals + Array(repeating: nil, count: finalCap - evals.count)
                frame.registers[dst] = .buffer(elements: padded, capacity: finalCap)

            case .getField(let dst, let target, let fieldIndex):
                frame.registers[dst] = try readField(fieldIndex, from: frame.registers[target])

            case .getUnionTag(let dst, let target):
                guard case .unionVal(_, let variantIndex, _) = frame.registers[target] else {
                    throw LilaRuntimeError.typeMismatch(expected: "union", actual: frame.registers[target].typeName(in: module))
                }
                frame.registers[dst] = .int64(Int64(variantIndex))

            case .getUnionField(let dst, let target, let fieldIndex):
                guard case .unionVal(_, _, let fields) = frame.registers[target] else {
                    throw LilaRuntimeError.typeMismatch(expected: "union", actual: frame.registers[target].typeName(in: module))
                }
                guard fieldIndex >= 0 && fieldIndex < fields.count else { throw LilaRuntimeError.invalidControlFlow("field index \(fieldIndex) out of bounds") }
                frame.registers[dst] = fields[fieldIndex]

            case .refLocal(let dst, let target):
                frame.registers[dst] = .ref(.frameReg(frame: frame, reg: target))

            case .refGlobal(let dst, let gid):
                frame.registers[dst] = .ref(.global(storage: globals, id: gid))

            case .refCell(let dst, let cellReg):
                let cell = try requireCaptureCell(frame.registers[cellReg])
                frame.registers[dst] = .ref(.captureCell(cell))

            case .refPointer(let dst, let ptrReg):
                // Pointer mutability is enforced statically by the type checker;
                // Ref values are shared by read-only projections (e.g. pattern field
                // references) and writable borrows alike.
                let pointer = try requirePointer(frame.registers[ptrReg])
                frame.registers[dst] = .ref(pointer.target.asVMRef)

            case .refField(let dst, let baseRefReg, let fieldIndex, let autoDerefPointer):
                try executeRefField(dst: dst, baseRefReg: baseRefReg, fieldIndex: fieldIndex, autoDerefPointer: autoDerefPointer, frame: frame)

            case .loadRef(let dst, let refReg):
                let r = try requireRef(frame.registers[refReg])
                frame.registers[dst] = try Self.readRefStatic(r)

            case .storeRef(let refReg, let src, let dropOld):
                let r = try requireRef(frame.registers[refReg])
                let newVal = frame.registers[src]
                let oldVal = try Self.readRefStatic(r)
                try Self.writeRefStatic(r, value: newVal)
                if dropOld {
                    let oldType: IRType?
                    if case .ref(let inner) = frame.localType(at: refReg) {
                        oldType = inner
                    } else {
                        oldType = frame.localType(at: src)
                    }
                    try enqueueAndDrain(oldVal, type: oldType)
                }

            case .swapRef(let dst, let refReg, let src):
                let r = try requireRef(frame.registers[refReg])
                let newVal = frame.registers[src]
                let oldVal = try Self.readRefStatic(r)
                try Self.writeRefStatic(r, value: newVal)
                frame.registers[dst] = oldVal

            case .makeLocalPtrFromRef(let dst, let kind, let refReg):
                let r = try requireRef(frame.registers[refReg])
                frame.registers[dst] = .pointer(kind: kind.lilaPointerKind, target: .ref(r))

            case .allocPointer(let dst, let kind, let src):
                try executeAllocPointer(dst: dst, kind: kind.lilaPointerKind, src: src, frame: frame)

            case .convertPointer(let dst, let kind, let src):
                try executeConvertPointer(dst: dst, kind: kind.lilaPointerKind, src: src, frame: frame)

            case .derefPointer(let dst, let ptrReg):
                let pointer = try requirePointer(frame.registers[ptrReg])
                frame.registers[dst] = try Self.readPointerTarget(pointer.target)

            case .initMoveFlag(let flagReg, let isMoved):
                frame.registers[flagReg] = .bool(isMoved)

            case .markMoved(let flagReg):
                frame.registers[flagReg] = .bool(true)

            case .markLive(let flagReg):
                frame.registers[flagReg] = .bool(false)

            case .checkNotMoved(let flagReg, let varName):
                if case .bool(true) = frame.registers[flagReg] {
                    throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(varName)' after 'take'")
                }

            case .dropValue(let src, let drop):
                try enqueueAndDrain(frame.registers[src], type: drop.type, bufferLayout: drop.bufferLayout)

            case .dropIfLive(let src, let flagReg, let drop):
                if case .bool(false) = frame.registers[flagReg] {
                    try enqueueAndDrain(frame.registers[src], type: drop.type, bufferLayout: drop.bufferLayout)
                }

            case .pushDropGuard(let reg):
                frame.guardedDrops.append(VMGuardedDrop(reg: reg, flagReg: nil))

            case .pushConditionalDropGuard(let reg, let flagReg):
                frame.guardedDrops.append(VMGuardedDrop(reg: reg, flagReg: flagReg))

            case .popDropGuard(let count):
                let n = min(count, frame.guardedDrops.count)
                if n > 0 {
                    frame.guardedDrops.removeLast(n)
                }

            case .pushRegion(let objReg):
                if let region = try extractRegion(from: frame.registers[objReg]) {
                    regionStack.append(region)
                    frame.pushedRegionCount += 1
                }

            case .popRegion:
                if frame.pushedRegionCount > 0 && !regionStack.isEmpty {
                    regionStack.removeLast()
                    frame.pushedRegionCount -= 1
                }

            case .callDirect(let dst, let calleeID, let argRegs):
                let args = argRegs.map { frame.registers[$0] }
                try pushCallFrame(funcID: calleeID, captures: [], args: args, dstReg: dst)

            case .callIndirect(let dst, let calleeReg, let argRegs):
                try executeCallIndirect(dst: dst, calleeReg: calleeReg, argRegs: argRegs, frame: frame)

            case .lockMonitor(let syncObjReg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object method cannot be called at compile time")
                }
                let box = try requireSyncBox(frame.registers[syncObjReg])
                return .suspend(.lockMonitor(box, LilaTaskContext.threadName))

            case .unlockMonitor(let syncObjReg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object method cannot be called at compile time")
                }
                let box = try requireSyncBox(frame.registers[syncObjReg])
                box.monitor.unlock(for: LilaTaskContext.threadName)
                if let idx = frame.heldMonitors.lastIndex(where: { $0 === box }) {
                    frame.heldMonitors.remove(at: idx)
                }

            case .createInvocation(let dst, let fnID, let capRegs, let argRegs):
                try executeCreateInvocation(dst: dst, fnID: fnID, capRegs: capRegs, argRegs: argRegs, frame: frame)

            case .intrinsic(let dst, let intrinsicOp, let typeArgs, let argRegs):
                let args = argRegs.map { frame.registers[$0] }
                let lilaTypeArgs = typeArgs.map { $0.toLilaType() }
                if let susp = try handleIntrinsic(op: intrinsicOp, typeArgs: lilaTypeArgs, args: args, dstReg: dst, frame: frame) {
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
                let lilaTargetType = targetType?.toLilaType()
                if let aware = host as? VMTypeMetadataAwareComptimeHost {
                    frame.registers[dst] = try aware.evaluateReflect(
                        method: method,
                        targetType: lilaTargetType,
                        args: args,
                        module: module,
                        metadata: typeMetadata
                    )
                } else {
                    frame.registers[dst] = try host.evaluateReflect(
                        method: method,
                        targetType: lilaTargetType,
                        args: args,
                        module: module
                    )
                }

            case .reflectMethod(let dst, let targetReg, let method, let methodID, let argRegs):
                try executeReflectMethod(dst: dst, targetReg: targetReg, method: method, methodID: methodID, argRegs: argRegs, frame: frame)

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
                if reg == nil && frame.function.returnIRType != .void {
                    let expectedName = frame.function.returnType.descriptionName
                    if mode.isComptime {
                        throw LilaCompileError.typeMismatch(expected: expectedName, actual: "Void")
                    }
                    throw LilaRuntimeError.typeMismatch(expected: expectedName, actual: "Void")
                }
                let retVal = reg.map { frame.registers[$0] } ?? .void
                if let finalVal = try handleReturn(value: retVal) {
                    return .completed(finalVal)
                }

            case .unreachable:
                throw LilaRuntimeError.invalidControlFlow("executed unreachable instruction")
            }
            } catch let error as LilaRuntimeError {
                var locatedError = error
                var attached = false
                for candidateFrame in callStack.reversed() {
                    let isFailingFrame = candidateFrame === frame
                    let opIndex = candidateFrame.pc - 1
                    if let exact = exactSourceSpan(for: candidateFrame, opIndex: opIndex) {
                        locatedError = error.withSpan(exact)
                        attached = true
                        break
                    }
                    let candidateOp: BytecodeOp
                    let candidateOccurrence: Int
                    if isFailingFrame {
                        candidateOp = op
                        candidateOccurrence = opOccurrence
                    } else if candidateFrame.pc > 0,
                              candidateFrame.pc - 1 < candidateFrame.function.instructions.count {
                        let callerOp = candidateFrame.function.instructions[candidateFrame.pc - 1]
                        candidateOp = callerOp
                        if let key = LilaVM.diagnosticOpKey(callerOp) {
                            candidateOccurrence = candidateFrame.diagnosticOpCounts[key] ?? 1
                        } else {
                            candidateOccurrence = 1
                        }
                    } else {
                        continue
                    }
                    let hints = LilaVM.scalarArgumentHints(
                        frame: candidateFrame,
                        op: candidateOp
                    )
                    if let span = diagnosticSourceIndex.locateRuntimeFailure(
                        functionName: candidateFrame.function.displayName,
                        error: error,
                        op: isFailingFrame ? op : candidateOp,
                        occurrence: candidateOccurrence,
                        argumentHints: hints
                    ) {
                        locatedError = error.withSpan(span)
                        attached = true
                        break
                    }
                }
                if !attached, let span = diagnosticSourceIndex.locateRuntimeFailure(
                    functionName: frame.function.displayName,
                    error: error,
                    op: op,
                    occurrence: opOccurrence,
                    argumentHints: LilaVM.scalarArgumentHints(frame: frame, op: op)
                ) {
                    locatedError = error.withSpan(span)
                }
                throw locatedError
            } catch let error as LilaCompileError {
                var locatedError = error
                for candidateFrame in callStack.reversed() {
                    let opIndex = candidateFrame.pc - 1
                    if let exact = exactSourceSpan(for: candidateFrame, opIndex: opIndex) {
                        locatedError = error.withSpan(exact)
                        break
                    }
                }
                throw locatedError
            }
        }
        return .completed(.void)
    }

    private func exactSourceSpan(for frame: VMCallFrame, opIndex: Int) -> SourceSpan? {
        guard opIndex >= 0,
              let spans = module.sourceSpansByFunction[frame.function.id],
              opIndex < spans.count else {
            return nil
        }
        return spans[opIndex]
    }

    // MARK: - Execution Case Helpers

    private func executeLoadGlobal(dst: IRReg, gid: IRGlobalID, frame: VMCallFrame) throws {
        let g = module.globals[gid]
        guard mode.isComptime else {
            guard let val = globals.get(gid) else {
                throw LilaRuntimeError.undefinedVariable(g.name)
            }
            frame.registers[dst] = val
            return
        }
        if g.isMutable {
            throw LilaCompileError.comptimeUnsupportedOperation("cannot read mutable global variable '\(g.name)' at compile time")
        }
        if let cached = globals.get(gid) {
            frame.registers[dst] = cached
            return
        }
        if let groupID = g.initGroupID {
            if evaluatingGlobalGroups.contains(groupID) {
                throw LilaCompileError.comptimeError("circular global initializer involving '\(g.name)' during compile-time evaluation")
            }
            guard let initFn = g.initFunc else {
                throw LilaCompileError.comptimeError("uninitialized global '\(g.name)' at compile time")
            }
            evaluatingGlobalGroups.insert(groupID)
            do {
                try pushCallFrame(
                    funcID: initFn,
                    captures: [],
                    args: [],
                    dstReg: dst,
                    lazyGlobalID: gid,
                    lazyGlobalGroupID: groupID,
                    allowsGlobalInitStores: true
                )
            } catch {
                evaluatingGlobalGroups.remove(groupID)
                throw error
            }
            return
        }
        if evaluatingGlobals.contains(gid) {
            throw LilaCompileError.comptimeError("circular global initializer involving '\(g.name)' during compile-time evaluation")
        }
        guard let initFn = g.initFunc else {
            throw LilaCompileError.comptimeError("uninitialized global '\(g.name)' at compile time")
        }
        evaluatingGlobals.insert(gid)
        do {
            try pushCallFrame(funcID: initFn, captures: [], args: [], dstReg: dst, lazyGlobalID: gid)
        } catch {
            evaluatingGlobals.remove(gid)
            throw error
        }
    }

    private func executeRefField(
        dst: IRReg,
        baseRefReg: IRReg,
        fieldIndex: Int,
        autoDerefPointer: Bool,
        frame: VMCallFrame
    ) throws {
        let baseRef = try requireRef(frame.registers[baseRefReg])
        let parentVal = try Self.readRefStatic(baseRef)
        let fieldRef: VMRef
        if case .syncObject(_, let box) = parentVal {
            fieldRef = .syncBoxField(box: box, fieldIndex: fieldIndex)
        } else {
            fieldRef = .field(parent: baseRef, fieldIndex: fieldIndex)
        }
        if autoDerefPointer {
            let fieldVal = try Self.readRefStatic(fieldRef)
            if case .pointer(let kind, let target) = fieldVal {
                guard kind.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(
                        type: parentVal.typeName(in: module),
                        field: fieldName(in: parentVal, at: fieldIndex)
                    )
                }
                frame.registers[dst] = .ref(target.asVMRef)
                return
            }
        }
        frame.registers[dst] = .ref(fieldRef)
    }

    private func executeAllocPointer(dst: IRReg, kind: LilaPointerKind, src: IRReg, frame: VMCallFrame) throws {
        if mode.isComptime && (kind.isSync || kind.isLink) {
            throw LilaCompileError.comptimeUnsupportedOperation("'\(kind.modifierDescription)' pointers cannot be evaluated at compile time")
        }
        let inner = frame.registers[src]
        if case .multiple(isMutable: true) = kind {
            guard let region = regionStack.last else {
                throw LilaRuntimeError.invalidControlFlow("cannot allocate internal 'link' outside an isolated object")
            }
            try allocateRegionSlot(value: inner, kind: kind, region: region, dst: dst, frame: frame)
        } else {
            frame.registers[dst] = .pointer(kind: kind, target: .heapBox(VMHeapBox(inner)))
        }
    }

    private func executeConvertPointer(dst: IRReg, kind: LilaPointerKind, src: IRReg, frame: VMCallFrame) throws {
        if mode.isComptime && (kind.isSync || kind.isLink) {
            throw LilaCompileError.comptimeUnsupportedOperation("'\(kind.modifierDescription)' pointers cannot be evaluated at compile time")
        }
        let pointer = try requirePointer(frame.registers[src])
        if case .multiple(isMutable: true) = kind, case .single(isMutable: true) = pointer.kind {
            guard let region = regionStack.last else {
                throw LilaRuntimeError.invalidControlFlow("cannot absorb 'single mut ptr' into 'link' outside an isolated object")
            }
            guard case .heapBox(let box) = pointer.target else {
                throw LilaRuntimeError.invalidControlFlow("cannot absorb non-heap 'single mut ptr' into 'link'")
            }
            guard !box.isCleanedUp else {
                throw LilaRuntimeError.invalidControlFlow("use of moved 'single mut ptr' during absorption")
            }
            let inner = box.value
            box.isCleanedUp = true
            try allocateRegionSlot(value: inner, kind: kind, region: region, dst: dst, frame: frame)
        } else {
            frame.registers[dst] = .pointer(kind: kind, target: pointer.target)
        }
    }

    private func allocateRegionSlot(
        value: VMValue,
        kind: LilaPointerKind,
        region: VMRegionHeap,
        dst: IRReg,
        frame: VMCallFrame
    ) throws {
        let slotID = region.allocate(value)
        frame.registers[dst] = .pointer(
            kind: kind,
            target: .regionSlot(VMRegionSlotRef(region: region, slotID: slotID))
        )
        // Trigger GC only after `dst` is rooted so the freshly allocated slot stays live.
        if region.allocationsSinceGC >= regionGCAllocationThreshold {
            try collectRegion(region)
        }
    }

    private func executeCallIndirect(
        dst: IRReg,
        calleeReg: IRReg,
        argRegs: [IRReg],
        frame: VMCallFrame
    ) throws {
        let rawCallee = frame.registers[calleeReg]
        var calleeVal = rawCallee
        while case .pointer(_, let target) = calleeVal {
            calleeVal = try Self.readPointerTarget(target)
        }
        let calleeID: IRFuncID
        let caps: [VMCaptureCell]
        switch calleeVal {
        case .function(let fid):
            calleeID = fid
            caps = []
        case .closure(let fid, let c):
            calleeID = fid
            caps = c
        default:
            throw LilaRuntimeError.typeMismatch(expected: "function", actual: rawCallee.typeName(in: module))
        }
        let args = argRegs.map { frame.registers[$0] }
        try pushCallFrame(funcID: calleeID, captures: caps, args: args, dstReg: dst)
    }

    private func executeCreateInvocation(
        dst: IRReg,
        fnID: IRFuncID,
        capRegs: [IRReg],
        argRegs: [IRReg],
        frame: VMCallFrame
    ) throws {
        let caps: [VMCaptureCell] = try capRegs.map {
            try requireCaptureCell(frame.registers[$0], message: "expected capture cell for invocation")
        }
        let args = argRegs.map { frame.registers[$0] }
        let fnMeta = module.functions[fnID]
        let invBox = VMInvocationBox(
            funcID: fnID,
            captures: caps,
            args: args,
            returnType: fnMeta.returnType.toLilaType(),
            effects: fnMeta.effects.lilaEffectSet
        )
        frame.registers[dst] = .pointer(kind: .single(isMutable: false), target: .heapBox(VMHeapBox(.invocation(invBox))))
    }

    private func executeReflectMethod(
        dst: IRReg,
        targetReg: IRReg,
        method: String,
        methodID: IRMethodID?,
        argRegs: [IRReg],
        frame: VMCallFrame
    ) throws {
        let targetVal = frame.registers[targetReg]
        let args = argRegs.map { frame.registers[$0] }
        if case .objectVal(let tid, _, _) = targetVal,
           let methodID,
           tid >= 0 && tid < module.objects.count,
           let entry = module.objects[tid].methodEntry(id: methodID) {
            try pushCallFrame(funcID: entry.funcID, captures: [], args: [targetVal] + args, dstReg: dst)
            return
        }
        guard case .comptime(let host, _, _) = mode else {
            throw LilaRuntimeError.invalidControlFlow("reflect method cannot execute at runtime")
        }
        if let aware = host as? VMTypeMetadataAwareComptimeHost {
            frame.registers[dst] = try aware.evaluateReflectMethod(
                target: targetVal,
                method: method,
                args: args,
                module: module,
                metadata: typeMetadata
            )
        } else {
            frame.registers[dst] = try host.evaluateReflectMethod(
                target: targetVal,
                method: method,
                args: args,
                module: module
            )
        }
    }

    func pushCallFrame(
        funcID: IRFuncID,
        captures: [VMCaptureCell],
        args: [VMValue],
        dstReg: IRReg?,
        isDropFrame: Bool = false,
        lazyGlobalID: IRGlobalID? = nil,
        lazyGlobalGroupID: Int? = nil,
        allowsGlobalInitStores: Bool = false,
        invocationBorrowedDrops: [VMBorrowedDrop] = []
    ) throws {
        if mode.isComptime && callStack.count >= maxCallDepth {
            throw LilaCompileError.comptimeLimitExceeded("exceeded maximum recursion depth (\(maxCallDepth))")
        }
        guard funcID >= 0 && funcID < module.functions.count else {
            throw LilaRuntimeError.undefinedFunction("unknown function")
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
            lazyGlobalGroupID: lazyGlobalGroupID,
            allowsGlobalInitStores: allowsGlobalInitStores,
            invocationBorrowedDrops: invocationBorrowedDrops
        )
        // A deinit frame suspends all pending drops beneath its own boundary;
        // ordinary frames inherit that boundary so nested drains cannot cross it.
        newFrame.dropStackFloor = isDropFrame ? dropStack.count : (callStack.last?.dropStackFloor ?? 0)
        for (idx, reg) in fn.paramRegisters.enumerated() {
            newFrame.registers[reg] = args[idx]
        }
        if fn.isIsolatedObjectMethod, !args.isEmpty, let region = try extractRegion(from: args[0]) {
            regionStack.append(region)
            newFrame.pushedRegionCount += 1
        }
        callStack.append(newFrame)
    }

    func collectInvocationBorrowedDrops(funcID: IRFuncID, args: [VMValue]) -> [VMBorrowedDrop] {
        guard funcID >= 0 && funcID < module.functions.count else { return [] }
        let fn = module.functions[funcID]
        var drops: [VMBorrowedDrop] = []
        for (idx, param) in fn.params.enumerated() where idx < args.count {
            if !param.passMode.calleeOwnsParameter && module.typeNeedsDrop(param.irType) {
                drops.append(VMBorrowedDrop(value: args[idx], type: param.irType))
            }
        }
        return drops
    }

    func handleReturn(value: VMValue) throws -> VMValue? {
        let finished = callStack.removeLast()
        if finished.pushedRegionCount > 0 {
            let popCount = min(finished.pushedRegionCount, regionStack.count)
            if popCount > 0 {
                regionStack.removeLast(popCount)
            }
            finished.pushedRegionCount = 0
        }
        let threadName = LilaTaskContext.threadName
        for mon in finished.heldMonitors.reversed() {
            mon.monitor.unlock(for: threadName)
        }
        let initGroupID = finished.lazyGlobalGroupID
        if let groupID = initGroupID {
            evaluatingGlobalGroups.remove(groupID)
            initializedGlobalGroups.insert(groupID)
        }
        if let gid = finished.lazyGlobalID {
            if initGroupID == nil {
                evaluatingGlobals.remove(gid)
                globals.set(gid, value: value)
            }
        }
        if finished.isDropFrame {
            try drainDrops()
            return nil
        }
        if let caller = callStack.last {
            if let dst = finished.dstReg {
                if initGroupID != nil, let gid = finished.lazyGlobalID {
                    guard let stored = globals.get(gid) else {
                        throw LilaRuntimeError.invalidControlFlow("grouped global initializer did not initialize '\(module.globals[gid].name)'")
                    }
                    caller.registers[dst] = stored
                } else {
                    caller.registers[dst] = value
                }
            }
            if !finished.invocationBorrowedDrops.isEmpty {
                for borrowed in finished.invocationBorrowedDrops {
                    enqueueDrop(borrowed.value, type: borrowed.type)
                }
                try drainDrops()
            }
            return nil
        }
        if initGroupID != nil, let gid = finished.lazyGlobalID {
            guard let stored = globals.get(gid) else {
                throw LilaRuntimeError.invalidControlFlow("grouped global initializer did not initialize '\(module.globals[gid].name)'")
            }
            return stored
        }
        return value
    }

    // MARK: - Deterministic Cleanup (`dropStack`)

    private func enqueueDroppableFields(_ fields: [VMValue], fieldTypes: [IRType]) {
        // Push in forward order onto LIFO dropStack so fields drop in reverse declaration order.
        for (idx, fVal) in fields.enumerated() where idx < fieldTypes.count {
            if module.typeNeedsDrop(fieldTypes[idx]) {
                enqueueDrop(fVal, type: fieldTypes[idx])
            }
        }
    }

    private func enqueueDeinitFrame(
        for val: VMValue,
        isStruct: Bool,
        typeID: Int,
        deinitFunc: IRFuncID
    ) throws {
        let tmpBox = VMHeapBox(val)
        dropStack.append(.dropFieldsAfterDeinit(box: tmpBox, isStruct: isStruct, typeID: typeID))
        try pushCallFrame(
            funcID: deinitFunc,
            captures: [],
            args: [.ref(.heapBox(tmpBox))],
            dstReg: nil,
            isDropFrame: true
        )
    }

    func drainDrops() throws {
        let floor = callStack.last?.dropStackFloor ?? 0
        guard floor <= dropStack.count else {
            throw LilaRuntimeError.invalidControlFlow("drop stack below active frame boundary")
        }
        while dropStack.count > floor, let action = dropStack.popLast() {
            switch action {
            case .dropFieldsAfterDeinit(let box, let isStruct, let typeID):
                if isStruct {
                    guard module.structs.indices.contains(typeID) else {
                        throw LilaRuntimeError.invalidControlFlow("invalid struct type id \(typeID) after deinit")
                    }
                    if case .structVal(_, let fields) = box.value {
                        enqueueDroppableFields(fields, fieldTypes: module.structs[typeID].fields.map(\.irType))
                    }
                } else {
                    guard module.objects.indices.contains(typeID) else {
                        throw LilaRuntimeError.invalidControlFlow("invalid object type id \(typeID) after deinit")
                    }
                    if case .objectVal(_, let fields, _) = box.value {
                        enqueueDroppableFields(fields, fieldTypes: module.objects[typeID].fields.map(\.irType))
                    }
                }

            case .disposeRegion(let region):
                let evicted = region.disposeAll()
                for val in evicted {
                    enqueueDrop(val)
                }

            case .dropBuffer(let elements, let layout, let remaining):
                if try dropBufferStorage(elements: elements, layout: layout, remaining: remaining) {
                    return
                }

            case .dropValue(let val, let type):
                if case .buffer = val {
                    enqueueDrop(val, type: type)
                    continue
                }
                if try dropSingleValue(val, type: type) {
                    return
                }
            }
        }
    }

    private func valueMayNeedDropWork(_ value: VMValue) -> Bool {
        switch value {
        case .structVal, .objectVal, .unionVal, .buffer, .invocation, .threadHandle, .closure:
            return true
        case .pointer(let kind, let target):
            if case .single = kind, case .heapBox(let box) = target, !box.isCleanedUp {
                return true
            }
            return false
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .uninitialized,
             .syncObject, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .ref, .captureCell, .function,
             .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType, .invocationInfo, .methodReference:
            return false
        }
    }

    /// Traverses initialized buffer slots once (last-to-first) according to the
    /// IR-owned drop strategy. Returns true when an element's deinit frame was
    /// pushed and the outer drain loop must yield until it returns.
    private func dropBufferStorage(
        elements: [VMValue?],
        layout: IRBufferLayout,
        remaining: Int
    ) throws -> Bool {
        guard layout.dropStrategy == .traverseElements else { return false }
        var idx = min(max(remaining, 0), elements.count)
        while idx > 0 {
            idx -= 1
            guard let val = elements[idx] else { continue }
            guard valueMayNeedDropWork(val) else { continue }
            // Resume lower-index slots after child drops/deinit complete.
            if idx > 0 {
                dropStack.append(.dropBuffer(elements: elements, layout: layout, remaining: idx))
            }
            return try dropSingleValue(val, type: layout.elementType)
        }
        return false
    }

    /// Drops one value using its exact IR type when available. Returns true when
    /// execution must yield to a pushed deinit frame before continuing drainDrops.
    private func dropSingleValue(_ val: VMValue, type: IRType?) throws -> Bool {
        switch val {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64,
             .string, .bool, .void, .uninitialized,
             .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType, .invocationInfo, .methodReference, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle,
             .ref, .captureCell:
            return false

        case .syncObject:
            // Synchronized object handles share monitor-guarded fields; a single
            // handle drop does not own or release those fields.
            return false

        case .pointer(let kind, let target):
            guard case .single = kind, case .heapBox(let box) = target, !box.isCleanedUp else {
                return false
            }
            box.isCleanedUp = true
            let pointeeType: IRType?
            if case .pointer(_, let pointee) = type {
                pointeeType = pointee
            } else {
                pointeeType = nil
            }
            enqueueDrop(box.value, type: pointeeType)
            return false

        case .structVal(let tid, let fields):
            guard module.structs.indices.contains(tid) else {
                throw LilaRuntimeError.invalidControlFlow("invalid struct type id \(tid) during drop")
            }
            let layout = module.structs[tid]
            if let deinitFn = layout.deinitFunc {
                try enqueueDeinitFrame(for: val, isStruct: true, typeID: tid, deinitFunc: deinitFn)
                return true
            }
            enqueueDroppableFields(fields, fieldTypes: layout.fields.map(\.irType))
            return false

        case .objectVal(let tid, let fields, let region):
            guard module.objects.indices.contains(tid) else {
                throw LilaRuntimeError.invalidControlFlow("invalid object type id \(tid) during drop")
            }
            let layout = module.objects[tid]
            if let region {
                dropStack.append(.disposeRegion(region))
            }
            if let deinitFn = layout.deinitFunc {
                try enqueueDeinitFrame(for: val, isStruct: false, typeID: tid, deinitFunc: deinitFn)
                return true
            }
            enqueueDroppableFields(fields, fieldTypes: layout.fields.map(\.irType))
            return false

        case .unionVal(let tid, let variantIndex, let fieldValues):
            if module.unions.indices.contains(tid),
               module.unions[tid].variants.indices.contains(variantIndex) {
                let fieldTypes = module.unions[tid].variants[variantIndex].fields.map(\.irType)
                enqueueDroppableFields(fieldValues, fieldTypes: fieldTypes)
            } else {
                for fieldValue in fieldValues {
                    enqueueDrop(fieldValue)
                }
            }
            return false

        case .buffer:
            enqueueDrop(val, type: type)
            return false

        case .invocation(let invBox):
            if let unconsumed = invBox.takeUnconsumedArgsForCleanup() {
                let paramTypes: [IRType]? = module.functions.indices.contains(invBox.funcID)
                    ? module.functions[invBox.funcID].params.map(\.irType)
                    : nil
                for (idx, arg) in unconsumed.enumerated() {
                    let argType: IRType?
                    if let paramTypes, paramTypes.indices.contains(idx) {
                        argType = paramTypes[idx]
                    } else {
                        argType = nil
                    }
                    enqueueDrop(arg, type: argType)
                }
            }
            return false

        case .threadHandle(let handleBox):
            if let orphaned = handleBox.detach() {
                enqueueDrop(orphaned)
            }
            return false

        case .closure(_, let captures):
            for cell in captures {
                enqueueDrop(cell.value)
            }
            return false
        case .function:
            return false
        }
    }

    // MARK: - Per-Instance Isolated Object Region Heap & Mark-Sweep Collector

    func extractRegion(from val: VMValue) throws -> VMRegionHeap? {
        switch val {
        case .objectVal(_, _, let region):
            return region
        case .ref(let r):
            let deref = try Self.readRefStatic(r)
            if case .objectVal(_, _, let region) = deref { return region }
            return nil
        case .pointer(_, let target):
            let deref = try Self.readPointerTarget(target)
            if case .objectVal(_, _, let region) = deref { return region }
            return nil
        default:
            return nil
        }
    }

    private func collectRegion(_ targetRegion: VMRegionHeap) throws {
        targetRegion.resetGCCounter()

        var marker = RegionGCMarker(targetRegion: targetRegion)
        marker.seedRoots(
            callStack: callStack,
            globalValues: globals.snapshotValues(),
            dropActions: dropStack
        )
        marker.markReachable()

        let evicted = targetRegion.evictUnreachable(keeping: marker.reachableSlots)
        if !evicted.isEmpty {
            for val in evicted {
                enqueueDrop(val)
            }
            try drainDrops()
        }
    }
    static func diagnosticOpKey(_ op: BytecodeOp) -> String? {
        if case .binary(_, let binOp, _, _) = op { return "binary:\(binOp.symbol)" }
        if case .unary(_, let unaryOp, _) = op {
            switch unaryOp {
            case .negate: return "unary:-"
            case .not: return "unary:not"
            case .bitNot: return "unary:bitNot"
            }
        }
        if case .numericConvert(_, let target, _) = op { return "convert:\(target.lilaDiagnosticName)" }
        if case .intrinsic(_, let intrinsic, _, _) = op { return "intrinsic:\(intrinsic.rawValue)" }
        if case .callDirect(_, let funcID, _) = op { return "call:\(funcID)" }
        if case .callIndirect = op { return "callIndirect" }
        if case .createInvocation = op { return "createInvocation" }
        if case .makeClosure = op { return "makeClosure" }
        if case .compileError = op { return "compileError" }
        return nil
    }

    static func scalarArgumentHints(frame: VMCallFrame, op: BytecodeOp) -> [String] {
        var regs: [IRReg] = []
        if case .callDirect(_, _, let args) = op {
            regs = args
        } else if case .callIndirect(_, _, let args) = op {
            regs = args
        } else if case .intrinsic(_, _, _, let args) = op {
            regs = args
        } else if case .createInvocation(_, _, _, let args) = op {
            regs = args
        }
        var hints: [String] = []
        for reg in regs where reg >= 0 && reg < frame.registers.count {
            let value = frame.registers[reg]
            if case .int8(let v) = value { hints.append(String(v)) }
            else if case .int16(let v) = value { hints.append(String(v)) }
            else if case .int32(let v) = value { hints.append(String(v)) }
            else if case .int64(let v) = value { hints.append(String(v)) }
            else if case .uint8(let v) = value { hints.append(String(v)) }
            else if case .uint16(let v) = value { hints.append(String(v)) }
            else if case .uint32(let v) = value { hints.append(String(v)) }
            else if case .uint64(let v) = value { hints.append(String(v)) }
        }
        return hints
    }

}
