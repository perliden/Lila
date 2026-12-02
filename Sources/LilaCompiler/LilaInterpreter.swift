// LilaInterpreter.swift
//
// Tree-walk interpreter for the LILA language.
// Executes the AST produced by LilaParser.

import Foundation

// MARK: - Runtime Values

/// Heap-allocated mutable cell backing LILA pointer values (`single`, `multiple`, and `local`).
public final class LilaHeapBox: @unchecked Sendable {
    public var value: LilaValue
    public var isCleanedUp: Bool = false

    public init(_ value: LilaValue) {
        self.value = value
    }
}

/// Asynchronous FIFO reentrant monitor keyed by `LiThread` identity (`LilaTaskContext.threadName`).
public final class LilaReentrantMonitor: @unchecked Sendable {
    private let stateLock = NSLock()
    private var ownerThread: String? = nil
    private var recursionDepth: Int = 0
    private var waiters: [(thread: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init() {}

    public func lock(for thread: String) async {
        let acquiredImmediately: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if ownerThread == nil || ownerThread == thread {
                ownerThread = thread
                recursionDepth += 1
                return true
            }
            return false
        }()
        if acquiredImmediately { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            if ownerThread == nil || ownerThread == thread {
                ownerThread = thread
                recursionDepth += 1
                stateLock.unlock()
                continuation.resume()
            } else {
                waiters.append((thread: thread, continuation: continuation))
                stateLock.unlock()
            }
        }
    }

    public func unlock(for thread: String) {
        stateLock.lock()
        guard ownerThread == thread, recursionDepth > 0 else {
            stateLock.unlock()
            return
        }
        recursionDepth -= 1
        if recursionDepth > 0 {
            stateLock.unlock()
            return
        }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            ownerThread = next.thread
            recursionDepth = 1
            stateLock.unlock()
            next.continuation.resume()
        } else {
            ownerThread = nil
            stateLock.unlock()
        }
    }
}

/// Shared heap box backing a `synchronized object` instance, pairing its field storage with a reentrant monitor.
public final class LilaSynchronizedBox: @unchecked Sendable {
    public let monitor = LilaReentrantMonitor()
    private let fieldsLock = NSLock()
    private var storage: [String: LilaValue]

    public init(fields: [String: LilaValue]) {
        self.storage = fields
    }

    public func getField(_ name: String) -> LilaValue? {
        fieldsLock.lock()
        defer { fieldsLock.unlock() }
        return storage[name]
    }

    public func setField(_ name: String, value: LilaValue) {
        fieldsLock.lock()
        storage[name] = value
        fieldsLock.unlock()
    }
}

/// Runtime box backing `Invocation<R>` — consumes at most once via `execute` or `LiThread.launch`.
public final class LilaInvocationBox: @unchecked Sendable {
    public let function: LilaFunction
    public let args: [LilaValue]
    private let lock = NSLock()
    private var consumed: Bool = false

    public var returnType: LilaType { function.returnType }
    public var effects: LilaEffectSet { function.effects }
    public var isPure: Bool { function.isPure }

    public init(function: LilaFunction, args: [LilaValue]) {
        self.function = function
        self.args = args
    }

    public func consume() -> (LilaFunction, [LilaValue])? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        return (function, args)
    }

    public func takeUnconsumedArgsForCleanup() -> [LilaValue]? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        return args
    }
}

/// Runtime box backing `LiThreadHandle<R>` — manages Swift `Task` lifecycle, `join`, and detachment.
public final class LilaThreadHandleBox: @unchecked Sendable {
    public enum JoinAction {
        case immediate(LilaValue)
        case awaitTask(Task<LilaValue, Error>)
    }

    private enum State {
        case running
        case joining
        case completed(LilaValue)
        case failed(Error)
        case joined
        case detached
    }

    public let returnType: LilaType
    public let threadName: String
    private let lock = NSLock()
    private var task: Task<LilaValue, Error>?
    private var state: State = .running

    public init(returnType: LilaType, threadName: String) {
        self.returnType = returnType
        self.threadName = threadName
    }

    public func attachTask(_ task: Task<LilaValue, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if case .running = state {
            self.task = task
        }
    }

    /// Transitions when worker finishes normally. Returns `true` if handle was already detached (worker must clean up `value`).
    public func finish(with value: LilaValue) -> Bool {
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

    /// Detaches an unjoined handle on scope exit; returns an orphaned completed value if the thread already finished.
    public func detach() -> LilaValue? {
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

/// Runtime value representation for LILA.
public enum LilaValue: Equatable, Sendable, CustomStringConvertible {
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
    case boolean(Bool)
    case void
    case structInstance(type: String, fields: [String: LilaValue])
    case objectInstance(type: String, fields: [String: LilaValue])
    case synchronizedObject(type: String, box: LilaSynchronizedBox)
    case unionInstance(type: String, variant: String, fieldNames: [String], fieldValues: [LilaValue])
    case buffer(elements: [LilaValue?], capacity: Int)
    /// A reference to a named function. No allocation: it shares the declared function.
    case function(LilaFunction)
    /// Pointer to a boxed value on the heap (or temporary local wrapper).
    case pointer(kind: LilaPointerKind, box: LilaHeapBox)
    /// Deferred call invocation created via `invocation fn(args...)`.
    case invocation(LilaInvocationBox)
    /// Running or completed spawned thread handle from `LiThread.launch`.
    case threadHandle(LilaThreadHandleBox)

    public static func == (lhs: LilaValue, rhs: LilaValue) -> Bool {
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
        case (.boolean(let a), .boolean(let b)): return a == b
        case (.void, .void): return true
        case (.structInstance(let t1, let f1), .structInstance(let t2, let f2)):
            return t1 == t2 && f1 == f2
        case (.objectInstance(let t1, let f1), .objectInstance(let t2, let f2)):
            guard t1 == t2 else { return false }
            if t1.hasPrefix("\(LilaStdlibNames.array)__mono<"),
               case .int64(let len1)? = f1["len"],
               case .int64(let len2)? = f2["len"],
               case .buffer(let e1, _)? = f1["storage"],
               case .buffer(let e2, _)? = f2["storage"] {
                guard len1 == len2, len1 >= 0 else { return false }
                let count = Int(len1)
                guard count <= e1.count && count <= e2.count else { return false }
                for i in 0..<count {
                    if e1[i] != e2[i] { return false }
                }
                return true
            }
            return f1 == f2
        case (.synchronizedObject(let t1, let b1), .synchronizedObject(let t2, let b2)):
            return t1 == t2 && b1 === b2
        case (.unionInstance(let t1, let v1, let fn1, let fv1), .unionInstance(let t2, let v2, let fn2, let fv2)):
            return t1 == t2 && v1 == v2 && fn1 == fn2 && fv1 == fv2
        case (.buffer(let e1, let c1), .buffer(let e2, let c2)):
            return c1 == c2 && e1 == e2
        case (.function(let a), .function(let b)):
            return a == b
        case (.pointer(let k1, let b1), .pointer(let k2, let b2)):
            return k1 == k2 && b1 === b2
        case (.invocation(let a), .invocation(let b)):
            return a === b
        case (.threadHandle(let a), .threadHandle(let b)):
            return a === b
        default:
            return false
        }
    }

    public var description: String {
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
        case .string(let v):
            return v
        case .boolean(let v):
            return String(v)
        case .void:
            return ""
        case .structInstance(let type, let fields):
            let sortedFields = fields.sorted(by: { $0.key < $1.key })
            let fieldStrs = sortedFields.map { "\($0.key): \($0.value.description)" }
            return "\(type)(\(fieldStrs.joined(separator: ", ")))"
        case .objectInstance(let type, let fields):
            if type.hasPrefix("\(LilaStdlibNames.array)__mono<"),
               case .int64(let len)? = fields["len"],
               case .buffer(let elems, _)? = fields["storage"] {
                let count = max(0, min(Int(len), elems.count))
                let parts = (0..<count).map { elems[$0]?.description ?? "<uninit>" }
                return "[\(parts.joined(separator: ", "))]"
            }
            if type.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<"),
               case .buffer(let elems, _)? = fields["storage"] {
                let parts = elems.map { $0?.description ?? "<uninit>" }
                return "[\(parts.joined(separator: ", "))]"
            }
            let sortedFields = fields.sorted(by: { $0.key < $1.key })
            let fieldStrs = sortedFields.map { "\($0.key): \($0.value.description)" }
            return "\(type)(\(fieldStrs.joined(separator: ", ")))"
        case .synchronizedObject(let type, _):
            return "<synchronized \(type)>"
        case .unionInstance(_, let variant, let fieldNames, let fieldValues):
            if fieldValues.isEmpty {
                return variant
            }
            let fieldStrs = zip(fieldNames, fieldValues).map { "\($0): \($1.description)" }
            return "\(variant)(\(fieldStrs.joined(separator: ", ")))"
        case .buffer(_, let capacity):
            return "<buffer capacity=\(capacity)>"
        case .function(let fn):
            return "<function \(fn.name.split(separator: "#").first.map(String.init) ?? fn.name)>"
        case .pointer(_, let box):
            return box.value.description
        case .invocation(let box):
            let fnName = box.function.name.split(separator: "#").first.map(String.init) ?? box.function.name
            return "<invocation \(fnName) -> \(box.returnType.descriptionName)>"
        case .threadHandle(let box):
            return "<thread \(box.threadName) -> \(box.returnType.descriptionName)>"
        }
    }

    public var typeName: String {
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
        case .boolean: return "Bool"
        case .void: return "Void"
        case .structInstance(let type, _), .objectInstance(let type, _), .synchronizedObject(let type, _), .unionInstance(let type, _, _, _): return type
        case .buffer: return "__Buffer"
        case .function(let fn): return fn.functionType.descriptionName
        case .pointer(let kind, let box): return "\(kind.modifierDescription) \(box.value.typeName)"
        case .invocation(let box): return LilaType.invocation(returnType: box.returnType, effects: box.effects, isPure: box.isPure).descriptionName
        case .threadHandle(let box): return LilaType.threadHandle(returnType: box.returnType).descriptionName
        }
    }

    public var lilaType: LilaType {
        switch self {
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
        case .boolean: return .bool
        case .void: return .void
        case .structInstance(let type, _), .objectInstance(let type, _), .synchronizedObject(let type, _), .unionInstance(let type, _, _, _): return .custom(type)
        case .buffer: return .buffer(.void)
        case .function(let fn): return fn.functionType
        case .pointer(let kind, let box): return .pointer(kind, box.value.lilaType)
        case .invocation(let box): return .invocation(returnType: box.returnType, effects: box.effects, isPure: box.isPure)
        case .threadHandle(let box): return .threadHandle(returnType: box.returnType)
        }
    }

    static func builtInCompare(_ lhs: LilaValue, _ rhs: LilaValue) -> Int64? {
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
        case (.boolean(let a), .boolean(let b)):
            if a == b { return 0 }
            return a ? 1 : -1
        default:
            return nil
        }
    }

    static func builtInHash(_ value: LilaValue) -> UInt64? {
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
        case .int8(let v):
            mixByte(11)
            mixInt(v)
        case .int16(let v):
            mixByte(1)
            mixInt(v)
        case .int32(let v):
            mixByte(2)
            mixInt(v)
        case .int64(let v):
            mixByte(3)
            mixInt(v)
        case .uint8(let v):
            mixByte(12)
            mixInt(v)
        case .uint16(let v):
            mixByte(4)
            mixInt(v)
        case .uint32(let v):
            mixByte(5)
            mixInt(v)
        case .uint64(let v):
            mixByte(6)
            mixInt(v)
        case .float32(let v):
            mixByte(7)
            let normalizedBits: UInt32
            if v.isNaN {
                normalizedBits = Float.nan.bitPattern
            } else if v == 0.0 {
                normalizedBits = Float(0.0).bitPattern
            } else {
                normalizedBits = v.bitPattern
            }
            mixInt(normalizedBits)
        case .float64(let v):
            mixByte(8)
            let normalizedBits: UInt64
            if v.isNaN {
                normalizedBits = Double.nan.bitPattern
            } else if v == 0.0 {
                normalizedBits = Double(0.0).bitPattern
            } else {
                normalizedBits = v.bitPattern
            }
            mixInt(normalizedBits)
        case .string(let s):
            mixByte(9)
            for b in s.utf8 {
                mixByte(b)
            }
        case .boolean(let b):
            mixByte(10)
            mixByte(b ? 1 : 0)
        default:
            return nil
        }
        return h
    }
}

// MARK: - Runtime Errors

public enum LilaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    case undefinedVariable(String)
    case duplicateVariable(String)
    case cannotAssignToImmutableVariable(String)
    case undefinedFunction(String)
    case undefinedType(String)
    case undefinedMember(type: String, member: String)
    case argumentCountMismatch(expected: Int, actual: Int)
    case missingStructField(structName: String, fieldName: String)
    case unknownStructField(structName: String, fieldName: String)
    case typeMismatch(expected: String, actual: String)
    case divisionByZero
    case integerOverflow
    case invalidShiftAmount(amount: String, type: String, bitWidth: Int)
    case conversionOverflow(from: String, to: String)
    case invalidControlFlow(String)
    case returnOutsideFunction
    case missingEntryPoint(String)
    case invalidEntryPoint(String)
    case invalidTopLevelStatement(String)
    case selfOutsideObject
    case inaccessibleMember(type: String, member: String)
    case cannotAssignToImmutableField(type: String, field: String)
    case mutatingInNonMutatingMethod(member: String)
    case cannotMutateTemporary(method: String)
    case uninitializedField(type: String, field: String)
    case missingObjectField(objectName: String, fieldName: String)
    case unknownObjectField(objectName: String, fieldName: String)
    case duplicateArgumentLabel(type: String, label: String)
    case trap(String)
    case threadError(thread: String, message: String)

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "runtime error: undefined variable '\(name)'"
        case .duplicateVariable(let name):
            return "runtime error: variable '\(name)' has already been declared in this scope"
        case .cannotAssignToImmutableVariable(let name):
            return "runtime error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            return "runtime error: undefined function '\(name)'"
        case .undefinedType(let name):
            return "runtime error: undefined type '\(name)'"
        case .undefinedMember(let type, let member):
            return "runtime error: type '\(type)' has no member '\(member)'"
        case .argumentCountMismatch(let expected, let actual):
            return "runtime error: argument count mismatch: expected \(expected), found \(actual)"
        case .missingStructField(let structName, let fieldName):
            return "runtime error: missing field '\(fieldName)' for struct '\(structName)'"
        case .unknownStructField(let structName, let fieldName):
            return "runtime error: unknown field '\(fieldName)' for struct '\(structName)'"
        case .typeMismatch(let expected, let actual):
            return "runtime error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .divisionByZero:
            return "runtime error: division by zero"
        case .integerOverflow:
            return "runtime error: integer arithmetic overflow"
        case .invalidShiftAmount(let amount, let type, let bitWidth):
            return "runtime error: shift amount '\(amount)' is out of range for '\(type)' (valid range: 0..<\(bitWidth))"
        case .conversionOverflow(let from, let to):
            return "runtime error: numeric conversion from '\(from)' to '\(to)' overflowed"
        case .invalidControlFlow(let msg):
            return "runtime error: \(msg)"
        case .returnOutsideFunction:
            return "runtime error: return outside of function"
        case .missingEntryPoint(let name):
            return "runtime error: missing entry point '\(name)'"
        case .invalidEntryPoint(let msg):
            return "runtime error: invalid entry point: \(msg)"
        case .invalidTopLevelStatement(let msg):
            return "runtime error: executable statement '\(msg)' is not allowed at the top level; code must be placed inside a function such as 'main'"
        case .selfOutsideObject:
            return "runtime error: 'self' can only be used inside an object method or initializer"
        case .inaccessibleMember(let type, let member):
            return "runtime error: member '\(member)' of object '\(type)' is private"
        case .cannotAssignToImmutableField(let type, let field):
            return "runtime error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .mutatingInNonMutatingMethod(let member):
            return "runtime error: cannot mutate 'self' via '\(member)' inside a non-mutating method"
        case .cannotMutateTemporary(let method):
            return "runtime error: cannot call mutating method '\(method)' on a temporary value"
        case .uninitializedField(let type, let field):
            return "runtime error: field '\(field)' of object '\(type)' is not initialized"
        case .missingObjectField(let objectName, let fieldName):
            return "runtime error: missing field '\(fieldName)' for object '\(objectName)'"
        case .unknownObjectField(let objectName, let fieldName):
            return "runtime error: unknown field '\(fieldName)' for object '\(objectName)'"
        case .duplicateArgumentLabel(let type, let label):
            return "runtime error: duplicate argument label '\(label)' in constructor for '\(type)'"
        case .trap(let msg):
            return "runtime error: \(msg)"
        case .threadError(let thread, let msg):
            return "runtime error in thread '\(thread)': \(msg)"
        }
    }
}

// MARK: - Control Flow Outcomes

private enum StmtOutcome {
    case next
    case breakLoop
    case continueLoop
    case returnValue(LilaValue)
}

// MARK: - Type Matching

extension LilaType {
    /// Checks whether a runtime value matches this declared type.
    private func runtimeEquivalent(_ other: LilaType) -> Bool {
        if self == other { return true }
        return LilaTypeChecker.mangleType(self) == LilaTypeChecker.mangleType(other)
    }

    public func matches(value: LilaValue) -> Bool {
        switch (self, value) {
        case (.int8, .int8),
             (.int16, .int16),
             (.int32, .int32),
             (.int64, .int64),
             (.uint8, .uint8),
             (.uint16, .uint16),
             (.uint32, .uint32),
             (.uint64, .uint64),
             (.float32, .float32),
             (.float64, .float64),
             (.string, .string),
             (.bool, .boolean),
             (.void, .void):
            return true
        case (.custom(let expectedName), .structInstance(let actualName, _)),
             (.custom(let expectedName), .objectInstance(let actualName, _)),
             (.custom(let expectedName), .synchronizedObject(let actualName, _)),
             (.custom(let expectedName), .unionInstance(let actualName, _, _, _)):
            return expectedName == actualName
        case (.generic, .structInstance(let actualName, _)),
             (.generic, .objectInstance(let actualName, _)),
             (.generic, .synchronizedObject(let actualName, _)),
             (.generic, .unionInstance(let actualName, _, _, _)):
            return LilaTypeChecker.mangleType(self) == actualName
        case (.buffer, .buffer):
            return true
        case (.function(let expParams, let expRet, let expEffects, let expPure), .function(let fn)):
            return expParams.count == fn.params.count
                && zip(expParams, fn.params.map(\.type)).allSatisfy { $0.runtimeEquivalent($1) }
                && expRet.runtimeEquivalent(fn.returnType)
                && fn.effects.isSubset(of: expEffects)
                && (!expPure || fn.isPure)
        case (.invocation(let expRet, let expEffects, let expPure), .invocation(let box)):
            return expRet.runtimeEquivalent(box.returnType)
                && box.effects.isSubset(of: expEffects)
                && (!expPure || box.isPure)
        case (.threadHandle(let expRet), .threadHandle(let box)):
            return expRet.runtimeEquivalent(box.returnType)
        case (.pointer(let expKind, let expPointee), .pointer(let actKind, let box)):
            switch expKind {
            case .local(_, let expMut):
                if expMut && !actKind.isMutable {
                    return false
                }
            case .single(let expMut):
                guard case .single(let actMut) = actKind else { return false }
                if expMut && !actMut { return false }
            case .multiple(let expMut):
                guard case .multiple(let actMut) = actKind else { return false }
                if expMut != actMut { return false }
            }
            return expPointee.matches(value: box.value)
        default: return false
        }
    }
}

// MARK: - Environment / Scoping

/// Stored information for a variable binding in an environment.
public struct LilaBinding: Equatable, Sendable {
    public var value: LilaValue
    public let type: LilaType
    public let isMutable: Bool
    public var isMoved: Bool

    public init(value: LilaValue, type: LilaType, isMutable: Bool, isMoved: Bool = false) {
        self.value = value
        self.type = type
        self.isMutable = isMutable
        self.isMoved = isMoved
    }
}

public struct LilaStructDef: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]
    public let deinitBody: [LilaStmt]?
    let fieldsByName: [String: LilaStructField]

    public init(name: String, fields: [LilaStructField], deinitBody: [LilaStmt]? = nil) {
        self.name = name
        self.fields = fields
        self.deinitBody = deinitBody
        self.fieldsByName = Dictionary(fields.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

public struct LilaUnionDef: Equatable, Sendable {
    public let name: String
    public let variants: [LilaUnionVariant]
    let variantsByName: [String: LilaUnionVariant]

    public init(name: String, variants: [LilaUnionVariant]) {
        self.name = name
        self.variants = variants
        self.variantsByName = Dictionary(variants.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

public final class LilaObjectDef: @unchecked Sendable {
    public let name: String
    public let isSynchronized: Bool
    public let fields: [LilaObjectField]
    let fieldsByName: [String: LilaObjectField]
    public let initializer: LilaObjectInit?
    public let deinitBody: [LilaStmt]?
    public let methods: [String: LilaObjectMethod]
    public let closureEnv: LilaEnvironment

    public init(
        name: String,
        isSynchronized: Bool = false,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitBody: [LilaStmt]? = nil,
        methods: [LilaObjectMethod],
        closureEnv: LilaEnvironment
    ) {
        self.name = name
        self.isSynchronized = isSynchronized
        self.fields = fields
        self.fieldsByName = Dictionary(fields.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.initializer = initializer
        self.deinitBody = deinitBody
        var methodMap: [String: LilaObjectMethod] = [:]
        for method in methods {
            methodMap[method.name] = method
        }
        self.methods = methodMap
        self.closureEnv = closureEnv
    }
}

public enum LilaSelfMode: Equatable, Sendable {
    case readOnly
    case mutating
    case initializing
    case deinitializing
}

public final class LilaSelfContext: @unchecked Sendable {
    public let objectDef: LilaObjectDef?
    public let structDef: LilaStructDef?
    public let synchronizedBox: LilaSynchronizedBox?
    public var fields: [String: LilaValue]
    public let mode: LilaSelfMode
    public var assignedLetFields: Set<String> = []

    public var typeName: String {
        objectDef?.name ?? structDef?.name ?? ""
    }

    public init(objectDef: LilaObjectDef, fields: [String: LilaValue], mode: LilaSelfMode) {
        self.objectDef = objectDef
        self.structDef = nil
        self.synchronizedBox = nil
        self.fields = fields
        self.mode = mode
    }

    public init(objectDef: LilaObjectDef, synchronizedBox: LilaSynchronizedBox, mode: LilaSelfMode) {
        self.objectDef = objectDef
        self.structDef = nil
        self.synchronizedBox = synchronizedBox
        self.fields = [:]
        self.mode = mode
    }

    public init(structDef: LilaStructDef, fields: [String: LilaValue], mode: LilaSelfMode) {
        self.objectDef = nil
        self.structDef = structDef
        self.synchronizedBox = nil
        self.fields = fields
        self.mode = mode
    }

    public func getField(_ name: String) -> LilaValue? {
        if let synchronizedBox {
            return synchronizedBox.getField(name)
        }
        return fields[name]
    }

    public func setField(_ name: String, value: LilaValue) {
        if let synchronizedBox {
            synchronizedBox.setField(name, value: value)
        } else {
            fields[name] = value
        }
    }

    public var asValue: LilaValue {
        if let objectDef {
            if let synchronizedBox {
                return .synchronizedObject(type: objectDef.name, box: synchronizedBox)
            }
            return .objectInstance(type: objectDef.name, fields: fields)
        }
        return .structInstance(type: structDef?.name ?? "", fields: fields)
    }
}

public final class LilaFunction: @unchecked Sendable {
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let closureEnv: LilaEnvironment
    public let effects: LilaEffectSet
    public let isPure: Bool
    public var ownedCaptures: [LilaValue]

    public init(
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        closureEnv: LilaEnvironment,
        effects: LilaEffectSet = .none,
        isPure: Bool = false,
        ownedCaptures: [LilaValue] = []
    ) {
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
        self.closureEnv = closureEnv
        self.effects = effects
        self.isPure = isPure
        self.ownedCaptures = ownedCaptures
    }

    public var functionType: LilaType {
        .function(params: params.map(\.type), returnType: returnType, effects: effects, isPure: isPure)
    }
}

extension LilaFunction: Equatable {
    /// Function equality is not a language feature; this is identity, used only for value plumbing.
    public static func == (lhs: LilaFunction, rhs: LilaFunction) -> Bool { lhs === rhs }
}

// MARK: - Task-Local Concurrency & Execution Context

/// Per-Swift-Task temporary frame stack and cooperative yield counter.
final class LilaTempFrameStack: @unchecked Sendable {
    private var frames: [[LilaValue]] = []
    private var stepCounter: UInt64 = 0

    var depth: Int { frames.count }

    func push() {
        frames.append([])
    }

    func pop() -> [LilaValue] {
        frames.popLast() ?? []
    }

    func record(_ value: LilaValue) {
        guard !frames.isEmpty else { return }
        frames[frames.count - 1].append(value)
    }

    func shouldYield() -> Bool {
        stepCounter &+= 1
        return (stepCounter & 0xFF) == 0
    }
}

/// Shared coordinator for a single top-level program run: assigns thread names, tracks active worker tasks, and propagates fatal thread errors.
final class LilaThreadCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var nextThreadId: Int = 0
    private var activeTaskCancels: [Int: @Sendable () -> Void] = [:]
    private var fatalError: Error? = nil

    func allocateThread() -> (id: Int, name: String) {
        lock.lock()
        defer { lock.unlock() }
        nextThreadId += 1
        let id = nextThreadId
        return (id, "LiThread-\(id)")
    }

    func registerTask(id: Int, task: Task<LilaValue, Error>) {
        registerCancelableTask(id: id) { task.cancel() }
    }

    func registerCancelableTask(id: Int, cancel: @escaping @Sendable () -> Void) {
        lock.lock()
        let shouldCancel = (fatalError != nil)
        if !shouldCancel {
            activeTaskCancels[id] = cancel
        }
        lock.unlock()
        if shouldCancel {
            cancel()
        }
    }

    func unregisterTask(id: Int) {
        lock.lock()
        activeTaskCancels.removeValue(forKey: id)
        lock.unlock()
    }

    func recordFatalError(_ error: Error) {
        lock.lock()
        if fatalError == nil {
            fatalError = error
        }
        let cancels = Array(activeTaskCancels.values)
        lock.unlock()
        for cancel in cancels {
            cancel()
        }
    }

    func checkFatalError() throws {
        lock.lock()
        let err = fatalError
        lock.unlock()
        if let err {
            throw err
        }
    }

    func cancelAllRemaining() {
        lock.lock()
        let cancels = Array(activeTaskCancels.values)
        activeTaskCancels.removeAll()
        lock.unlock()
        for cancel in cancels {
            cancel()
        }
    }
}

enum LilaTaskContext {
    @TaskLocal static var tempFrames: LilaTempFrameStack?
    @TaskLocal static var threadName: String = "main"
    @TaskLocal static var coordinator: LilaThreadCoordinator?
}

/// Lexical scope environment chain.
public final class LilaEnvironment: @unchecked Sendable {
    private var bindings: [String: LilaBinding] = [:]
    private var declarationOrder: [String] = []
    private var functions: [String: LilaFunction] = [:]
    private var structs: [String: LilaStructDef] = [:]
    private var unions: [String: LilaUnionDef] = [:]
    private var objects: [String: LilaObjectDef] = [:]
    public let parent: LilaEnvironment?
    public let selfContext: LilaSelfContext?
    public let privateAccessType: String?
    public lazy var typeEnv: LilaTypeEnv = LilaTypeEnv()
    var vmState: LilaVMReplState? = nil
    private var statementTempFrames: [[LilaValue]] = []

    var rootEnv: LilaEnvironment {
        parent?.rootEnv ?? self
    }

    var tempFrameDepth: Int {
        if let taskFrames = LilaTaskContext.tempFrames {
            return taskFrames.depth
        }
        return rootEnv.statementTempFrames.count
    }

    func pushTempFrame() {
        if let taskFrames = LilaTaskContext.tempFrames {
            taskFrames.push()
            return
        }
        rootEnv.statementTempFrames.append([])
    }

    func popTempFrame() -> [LilaValue] {
        if let taskFrames = LilaTaskContext.tempFrames {
            return taskFrames.pop()
        }
        return rootEnv.statementTempFrames.popLast() ?? []
    }

    func recordTemporary(_ value: LilaValue) {
        if let taskFrames = LilaTaskContext.tempFrames {
            taskFrames.record(value)
            return
        }
        let root = rootEnv
        guard !root.statementTempFrames.isEmpty else { return }
        root.statementTempFrames[root.statementTempFrames.count - 1].append(value)
    }

    enum CallableResolution {
        case structDef(LilaStructDef)
        case objectDef(LilaObjectDef)
        case function(LilaFunction)
    }

    struct Snapshot {
        let bindings: [String: LilaBinding]
        let declarationOrder: [String]
        let functions: [String: LilaFunction]
        let structs: [String: LilaStructDef]
        let unions: [String: LilaUnionDef]
        let objects: [String: LilaObjectDef]
    }

    func snapshot() -> Snapshot {
        Snapshot(
            bindings: bindings,
            declarationOrder: declarationOrder,
            functions: functions,
            structs: structs,
            unions: unions,
            objects: objects
        )
    }

    func restore(_ snap: Snapshot) {
        bindings = snap.bindings
        declarationOrder = snap.declarationOrder
        functions = snap.functions
        structs = snap.structs
        unions = snap.unions
        objects = snap.objects
    }

    func lookupCallable(name: String) -> CallableResolution? {
        var current: LilaEnvironment? = self
        while let env = current {
            if let s = env.structs[name] { return .structDef(s) }
            if let o = env.objects[name] { return .objectDef(o) }
            if let f = env.functions[name] { return .function(f) }
            current = env.parent
        }
        return nil
    }

    public init(parent: LilaEnvironment? = nil, selfContext: LilaSelfContext? = nil, privateAccessType: String? = nil) {
        self.parent = parent
        self.selfContext = selfContext
        self.privateAccessType = privateAccessType
    }

    var hasLocalDeclarations: Bool {
        !functions.isEmpty || !objects.isEmpty || !structs.isEmpty || !unions.isEmpty
    }

    func resetLocalScope() {
        bindings.removeAll(keepingCapacity: true)
        declarationOrder.removeAll(keepingCapacity: true)
    }

    func orderedBindingsForCleanup() -> [(name: String, binding: LilaBinding)] {
        declarationOrder.reversed().compactMap { name in
            guard let binding = bindings[name] else { return nil }
            return (name, binding)
        }
    }

    func resolveVariableScope(name: String) -> LilaEnvironment? {
        if bindings[name] != nil {
            return self
        }
        return parent?.resolveVariableScope(name: name)
    }

    func updateLocalBinding(name: String, transform: (inout LilaBinding) throws -> Void) throws {
        guard var binding = bindings[name] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        try transform(&binding)
        bindings[name] = binding
    }

    /// Defines a new variable in the current local scope.
    public func define(name: String, value: LilaValue, type: LilaType, isMutable: Bool) throws {
        if bindings[name] != nil {
            throw LilaRuntimeError.duplicateVariable(name)
        }
        guard type.matches(value: value) else {
            throw LilaRuntimeError.typeMismatch(expected: type.descriptionName, actual: value.typeName)
        }
        bindings[name] = LilaBinding(value: value, type: type, isMutable: isMutable)
        declarationOrder.append(name)
    }

    /// Looks up a variable binding by name, traversing up the parent chain if necessary.
    public func lookup(name: String) -> LilaBinding? {
        if let binding = bindings[name] {
            return binding
        }
        return parent?.lookup(name: name)
    }

    /// Looks up a variable's value, or throws `undefinedVariable`.
    public func lookupValue(name: String) throws -> LilaValue {
        guard let binding = lookup(name: name) else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        return binding.value
    }

    /// Marks a variable moved via `takes` and returns its value.
    func takeVariable(name: String) throws -> LilaValue {
        guard let scope = resolveVariableScope(name: name),
              var binding = scope.bindings[name] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard !binding.isMoved else {
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'takes'")
        }
        let val = binding.value
        binding.isMoved = true
        scope.bindings[name] = binding
        return val
    }

    /// Marks an already-evaluated variable binding as moved via `takes`.
    func markMoved(name: String) throws {
        guard let scope = resolveVariableScope(name: name),
              var binding = scope.bindings[name] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard !binding.isMoved else {
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'takes'")
        }
        binding.isMoved = true
        scope.bindings[name] = binding
    }

    /// Assigns a new value to an existing variable, returning any previous un-moved value that must be cleaned up.
    func assignCheckingPrevious(name: String, value: LilaValue) throws -> LilaValue? {
        if let binding = bindings[name] {
            guard binding.isMutable else {
                throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
            }
            guard binding.type.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: binding.type.descriptionName, actual: value.typeName)
            }
            let previous = binding.isMoved ? nil : binding.value
            bindings[name] = LilaBinding(value: value, type: binding.type, isMutable: true, isMoved: false)
            return previous
        }
        guard let parent = parent else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        return try parent.assignCheckingPrevious(name: name, value: value)
    }

    func prepareAssignment(name: String, value: LilaValue) throws -> (scope: LilaEnvironment, type: LilaType, previous: LilaValue?) {
        guard let scope = resolveVariableScope(name: name),
              var binding = scope.bindings[name] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard binding.isMutable else {
            throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
        }
        guard binding.type.matches(value: value) else {
            throw LilaRuntimeError.typeMismatch(expected: binding.type.descriptionName, actual: value.typeName)
        }
        let previous = binding.isMoved ? nil : binding.value
        binding.isMoved = true
        scope.bindings[name] = binding
        return (scope, binding.type, previous)
    }

    func commitAssignment(name: String, value: LilaValue, type: LilaType) {
        bindings[name] = LilaBinding(value: value, type: type, isMutable: true, isMoved: false)
    }

    /// Assigns a new value to an existing variable.
    public func assign(name: String, value: LilaValue) throws {
        _ = try assignCheckingPrevious(name: name, value: value)
    }

    /// Assigns a new value to a member field on an existing struct, object, or pointer variable, returning the overwritten value if any.
    public func assignMemberCheckingPrevious(variable: String, member: String, value: LilaValue, callerObjectType: String? = nil) throws -> LilaValue? {
        if let binding = bindings[variable] {
            if case .pointer(let kind, let box) = binding.value {
                guard kind.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableVariable(variable)
                }
                let (updated, previous) = try updatingMember(in: box.value, member: member, value: value, callerObjectType: callerObjectType)
                box.value = updated
                return previous
            }
            guard binding.isMutable else {
                throw LilaRuntimeError.cannotAssignToImmutableVariable(variable)
            }
            let (updated, previous) = try updatingMember(in: binding.value, member: member, value: value, callerObjectType: callerObjectType)
            bindings[variable] = LilaBinding(
                value: updated,
                type: binding.type,
                isMutable: true,
                isMoved: binding.isMoved
            )
            return previous
        }
        guard let parent = parent else {
            throw LilaRuntimeError.undefinedVariable(variable)
        }
        return try parent.assignMemberCheckingPrevious(variable: variable, member: member, value: value, callerObjectType: callerObjectType)
    }

    /// Assigns a new value to a member field on an existing struct, object, or pointer variable.
    public func assignMember(variable: String, member: String, value: LilaValue, callerObjectType: String? = nil) throws {
        _ = try assignMemberCheckingPrevious(variable: variable, member: member, value: value, callerObjectType: callerObjectType)
    }

    private func updatingMember(
        in targetValue: LilaValue,
        member: String,
        value: LilaValue,
        callerObjectType: String?
    ) throws -> (updated: LilaValue, previous: LilaValue?) {
        switch targetValue {
        case .structInstance(let typeName, var fields):
            guard let structDef = lookupStruct(name: typeName) else {
                throw LilaRuntimeError.undefinedType(typeName)
            }
            guard let fieldDef = structDef.fieldsByName[member] else {
                throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
            }
            guard fieldDef.type.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
            }
            let previous = fields[member]
            fields[member] = value
            return (.structInstance(type: typeName, fields: fields), previous)

        case .objectInstance(let typeName, var fields):
            guard let objectDef = lookupObject(name: typeName) else {
                throw LilaRuntimeError.undefinedType(typeName)
            }
            guard let fieldDef = objectDef.fieldsByName[member] else {
                throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
            }
            guard fieldDef.visibility == .public || (fieldDef.visibility == .private && callerObjectType == typeName) else {
                throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
            }
            guard fieldDef.isMutable else {
                throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
            }
            guard fieldDef.type.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
            }
            let previous = fields[member]
            fields[member] = value
            return (.objectInstance(type: typeName, fields: fields), previous)

        default:
            throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: targetValue.typeName)
        }
    }

    /// Registers a function definition.
    public func defineFunction(_ fn: LilaFunction) {
        functions[fn.name] = fn
    }

    /// Looks up a function definition by name.
    public func lookupFunction(name: String) -> LilaFunction? {
        if let fn = functions[name] {
            return fn
        }
        return parent?.lookupFunction(name: name)
    }

    /// Registers a struct definition.
    public func defineStruct(_ def: LilaStructDef) {
        structs[def.name] = def
    }

    /// Looks up a struct definition by name.
    public func lookupStruct(name: String) -> LilaStructDef? {
        if let s = structs[name] {
            return s
        }
        return parent?.lookupStruct(name: name)
    }

    /// Registers a union definition.
    public func defineUnion(_ def: LilaUnionDef) {
        unions[def.name] = def
    }

    /// Looks up a union definition by name.
    public func lookupUnion(name: String) -> LilaUnionDef? {
        if let u = unions[name] {
            return u
        }
        return parent?.lookupUnion(name: name)
    }

    /// Registers an object definition.
    public func defineObject(_ def: LilaObjectDef) {
        objects[def.name] = def
    }

    /// Looks up an object definition by name.
    public func lookupObject(name: String) -> LilaObjectDef? {
        if let obj = objects[name] {
            return obj
        }
        return parent?.lookupObject(name: name)
    }

    /// Looks up the enclosing `self` context inside an object method or initializer.
    public func lookupSelfContext() -> LilaSelfContext? {
        selfContext ?? parent?.lookupSelfContext()
    }

    /// Looks up the object type whose `private` members are currently accessible (either via `selfContext`
    /// or because execution is inside an object callable's `where` module).
    public func lookupPrivateAccessType() -> String? {
        selfContext?.typeName ?? privateAccessType ?? parent?.lookupPrivateAccessType()
    }
}

private enum TryPropagateSignal: Error {
    case propagate(LilaValue)
}

// MARK: - Interpreter

public final class LilaInterpreter: Sendable {
    public typealias OutputHandler = @Sendable (String) -> Void
    public typealias WarningHandler = @Sendable (LilaCompileWarning) -> Void

    private let outputHandler: OutputHandler
    private let warningHandler: WarningHandler
    public let backend: LilaExecutionBackend
    public let strictness: LilaStrictnessLevel
    public let runtimeHost: LilaRuntimeHost

    public init(
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner,
        output: @escaping OutputHandler = { Swift.print($0, terminator: "") },
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.backend = backend
        self.strictness = strictness
        self.outputHandler = output
        self.warningHandler = warningHandler
        self.runtimeHost = LilaRuntimeHost(output: output)
    }

    public init(
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner,
        runtimeHost: LilaRuntimeHost,
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.backend = backend
        self.strictness = strictness
        self.runtimeHost = runtimeHost
        self.outputHandler = runtimeHost.output
        self.warningHandler = warningHandler
    }

    /// Evaluates an expression within a given environment.
    public func evaluate(expr: LilaExpr, in env: LilaEnvironment) async throws -> LilaValue {
        switch expr {
        case .intLiteral(let raw):
            guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaRuntimeError.integerOverflow
            }
            return .int64(v)

        case .floatLiteral(let raw):
            guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                throw LilaRuntimeError.typeMismatch(expected: "Float64", actual: raw)
            }
            return .float64(d)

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

        case .numericConvert(let target, let innerExpr):
            let val = try await evaluate(expr: innerExpr, in: env)
            return try convertNumeric(val, to: target)

        case .string(let s):
            return .string(s)

        case .boolean(let b):
            return .boolean(b)

        case .variable(let name):
            return try env.lookupValue(name: name)

        case .selfRef:
            if let selfCtx = env.lookupSelfContext() {
                return selfCtx.asValue
            }
            if let selfVal = env.lookup(name: "self")?.value {
                return selfVal
            }
            throw LilaRuntimeError.selfOutsideObject

        case .unary(let op, let operandExpr):
            let val = try await evaluate(expr: operandExpr, in: env)
            switch op {
            case .not:
                guard case .boolean(let b) = val else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: val.typeName)
                }
                return .boolean(!b)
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
                    throw LilaRuntimeError.typeMismatch(expected: "integer", actual: val.typeName)
                }
            case .negate:
                switch val {
                case .int8(let n):
                    let (res, overflow) = (0 as Int8).subtractingReportingOverflow(n)
                    guard !overflow else { throw LilaRuntimeError.integerOverflow }
                    return .int8(res)
                case .int16(let n):
                    let (res, overflow) = (0 as Int16).subtractingReportingOverflow(n)
                    guard !overflow else { throw LilaRuntimeError.integerOverflow }
                    return .int16(res)
                case .int32(let n):
                    let (res, overflow) = (0 as Int32).subtractingReportingOverflow(n)
                    guard !overflow else { throw LilaRuntimeError.integerOverflow }
                    return .int32(res)
                case .int64(let n):
                    let (res, overflow) = (0 as Int64).subtractingReportingOverflow(n)
                    guard !overflow else { throw LilaRuntimeError.integerOverflow }
                    return .int64(res)
                case .float32(let f):
                    return .float32(-f)
                case .float64(let d):
                    return .float64(-d)
                default:
                    throw LilaRuntimeError.typeMismatch(expected: "signed numeric type", actual: val.typeName)
                }
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            if op == .logicalAnd {
                let lhs = try await evaluate(expr: lhsExpr, in: env)
                guard case .boolean(let l) = lhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName)
                }
                if !l { return .boolean(false) }
                let rhs = try await evaluate(expr: rhsExpr, in: env)
                guard case .boolean(let r) = rhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: rhs.typeName)
                }
                return .boolean(r)
            }
            if op == .logicalOr {
                let lhs = try await evaluate(expr: lhsExpr, in: env)
                guard case .boolean(let l) = lhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName)
                }
                if l { return .boolean(true) }
                let rhs = try await evaluate(expr: rhsExpr, in: env)
                guard case .boolean(let r) = rhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: rhs.typeName)
                }
                return .boolean(r)
            }
            let lhs = try await evaluate(expr: lhsExpr, in: env)
            let rhs: LilaValue
            do {
                rhs = try await evaluate(expr: rhsExpr, in: env)
            } catch {
                if !Self.isAddressableExpr(lhsExpr) {
                    try? await cleanupBindingValue(lhs, in: env)
                }
                throw error
            }
            return try evaluateBinary(op: op, lhs: lhs, rhs: rhs)

        case .call(let name, let args):
            // 1. Resolve lexically shadowed struct, object, or user-defined function
            if let resolved = env.lookupCallable(name: name) {
                switch resolved {
                case .structDef(let def):
                    var fieldsDict: [String: LilaValue] = [:]
                    var unrecordedFieldVals: [LilaValue] = []
                    do {
                        let hasLabels = args.contains { $0.label != nil }
                        if hasLabels {
                            var seenLabels = Set<String>()
                            for arg in args {
                                guard let label = arg.label else {
                                    throw LilaRuntimeError.unknownStructField(structName: name, fieldName: "(positional)")
                                }
                                guard let fieldDef = def.fieldsByName[label] else {
                                    throw LilaRuntimeError.unknownStructField(structName: name, fieldName: label)
                                }
                                guard !seenLabels.contains(label) else {
                                    throw LilaRuntimeError.duplicateArgumentLabel(type: name, label: label)
                                }
                                seenLabels.insert(label)
                                let val = try await evaluate(expr: arg.expr, in: env)
                                if !Self.isAddressableExpr(arg.expr) {
                                    unrecordedFieldVals.append(val)
                                }
                                guard fieldDef.type.matches(value: val) else {
                                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                                }
                                fieldsDict[label] = val
                            }
                            for fieldDef in def.fields {
                                if fieldsDict[fieldDef.name] == nil {
                                    throw LilaRuntimeError.missingStructField(structName: name, fieldName: fieldDef.name)
                                }
                            }
                        } else {
                            guard args.count == def.fields.count else {
                                throw LilaRuntimeError.argumentCountMismatch(expected: def.fields.count, actual: args.count)
                            }
                            for (i, fieldDef) in def.fields.enumerated() {
                                let val = try await evaluate(expr: args[i].expr, in: env)
                                if !Self.isAddressableExpr(args[i].expr) {
                                    unrecordedFieldVals.append(val)
                                }
                                guard fieldDef.type.matches(value: val) else {
                                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                                }
                                fieldsDict[fieldDef.name] = val
                            }
                        }
                    } catch {
                        for val in unrecordedFieldVals.reversed() {
                            try? await cleanupBindingValue(val, in: env)
                        }
                        throw error
                    }
                    return .structInstance(type: name, fields: fieldsDict)

                case .objectDef(let objectDef):
                    return try await instantiateObject(objectDef, args: args, callerEnv: env)

                case .function(let fn):
                    return try await invokeFunction(fn, args: args, callerEnv: env)
                }
            }

            // 2. Built-in print/println
            if name == "print" || name == "println" {
                guard args.count == 1 else {
                    throw LilaRuntimeError.argumentCountMismatch(expected: 1, actual: args.count)
                }
                let val = try await evaluate(expr: args[0].expr, in: env)
                if name == "print" {
                    outputHandler(val.description)
                } else {
                    outputHandler(val.description + "\n")
                }
                return .void
            }

            throw LilaRuntimeError.undefinedFunction(name)

        case .genericCall(let name, _, _):
            throw LilaRuntimeError.undefinedFunction(name)

        case .functionRef(let name):
            guard let fn = env.lookupFunction(name: name) else {
                throw LilaRuntimeError.undefinedFunction(name)
            }
            return .function(fn)

        case .callValue(let calleeExpr, let args):
            let calleeVal = try await evaluate(expr: calleeExpr, in: env)
            if !Self.isAddressableExpr(calleeExpr) {
                if case .pointer(let k, _) = calleeVal, k.isSingle {
                    env.recordTemporary(calleeVal)
                } else if case .function(let fn) = calleeVal, !fn.ownedCaptures.isEmpty {
                    env.recordTemporary(calleeVal)
                }
            }
            let fnVal: LilaFunction
            if case .pointer(_, let box) = calleeVal, case .function(let fn) = box.value {
                fnVal = fn
            } else if case .function(let fn) = calleeVal {
                fnVal = fn
            } else {
                throw LilaRuntimeError.typeMismatch(expected: "function", actual: calleeVal.typeName)
            }
            return try await invokeFunction(fnVal, args: args, callerEnv: env)

        case .loweredClosure(let name, let annotations, let captures, let params, let ret, let body):
            var rootEnv = env
            while let parent = rootEnv.parent {
                rootEnv = parent
            }
            let captureEnv = LilaEnvironment(parent: rootEnv)
            var owned: [LilaValue] = []
            for cap in captures {
                let capVal = try await evaluate(expr: cap.initExpr, in: env)
                try captureEnv.define(name: cap.name, value: capVal, type: cap.type, isMutable: false)
                if cap.isOwnedMove {
                    owned.append(capVal)
                }
            }
            return .function(LilaFunction(
                name: name,
                params: params,
                returnType: ret,
                body: body,
                closureEnv: captureEnv,
                effects: annotations.effectiveEffects(default: .none),
                isPure: annotations.isPure,
                ownedCaptures: owned
            ))

        case .closureExpr:
            throw LilaRuntimeError.invalidControlFlow("unlowered closure expression cannot be evaluated at runtime")

        case .qualifiedVariant(let typeName, _, let variant, _):
            throw LilaRuntimeError.undefinedMember(type: typeName, member: variant)

        case .constructUnion(let typeName, let variantName, let args):
            guard let unionDef = env.lookupUnion(name: typeName) else {
                throw LilaRuntimeError.undefinedType(typeName)
            }
            guard let variantDef = unionDef.variantsByName[variantName] else {
                throw LilaRuntimeError.undefinedMember(type: typeName, member: variantName)
            }
            guard args.count == variantDef.fields.count else {
                throw LilaRuntimeError.argumentCountMismatch(expected: variantDef.fields.count, actual: args.count)
            }
            var fieldValues: [LilaValue] = []
            var unrecordedFieldVals: [LilaValue] = []
            do {
                for (i, fieldDef) in variantDef.fields.enumerated() {
                    let val = try await evaluate(expr: args[i].expr, in: env)
                    if !Self.isAddressableExpr(args[i].expr) {
                        unrecordedFieldVals.append(val)
                    }
                    guard fieldDef.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                    }
                    fieldValues.append(val)
                }
            } catch {
                for val in unrecordedFieldVals.reversed() {
                    try? await cleanupBindingValue(val, in: env)
                }
                throw error
            }
            return .unionInstance(
                type: typeName,
                variant: variantName,
                fieldNames: variantDef.fields.map(\.name),
                fieldValues: fieldValues
            )

        case .memberAccess(let targetExpr, let member):
            let rawTargetVal = try await evaluate(expr: targetExpr, in: env)
            if !Self.isAddressableExpr(targetExpr) {
                env.recordTemporary(rawTargetVal)
            }
            let targetVal: LilaValue
            if case .pointer(_, let box) = rawTargetVal {
                targetVal = box.value
            } else {
                targetVal = rawTargetVal
            }
            switch targetVal {
            case .structInstance(let typeName, let fields):
                guard let memberVal = fields[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                return memberVal
            case .objectInstance(let typeName, let fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .isolated {
                    guard case .selfRef = targetExpr, env.lookupSelfContext()?.typeName == typeName else {
                        throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                    }
                } else if fieldDef.visibility == .private && env.lookupPrivateAccessType() != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard let memberVal = fields[member] else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                return memberVal
            case .synchronizedObject(let typeName, let box):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .isolated {
                    guard case .selfRef = targetExpr, env.lookupSelfContext()?.typeName == typeName else {
                        throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                    }
                } else if fieldDef.visibility == .private && env.lookupPrivateAccessType() != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard let memberVal = box.getField(member) else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                return memberVal
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: targetVal.typeName)
            }

        case .methodCall(let targetExpr, let methodName, let args):
            let rawTargetVal = try await evaluate(expr: targetExpr, in: env)
            if !Self.isAddressableExpr(targetExpr) {
                env.recordTemporary(rawTargetVal)
            }
            let targetVal: LilaValue
            if case .pointer(_, let box) = rawTargetVal {
                targetVal = box.value
            } else {
                targetVal = rawTargetVal
            }
            switch targetVal {
            case .structInstance(let typeName, _):
                throw LilaRuntimeError.undefinedMember(type: typeName, member: methodName)
            case .objectInstance(let typeName, let fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let method = objectDef.methods[methodName] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: methodName)
                }
                if method.visibility == .private && env.lookupPrivateAccessType() != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: methodName)
                }
                var resolvedTarget: ResolvedMutableTarget? = nil
                if method.isMutating {
                    resolvedTarget = try await resolveMutableTarget(targetExpr, methodName: methodName, in: env)
                }
                let (evaluatedArgs, writeBacks) = try await evaluateCallArguments(args, params: method.params, callerEnv: env)
                var activeFields = fields
                if let resolvedTarget,
                   case .objectInstance(_, let freshFields) = try readResolvedTarget(resolvedTarget, in: env) {
                    activeFields = freshFields
                }
                let methodSelfCtx = LilaSelfContext(
                    objectDef: objectDef,
                    fields: activeFields,
                    mode: method.isMutating ? .mutating : .readOnly
                )
                let callEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: methodSelfCtx)
                for (i, param) in method.params.enumerated() {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    try callEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: !isLocal)
                }
                let returnVal = try await executeCallableBody(method.body, returnType: method.returnType, in: callEnv)
                for (wbTarget, wbBox) in writeBacks {
                    try writeResolvedTarget(wbTarget, newValue: wbBox.value, in: env)
                }
                if let resolvedTarget {
                    try writeResolvedTarget(resolvedTarget, newValue: methodSelfCtx.asValue, in: env)
                }
                return returnVal
            case .synchronizedObject(let typeName, let box):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let method = objectDef.methods[methodName] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: methodName)
                }
                if method.visibility == .private && env.lookupPrivateAccessType() != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: methodName)
                }
                let (evaluatedArgs, writeBacks) = try await evaluateCallArguments(args, params: method.params, callerEnv: env)
                let currentThread = LilaTaskContext.threadName
                await box.monitor.lock(for: currentThread)
                defer { box.monitor.unlock(for: currentThread) }
                let methodSelfCtx = LilaSelfContext(
                    objectDef: objectDef,
                    synchronizedBox: box,
                    mode: method.isMutating ? .mutating : .readOnly
                )
                let callEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: methodSelfCtx)
                for (i, param) in method.params.enumerated() {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    try callEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: !isLocal)
                }
                let returnVal = try await executeCallableBody(method.body, returnType: method.returnType, in: callEnv)
                for (wbTarget, wbBox) in writeBacks {
                    try writeResolvedTarget(wbTarget, newValue: wbBox.value, in: env)
                }
                return returnVal
            default:
                throw LilaRuntimeError.typeMismatch(expected: "object", actual: targetVal.typeName)
            }

        case .constructBuffer(let elemExprs, let capacity):
            var evaluated: [LilaValue?] = []
            evaluated.reserveCapacity(elemExprs.count)
            for elemExpr in elemExprs {
                evaluated.append(try await evaluate(expr: elemExpr, in: env))
            }
            let finalCap = max(capacity, evaluated.count)
            let padded = evaluated + Array(repeating: nil, count: finalCap - evaluated.count)
            return .buffer(elements: padded, capacity: finalCap)

        case .constructObjectDirect(let typeName, let fieldInits):
            var dict: [String: LilaValue] = [:]
            for f in fieldInits {
                dict[f.name] = try await evaluate(expr: f.expr, in: env)
            }
            return .objectInstance(type: typeName, fields: dict)

        case .intrinsicCall(let name, _, let args):
            return try await evaluateIntrinsic(name: name, args: args, in: env)

        case .takes(let inner):
            guard case .variable(let varName) = inner else {
                throw LilaRuntimeError.invalidControlFlow("'takes' requires a variable operand")
            }
            return try env.takeVariable(name: varName)

        case .allocPointer(let kind, let valueExpr):
            let innerVal = try await evaluate(expr: valueExpr, in: env)
            if !kind.isSingle, case .loweredClosure(_, _, let captures, _, _, _) = valueExpr,
               captures.contains(where: \.isOwnedMove) {
                env.recordTemporary(innerVal)
            }
            return .pointer(kind: kind, box: LilaHeapBox(innerVal))

        case .convertPointer(let targetKind, let innerExpr):
            let innerVal = try await evaluate(expr: innerExpr, in: env)
            guard case .pointer(_, let box) = innerVal else {
                throw LilaRuntimeError.typeMismatch(expected: "pointer", actual: innerVal.typeName)
            }
            return .pointer(kind: targetKind, box: box)

        case .createInvocation(let functionName, let argExprs, let movedVars):
            guard let fn = env.lookupFunction(name: functionName) else {
                throw LilaRuntimeError.undefinedFunction(functionName)
            }
            guard argExprs.count == fn.params.count else {
                throw LilaRuntimeError.argumentCountMismatch(expected: fn.params.count, actual: argExprs.count)
            }
            let movedIndices = Set(movedVars.map(\.index))
            var preparedArgs: [LilaValue] = []
            preparedArgs.reserveCapacity(argExprs.count)
            do {
                for (i, param) in fn.params.enumerated() {
                    let val = try await evaluate(expr: argExprs[i], in: env)
                    if case .pointer(let paramKind, let expectedPointee) = param.type {
                        if case .pointer(_, let existingBox) = val {
                            guard expectedPointee.matches(value: existingBox.value) else {
                                throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                            }
                            preparedArgs.append(.pointer(kind: paramKind, box: existingBox))
                        } else {
                            guard expectedPointee.matches(value: val) else {
                                throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                            }
                            preparedArgs.append(.pointer(kind: paramKind, box: LilaHeapBox(val)))
                        }
                    } else {
                        guard param.type.matches(value: val) else {
                            throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                        }
                        preparedArgs.append(val)
                    }
                }
            } catch {
                for idx in (0..<preparedArgs.count).reversed() where !movedIndices.contains(idx) {
                    try? await cleanupBindingValue(preparedArgs[idx], in: env)
                }
                throw error
            }
            for moved in movedVars {
                try env.markMoved(name: moved.varName)
            }
            let invBox = LilaInvocationBox(function: fn, args: preparedArgs)
            return .pointer(kind: .single(isMutable: false), box: LilaHeapBox(.invocation(invBox)))

        case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .comptimeExpr, .compileError, .reflectCall, .invocation, .variantCandidates:
            throw LilaRuntimeError.invalidControlFlow("unlowered expression cannot be evaluated at runtime")

        case .tryExpr(let inner, let targetResultType):
            let val = try await evaluate(expr: inner, in: env)
            guard case .unionInstance(let actualType, let variant, let fieldNames, let fieldValues) = val else {
                throw LilaRuntimeError.typeMismatch(expected: "Result", actual: val.typeName)
            }
            if variant == "Ok" {
                return fieldValues.first ?? .void
            }
            let propagated: LilaValue = .unionInstance(
                type: targetResultType ?? actualType,
                variant: "Err",
                fieldNames: fieldNames,
                fieldValues: fieldValues
            )
            throw TryPropagateSignal.propagate(propagated)
        }
    }

    private func evaluateIntrinsic(name: String, args: [LilaExpr], in env: LilaEnvironment) async throws -> LilaValue {
        switch name {
        case "__trap":
            let msgVal = try await evaluate(expr: args[0], in: env)
            guard case .string(let msg) = msgVal else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: msgVal.typeName)
            }
            throw LilaRuntimeError.trap(msg)

        case "__bufAlloc":
            let capVal = try await evaluate(expr: args[0], in: env)
            guard case .int64(let cap) = capVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: capVal.typeName)
            }
            guard cap >= 0 else {
                throw LilaRuntimeError.trap("negative buffer capacity \(cap)")
            }
            return .buffer(elements: Array(repeating: nil, count: Int(cap)), capacity: Int(cap))

        case "__bufGet":
            let bufVal = try await evaluate(expr: args[0], in: env)
            let idxVal = try await evaluate(expr: args[1], in: env)
            guard case .buffer(let elems, _) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer", actual: bufVal.typeName)
            }
            guard case .int64(let idx) = idxVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaRuntimeError.trap("buffer index \(idx) out of bounds")
            }
            guard let val = elems[Int(idx)] else {
                throw LilaRuntimeError.trap("read of uninitialized buffer element at index \(idx)")
            }
            return val

        case "__bufSet":
            let bufVal = try await evaluate(expr: args[0], in: env)
            let idxVal = try await evaluate(expr: args[1], in: env)
            let newVal = try await evaluate(expr: args[2], in: env)
            guard case .buffer(var elems, let cap) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer", actual: bufVal.typeName)
            }
            guard case .int64(let idx) = idxVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaRuntimeError.trap("buffer index \(idx) out of bounds")
            }
            elems[Int(idx)] = newVal
            return .buffer(elements: elems, capacity: cap)

        case "__bufClear":
            let bufVal = try await evaluate(expr: args[0], in: env)
            let idxVal = try await evaluate(expr: args[1], in: env)
            guard case .buffer(var elems, let cap) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer", actual: bufVal.typeName)
            }
            guard case .int64(let idx) = idxVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaRuntimeError.trap("buffer index \(idx) out of bounds")
            }
            elems[Int(idx)] = nil
            return .buffer(elements: elems, capacity: cap)

        case "__bufLen":
            let bufVal = try await evaluate(expr: args[0], in: env)
            guard case .buffer(_, let cap) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer", actual: bufVal.typeName)
            }
            return .int64(Int64(cap))

        case "__formatValue":
            let val = try await evaluate(expr: args[0], in: env)
            return .string(val.description)

        case "__builtinCompare":
            func unwrap(_ v: LilaValue) -> LilaValue {
                if case .pointer(_, let box) = v { return box.value }
                return v
            }
            let lhs = unwrap(try await evaluate(expr: args[0], in: env))
            let rhs = unwrap(try await evaluate(expr: args[1], in: env))
            guard let result = LilaValue.builtInCompare(lhs, rhs) else {
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
            return .int64(result)

        case "__builtinHash":
            let rawVal = try await evaluate(expr: args[0], in: env)
            let val: LilaValue
            if case .pointer(_, let box) = rawVal { val = box.value } else { val = rawVal }
            guard let hash = LilaValue.builtInHash(val) else {
                throw LilaRuntimeError.typeMismatch(expected: "Hashable built-in value", actual: val.typeName)
            }
            return .uint64(hash)

        case "__executeInvocation":
            let rawInv = try await evaluate(expr: args[0], in: env)
            guard case .pointer(_, let ptrBox) = rawInv,
                  case .invocation(let invBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr Invocation", actual: rawInv.typeName)
            }
            ptrBox.isCleanedUp = true
            guard let (fn, invArgs) = invBox.consume() else {
                throw LilaRuntimeError.invalidControlFlow("invocation has already been consumed")
            }
            let callEnv = LilaEnvironment(
                parent: fn.closureEnv,
                privateAccessType: Self.enclosingObjectTypeForWhereFunction(fn.name, in: fn.closureEnv)
            )
            for (i, param) in fn.params.enumerated() {
                let isLocal = param.type.pointerKind?.isLocal ?? false
                try callEnv.define(name: param.name, value: invArgs[i], type: param.type, isMutable: !isLocal)
            }
            return try await executeCallableBody(fn.body, returnType: fn.returnType, in: callEnv)

        case "__spawnUnchecked":
            let rawInv = try await evaluate(expr: args[0], in: env)
            guard case .pointer(_, let ptrBox) = rawInv,
                  case .invocation(let invBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr Invocation", actual: rawInv.typeName)
            }
            ptrBox.isCleanedUp = true
            guard let (fn, invArgs) = invBox.consume() else {
                throw LilaRuntimeError.invalidControlFlow("invocation has already been consumed")
            }
            let coordinator = LilaTaskContext.coordinator ?? LilaThreadCoordinator()
            let (threadId, threadName) = coordinator.allocateThread()
            let handleBox = LilaThreadHandleBox(returnType: fn.returnType, threadName: threadName)
            let interpreter = self
            let task = Task.detached(priority: nil) { () async throws -> LilaValue in
                return try await LilaTaskContext.$coordinator.withValue(coordinator) {
                    try await LilaTaskContext.$threadName.withValue(threadName) {
                        try await LilaTaskContext.$tempFrames.withValue(LilaTempFrameStack()) {
                            defer { coordinator.unregisterTask(id: threadId) }
                            let callEnv = LilaEnvironment(
                parent: fn.closureEnv,
                privateAccessType: Self.enclosingObjectTypeForWhereFunction(fn.name, in: fn.closureEnv)
            )
                            do {
                                for (i, param) in fn.params.enumerated() {
                                    let isLocal = param.type.pointerKind?.isLocal ?? false
                                    try callEnv.define(name: param.name, value: invArgs[i], type: param.type, isMutable: !isLocal)
                                }
                                let result = try await interpreter.executeCallableBody(fn.body, returnType: fn.returnType, in: callEnv)
                                if handleBox.finish(with: result) {
                                    try? await interpreter.cleanupBindingValue(result, in: fn.closureEnv)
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
            }
            handleBox.attachTask(task)
            coordinator.registerTask(id: threadId, task: task)
            return .pointer(kind: .single(isMutable: false), box: LilaHeapBox(.threadHandle(handleBox)))

        case "__joinThread":
            let rawHandle = try await evaluate(expr: args[0], in: env)
            guard case .pointer(_, let ptrBox) = rawHandle,
                  case .threadHandle(let handleBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr LiThreadHandle", actual: rawHandle.typeName)
            }
            ptrBox.isCleanedUp = true
            switch try handleBox.beginJoin() {
            case .immediate(let val):
                return val
            case .awaitTask(let task):
                defer { handleBox.endJoin() }
                do {
                    return try await task.value
                } catch {
                    try LilaTaskContext.coordinator?.checkFatalError()
                    throw error
                }
            }

        default:
            var scalarArgs: [LilaStdlibIntrinsics.ScalarValue] = []
            scalarArgs.reserveCapacity(args.count)
            for argExpr in args {
                let evaluated = try await evaluate(expr: argExpr, in: env)
                switch evaluated {
                case .void: scalarArgs.append(.void)
                case .boolean(let b): scalarArgs.append(.bool(b))
                case .int64(let n): scalarArgs.append(.int64(n))
                case .uint64(let u): scalarArgs.append(.uint64(u))
                case .float64(let d): scalarArgs.append(.float64(d))
                case .string(let s): scalarArgs.append(.string(s))
                default: scalarArgs.append(.void)
                }
            }
            let result: LilaStdlibIntrinsics.ScalarValue
            do {
                if let pureRes = try LilaStdlibIntrinsics.executePureScalarIntrinsic(name: name, args: scalarArgs) {
                    result = pureRes
                } else if let effRes = try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(
                    name: name,
                    args: scalarArgs,
                    host: runtimeHost
                ) {
                    result = effRes
                } else {
                    throw LilaRuntimeError.undefinedFunction(name)
                }
            } catch let trap as LilaIntrinsicTrap {
                switch trap {
                case .trapped(let msg):
                    throw LilaRuntimeError.trap(msg)
                }
            }
            switch result {
            case .void: return .void
            case .bool(let b): return .boolean(b)
            case .int64(let n): return .int64(n)
            case .uint64(let u): return .uint64(u)
            case .float64(let d): return .float64(d)
            case .string(let s): return .string(s)
            case .stringBuffer(let items):
                return .buffer(elements: items.map { LilaValue.string($0) }, capacity: items.count)
            }
        }
    }

    private static func isAddressableExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .variable, .selfRef:
            return true
        case .memberAccess(let inner, _):
            return isAddressableExpr(inner)
        default:
            return false
        }
    }

    private static func enclosingObjectTypeForWhereFunction(_ fnName: String, in env: LilaEnvironment) -> String? {
        var searchEnd = fnName.endIndex
        while let whereRange = fnName.range(of: ".where.", options: .backwards, range: fnName.startIndex..<searchEnd) {
            let prefix = fnName[..<whereRange.lowerBound]
            if let lastDot = prefix.lastIndex(of: ".") {
                let candidate = String(prefix[..<lastDot])
                if env.lookupObject(name: candidate) != nil {
                    return candidate
                }
            }
            searchEnd = whereRange.lowerBound
        }
        return nil
    }

    private func invokeFunction(_ fn: LilaFunction, args: [LilaCallArg], callerEnv env: LilaEnvironment) async throws -> LilaValue {
        let (evaluatedArgs, writeBacks) = try await evaluateCallArguments(args, params: fn.params, callerEnv: env)
        let callEnv = LilaEnvironment(
            parent: fn.closureEnv,
            privateAccessType: Self.enclosingObjectTypeForWhereFunction(fn.name, in: fn.closureEnv)
        )
        for (i, param) in fn.params.enumerated() {
            let isLocal = param.type.pointerKind?.isLocal ?? false
            try callEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: !isLocal)
        }
        let result = try await executeCallableBody(fn.body, returnType: fn.returnType, in: callEnv)
        for (wbTarget, wbBox) in writeBacks {
            try writeResolvedTarget(wbTarget, newValue: wbBox.value, in: env)
        }
        return result
    }

    private func evaluateCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        callerEnv: LilaEnvironment
    ) async throws -> (values: [LilaValue], writeBacks: [(target: ResolvedMutableTarget, box: LilaHeapBox)]) {
        guard args.count == params.count else {
            throw LilaRuntimeError.argumentCountMismatch(expected: params.count, actual: args.count)
        }
        var evaluatedArgs: [LilaValue] = []
        var writeBacks: [(target: ResolvedMutableTarget, box: LilaHeapBox)] = []
        var unrecordedCleanupValues: [LilaValue] = []
        do {
            for (i, param) in params.enumerated() {
                let arg = args[i]
                if let label = arg.label, label != param.name {
                    throw LilaRuntimeError.typeMismatch(expected: param.name, actual: label)
                }
                let val = try await evaluate(expr: arg.expr, in: callerEnv)
                if case .pointer(let paramKind, let expectedPointee) = param.type {
                    if case .pointer(_, let existingBox) = val {
                        guard expectedPointee.matches(value: existingBox.value) else {
                            throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                        }
                        if paramKind.isLocal && !Self.isAddressableExpr(arg.expr) {
                            callerEnv.recordTemporary(val)
                        } else if !Self.isAddressableExpr(arg.expr) {
                            unrecordedCleanupValues.append(val)
                        }
                        evaluatedArgs.append(.pointer(kind: paramKind, box: existingBox))
                    } else {
                        guard expectedPointee.matches(value: val) else {
                            throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                        }
                        let box = LilaHeapBox(val)
                        if arg.marker == .mut {
                            let resolved = try await resolveMutableTarget(arg.expr, methodName: param.name, in: callerEnv)
                            writeBacks.append((target: resolved, box: box))
                        } else if !Self.isAddressableExpr(arg.expr) {
                            callerEnv.recordTemporary(val)
                        }
                        evaluatedArgs.append(.pointer(kind: paramKind, box: box))
                    }
                } else {
                    if !Self.isAddressableExpr(arg.expr) {
                        unrecordedCleanupValues.append(val)
                    }
                    guard param.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
                    }
                    evaluatedArgs.append(val)
                }
            }
        } catch {
            for val in unrecordedCleanupValues.reversed() {
                try? await cleanupBindingValue(val, in: callerEnv)
            }
            throw error
        }
        return (evaluatedArgs, writeBacks)
    }

    private func executeCallableBody(_ body: [LilaStmt], returnType: LilaType, in callEnv: LilaEnvironment) async throws -> LilaValue {
        let outcome = try await executeStatements(body, in: callEnv)
        try await cleanupScope(callEnv)
        switch outcome {
        case .next:
            if returnType != .void {
                throw LilaRuntimeError.typeMismatch(expected: returnType.descriptionName, actual: "Void")
            }
            return .void
        case .returnValue(let returnVal):
            guard returnType.matches(value: returnVal) else {
                throw LilaRuntimeError.typeMismatch(expected: returnType.descriptionName, actual: returnVal.typeName)
            }
            return returnVal
        case .breakLoop:
            throw LilaRuntimeError.invalidControlFlow("break outside of loop")
        case .continueLoop:
            throw LilaRuntimeError.invalidControlFlow("continue outside of loop")
        }
    }

    private func instantiateObject(
        _ objectDef: LilaObjectDef,
        args: [LilaCallArg],
        callerEnv: LilaEnvironment
    ) async throws -> LilaValue {
        let name = objectDef.name
        var initialFields: [String: LilaValue] = [:]
        for field in objectDef.fields {
            if let defaultExpr = field.defaultValue {
                let val = try await evaluate(expr: defaultExpr, in: objectDef.closureEnv)
                guard field.type.matches(value: val) else {
                    throw LilaRuntimeError.typeMismatch(expected: field.type.descriptionName, actual: val.typeName)
                }
                initialFields[field.name] = val
            }
        }

        if let initDef = objectDef.initializer {
            if initDef.visibility == .private && callerEnv.lookupPrivateAccessType() != name {
                throw LilaRuntimeError.inaccessibleMember(type: name, member: "init")
            }
            let (evaluatedArgs, writeBacks) = try await evaluateCallArguments(args, params: initDef.params, callerEnv: callerEnv)
            if objectDef.isSynchronized {
                let syncBox = LilaSynchronizedBox(fields: initialFields)
                let currentThread = LilaTaskContext.threadName
                await syncBox.monitor.lock(for: currentThread)
                defer { syncBox.monitor.unlock(for: currentThread) }
                let initSelfCtx = LilaSelfContext(objectDef: objectDef, synchronizedBox: syncBox, mode: .initializing)
                let initEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: initSelfCtx)
                for (i, param) in initDef.params.enumerated() {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    try initEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: !isLocal)
                }
                _ = try await executeCallableBody(initDef.body, returnType: .void, in: initEnv)
                for (wbTarget, wbBox) in writeBacks {
                    try writeResolvedTarget(wbTarget, newValue: wbBox.value, in: callerEnv)
                }
                for field in objectDef.fields {
                    if syncBox.getField(field.name) == nil {
                        throw LilaRuntimeError.uninitializedField(type: name, field: field.name)
                    }
                }
                return .synchronizedObject(type: name, box: syncBox)
            }
            let initSelfCtx = LilaSelfContext(objectDef: objectDef, fields: initialFields, mode: .initializing)
            let initEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: initSelfCtx)
            for (i, param) in initDef.params.enumerated() {
                let isLocal = param.type.pointerKind?.isLocal ?? false
                try initEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: !isLocal)
            }
            _ = try await executeCallableBody(initDef.body, returnType: .void, in: initEnv)
            for (wbTarget, wbBox) in writeBacks {
                try writeResolvedTarget(wbTarget, newValue: wbBox.value, in: callerEnv)
            }
            for field in objectDef.fields {
                if initSelfCtx.fields[field.name] == nil {
                    throw LilaRuntimeError.uninitializedField(type: name, field: field.name)
                }
            }
            return initSelfCtx.asValue
        } else {
            var fieldsDict = initialFields
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                var seenLabels = Set<String>()
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaRuntimeError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objectDef.fieldsByName[label] else {
                        throw LilaRuntimeError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    guard !seenLabels.contains(label) else {
                        throw LilaRuntimeError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenLabels.insert(label)
                    let val = try await evaluate(expr: arg.expr, in: callerEnv)
                    guard fieldDef.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                    }
                    fieldsDict[label] = val
                }
            } else {
                guard args.count <= objectDef.fields.count else {
                    throw LilaRuntimeError.argumentCountMismatch(expected: objectDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objectDef.fields[i]
                    let val = try await evaluate(expr: arg.expr, in: callerEnv)
                    guard fieldDef.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                    }
                    fieldsDict[fieldDef.name] = val
                }
            }
            for fieldDef in objectDef.fields {
                if fieldsDict[fieldDef.name] == nil {
                    throw LilaRuntimeError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            if objectDef.isSynchronized {
                return .synchronizedObject(type: name, box: LilaSynchronizedBox(fields: fieldsDict))
            }
            return .objectInstance(type: name, fields: fieldsDict)
        }
    }

    private enum MutableTargetRoot {
        case selfRef(LilaSelfContext)
        case variable(env: LilaEnvironment, name: String)
        case pointerBox(LilaHeapBox)
    }

    private struct ResolvedMutableTarget {
        let root: MutableTargetRoot
        let memberPath: [String]
    }

    private func resolveMutableTarget(
        _ target: LilaExpr,
        methodName: String,
        in env: LilaEnvironment
    ) async throws -> ResolvedMutableTarget {
        let callerObjectType = env.lookupSelfContext()?.typeName
        let callerPrivateType = env.lookupPrivateAccessType()
        func build(_ expr: LilaExpr) async throws -> (MutableTargetRoot, [String], LilaValue) {
            switch expr {
            case .selfRef:
                guard let selfCtx = env.lookupSelfContext() else {
                    throw LilaRuntimeError.selfOutsideObject
                }
                guard selfCtx.mode != .readOnly else {
                    throw LilaRuntimeError.mutatingInNonMutatingMethod(member: methodName)
                }
                return (.selfRef(selfCtx), [], selfCtx.asValue)

            case .variable(let name):
                guard let varEnv = env.resolveVariableScope(name: name),
                      let binding = varEnv.lookup(name: name) else {
                    throw LilaRuntimeError.undefinedVariable(name)
                }
                if case .pointer(let kind, let box) = binding.value {
                    guard kind.isMutable else {
                        throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
                    }
                    return (.pointerBox(box), [], box.value)
                }
                guard binding.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
                }
                return (.variable(env: varEnv, name: name), [], binding.value)

            case .memberAccess(let innerTarget, let member):
                let root: MutableTargetRoot
                let path: [String]
                let parentVal: LilaValue
                do {
                    (root, path, parentVal) = try await build(innerTarget)
                } catch let outerErr {
                    // Shallow mutability: a mutable pointer field inside a read-only container/pointer
                    // can still be mutated through that pointer field.
                    let rawParent = try await evaluate(expr: innerTarget, in: env)
                    let roParent: LilaValue
                    if case .pointer(_, let pBox) = rawParent {
                        roParent = pBox.value
                    } else {
                        roParent = rawParent
                    }
                    switch roParent {
                    case .structInstance(let typeName, let fields):
                        if let val = fields[member], case .pointer(let ptrKind, let box) = val {
                            guard ptrKind.isMutable else {
                                throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                            }
                            return (.pointerBox(box), [], box.value)
                        }
                    case .objectInstance(let typeName, let fields):
                        if let objectDef = env.lookupObject(name: typeName),
                           let fieldDef = objectDef.fieldsByName[member] {
                            if fieldDef.visibility == .isolated {
                                guard case .selfRef = innerTarget, callerObjectType == typeName else {
                                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                                }
                            } else if fieldDef.visibility == .private && callerPrivateType != typeName {
                                throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                            }
                            if let val = fields[member], case .pointer(let ptrKind, let box) = val {
                                guard ptrKind.isMutable else {
                                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                                }
                                return (.pointerBox(box), [], box.value)
                            }
                        }
                    default:
                        break
                    }
                    throw outerErr
                }
                let memberVal: LilaValue
                switch parentVal {
                case .structInstance(let typeName, let fields):
                    guard let val = fields[member] else {
                        throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                    }
                    memberVal = val
                case .objectInstance(let typeName, let fields):
                    guard let objectDef = env.lookupObject(name: typeName) else {
                        throw LilaRuntimeError.undefinedType(typeName)
                    }
                    guard let fieldDef = objectDef.fieldsByName[member] else {
                        throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                    }
                    if fieldDef.visibility == .isolated {
                        guard case .selfRef = innerTarget, callerObjectType == typeName else {
                            throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                        }
                    } else if fieldDef.visibility == .private && callerPrivateType != typeName {
                        throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                    }
                    guard let val = fields[member] else {
                        throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                    }
                    if case .pointer(let ptrKind, let box) = val {
                        guard ptrKind.isMutable else {
                            throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                        }
                        return (.pointerBox(box), [], box.value)
                    }
                    guard fieldDef.isMutable else {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                    }
                    memberVal = val
                case .synchronizedObject(let typeName, let box):
                    guard let objectDef = env.lookupObject(name: typeName) else {
                        throw LilaRuntimeError.undefinedType(typeName)
                    }
                    guard let fieldDef = objectDef.fieldsByName[member] else {
                        throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                    }
                    if fieldDef.visibility == .isolated {
                        guard case .selfRef = innerTarget, callerObjectType == typeName else {
                            throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                        }
                    } else if fieldDef.visibility == .private && callerPrivateType != typeName {
                        throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                    }
                    guard let val = box.getField(member) else {
                        throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                    }
                    if case .pointer(let ptrKind, let ptrBox) = val {
                        guard ptrKind.isMutable else {
                            throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                        }
                        return (.pointerBox(ptrBox), [], ptrBox.value)
                    }
                    guard fieldDef.isMutable else {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                    }
                    memberVal = val
                default:
                    throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: parentVal.typeName)
                }
                if case .pointer(let ptrKind, let box) = memberVal {
                    guard ptrKind.isMutable else {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: parentVal.typeName, field: member)
                    }
                    return (.pointerBox(box), [], box.value)
                }
                return (root, path + [member], memberVal)

            default:
                throw LilaRuntimeError.cannotMutateTemporary(method: methodName)
            }
        }
        let (root, path, _) = try await build(target)
        return ResolvedMutableTarget(root: root, memberPath: path)
    }

    private func readResolvedTarget(_ resolved: ResolvedMutableTarget, in env: LilaEnvironment) throws -> LilaValue {
        var current: LilaValue
        switch resolved.root {
        case .selfRef(let selfCtx):
            current = selfCtx.asValue
        case .variable(let varEnv, let name):
            current = try varEnv.lookupValue(name: name)
        case .pointerBox(let box):
            current = box.value
        }
        for member in resolved.memberPath {
            switch current {
            case .structInstance(let typeName, let fields):
                guard let v = fields[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                current = v
            case .objectInstance(let typeName, let fields):
                guard let v = fields[member] else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                current = v
            case .synchronizedObject(let typeName, let box):
                guard let v = box.getField(member) else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                current = v
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: current.typeName)
            }
        }
        return current
    }

    private func writeResolvedTarget(
        _ resolved: ResolvedMutableTarget,
        newValue: LilaValue,
        in env: LilaEnvironment
    ) throws {
        func updatingMemberPath(in value: LilaValue, path: ArraySlice<String>) throws -> LilaValue {
            guard let member = path.first else {
                return newValue
            }
            let tail = path.dropFirst()
            switch value {
            case .structInstance(let typeName, var fields):
                guard let existing = fields[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                fields[member] = try updatingMemberPath(in: existing, path: tail)
                return .structInstance(type: typeName, fields: fields)
            case .objectInstance(let typeName, var fields):
                guard let existing = fields[member] else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                fields[member] = try updatingMemberPath(in: existing, path: tail)
                return .objectInstance(type: typeName, fields: fields)
            case .synchronizedObject(let typeName, let box):
                guard let existing = box.getField(member) else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                let updatedField = try updatingMemberPath(in: existing, path: tail)
                box.setField(member, value: updatedField)
                return .synchronizedObject(type: typeName, box: box)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: value.typeName)
            }
        }

        if resolved.memberPath.isEmpty {
            switch resolved.root {
            case .selfRef(let callerSelfCtx):
                switch newValue {
                case .objectInstance(_, let updatedFields), .structInstance(_, let updatedFields):
                    callerSelfCtx.fields = updatedFields
                case .synchronizedObject:
                    break
                default:
                    throw LilaRuntimeError.typeMismatch(expected: callerSelfCtx.typeName, actual: newValue.typeName)
                }
            case .variable(let varEnv, let name):
                try varEnv.assign(name: name, value: newValue)
            case .pointerBox(let box):
                box.value = newValue
            }
            return
        }

        switch resolved.root {
        case .selfRef(let callerSelfCtx):
            let updatedRoot = try updatingMemberPath(in: callerSelfCtx.asValue, path: resolved.memberPath[...])
            switch updatedRoot {
            case .objectInstance(_, let updatedFields), .structInstance(_, let updatedFields):
                callerSelfCtx.fields = updatedFields
            case .synchronizedObject:
                break
            default:
                throw LilaRuntimeError.typeMismatch(expected: callerSelfCtx.typeName, actual: updatedRoot.typeName)
            }
        case .variable(let varEnv, let name):
            try varEnv.updateLocalBinding(name: name) { binding in
                let updatedRoot = try updatingMemberPath(in: binding.value, path: resolved.memberPath[...])
                guard binding.type.matches(value: updatedRoot) else {
                    throw LilaRuntimeError.typeMismatch(expected: binding.type.descriptionName, actual: updatedRoot.typeName)
                }
                binding = LilaBinding(value: updatedRoot, type: binding.type, isMutable: binding.isMutable, isMoved: binding.isMoved)
            }
        case .pointerBox(let box):
            box.value = try updatingMemberPath(in: box.value, path: resolved.memberPath[...])
        }
    }

    /// Executes a single top-level or standalone statement within a given environment.
    public func execute(statement: LilaStmt, in env: LilaEnvironment) async throws {
        switch try await executeStatement(statement, in: env) {
        case .next:
            break
        case .breakLoop:
            throw LilaRuntimeError.invalidControlFlow("break outside of loop")
        case .continueLoop:
            throw LilaRuntimeError.invalidControlFlow("continue outside of loop")
        case .returnValue:
            throw LilaRuntimeError.returnOutsideFunction
        }
    }

    private func executeStatements(_ statements: [LilaStmt], in env: LilaEnvironment) async throws -> StmtOutcome {
        for stmt in statements {
            try LilaTaskContext.coordinator?.checkFatalError()
            if Task.isCancelled {
                throw CancellationError()
            }
            if LilaTaskContext.tempFrames?.shouldYield() == true {
                await Task.yield()
            }
            let outcome = try await executeStatement(stmt, in: env)
            if case .next = outcome {
                continue
            }
            return outcome
        }
        return .next
    }

    // MARK: - Deterministic Cleanup

    private func cleanupScope(_ scopeEnv: LilaEnvironment) async throws {
        for (_, binding) in scopeEnv.orderedBindingsForCleanup() {
            if binding.isMoved { continue }
            try await cleanupBindingValue(binding.value, in: scopeEnv)
        }
    }

    private func cleanupBindingValue(_ value: LilaValue, in env: LilaEnvironment) async throws {
        switch value {
        case .pointer(let kind, let box):
            guard case .single = kind, !box.isCleanedUp else { return }
            box.isCleanedUp = true
            try await cleanupBindingValue(box.value, in: env)
        case .structInstance, .objectInstance, .unionInstance, .buffer, .invocation, .threadHandle:
            try await cleanupValue(value, in: env)
        default:
            break
        }
    }

    private func cleanupValue(_ value: LilaValue, in env: LilaEnvironment) async throws {
        switch value {
        case .pointer(let kind, let box):
            guard case .single = kind, !box.isCleanedUp else { return }
            box.isCleanedUp = true
            try await cleanupValue(box.value, in: env)

        case .structInstance(let typeName, let fields):
            guard let structDef = env.lookupStruct(name: typeName) else { return }
            var finalFields = fields
            if let deinitBody = structDef.deinitBody {
                let deinitSelfCtx = LilaSelfContext(structDef: structDef, fields: fields, mode: .deinitializing)
                let deinitEnv = LilaEnvironment(parent: env, selfContext: deinitSelfCtx)
                _ = try await executeStatements(deinitBody, in: deinitEnv)
                try await cleanupScope(deinitEnv)
                finalFields = deinitSelfCtx.fields
            }
            for field in structDef.fields.reversed() {
                if let fVal = finalFields[field.name] {
                    try await cleanupValue(fVal, in: env)
                }
            }

        case .objectInstance(let typeName, let fields):
            guard let objDef = env.lookupObject(name: typeName) else { return }
            var finalFields = fields
            if let deinitBody = objDef.deinitBody {
                let deinitSelfCtx = LilaSelfContext(objectDef: objDef, fields: fields, mode: .deinitializing)
                let deinitEnv = LilaEnvironment(parent: objDef.closureEnv, selfContext: deinitSelfCtx)
                _ = try await executeStatements(deinitBody, in: deinitEnv)
                try await cleanupScope(deinitEnv)
                finalFields = deinitSelfCtx.fields
            }
            for field in objDef.fields.reversed() {
                if let fVal = finalFields[field.name] {
                    try await cleanupValue(fVal, in: env)
                }
            }

        case .unionInstance(_, _, _, let fieldValues):
            for fVal in fieldValues.reversed() {
                try await cleanupValue(fVal, in: env)
            }

        case .buffer(let elements, _):
            for elem in elements.reversed() {
                if let val = elem {
                    try await cleanupValue(val, in: env)
                }
            }

        case .invocation(let invBox):
            if let unconsumedArgs = invBox.takeUnconsumedArgsForCleanup() {
                for arg in unconsumedArgs.reversed() {
                    try await cleanupBindingValue(arg, in: env)
                }
            }

        case .function(let fn):
            if !fn.ownedCaptures.isEmpty {
                let caps = fn.ownedCaptures
                fn.ownedCaptures = []
                for cap in caps.reversed() {
                    try await cleanupValue(cap, in: env)
                }
            }

        case .threadHandle(let handleBox):
            if let orphanedValue = handleBox.detach() {
                try await cleanupBindingValue(orphanedValue, in: env)
            }

        default:
            break
        }
    }

    private func flushTempFrame(_ temps: [LilaValue], in env: LilaEnvironment) async throws {
        for val in temps.reversed() {
            try await cleanupBindingValue(val, in: env)
        }
    }

    private func executeStatement(_ statement: LilaStmt, in env: LilaEnvironment) async throws -> StmtOutcome {
        let savedDepth = env.tempFrameDepth
        do {
            return try await executeStatementInner(statement, in: env)
        } catch TryPropagateSignal.propagate(let errVal) {
            while env.tempFrameDepth > savedDepth {
                let temps = env.popTempFrame()
                try await flushTempFrame(temps, in: env)
            }
            return .returnValue(errVal)
        }
    }

    private func executeStatementInner(_ statement: LilaStmt, in env: LilaEnvironment) async throws -> StmtOutcome {
        switch statement {
        case .letDecl(_, let name, let type, let valueExpr):
            env.pushTempFrame()
            let value = try await evaluate(expr: valueExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            try env.define(name: name, value: value, type: type ?? value.lilaType, isMutable: false)
            return .next

        case .varDecl(let name, let type, let valueExpr):
            env.pushTempFrame()
            let value = try await evaluate(expr: valueExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            try env.define(name: name, value: value, type: type ?? value.lilaType, isMutable: true)
            return .next

        case .assignment(let name, let valueExpr):
            env.pushTempFrame()
            let value = try await evaluate(expr: valueExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            let (targetScope, targetType, previous) = try env.prepareAssignment(name: name, value: value)
            if let previous {
                try await cleanupBindingValue(previous, in: env)
            }
            targetScope.commitAssignment(name: name, value: value, type: targetType)
            return .next

        case .memberAssignment(let target, let member, let valueExpr):
            env.pushTempFrame()
            let value = try await evaluate(expr: valueExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            try await assignMemberTarget(target: target, member: member, value: value, in: env)
            return .next

        case .builtInCall(let name, let argExpr):
            env.pushTempFrame()
            let value = try await evaluate(expr: argExpr, in: env)
            let temps = env.popTempFrame()
            switch name {
            case "print":
                outputHandler(value.description)
            case "println":
                outputHandler(value.description + "\n")
            default:
                throw LilaRuntimeError.undefinedFunction(name)
            }
            try await flushTempFrame(temps, in: env)
            return .next

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            env.pushTempFrame()
            let condValue = try await evaluate(expr: condExpr, in: env)
            let condTemps = env.popTempFrame()
            try await flushTempFrame(condTemps, in: env)
            guard case .boolean(let conditionMet) = condValue else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: condValue.typeName)
            }
            if conditionMet {
                let childEnv = LilaEnvironment(parent: env)
                let outcome = try await executeStatements(thenBranch, in: childEnv)
                try await cleanupScope(childEnv)
                return outcome
            } else if let elseBranch = elseBranch {
                let childEnv = LilaEnvironment(parent: env)
                let outcome = try await executeStatements(elseBranch, in: childEnv)
                try await cleanupScope(childEnv)
                return outcome
            }
            return .next

        case .whileLoop(let condExpr, let body):
            var loopEnv = LilaEnvironment(parent: env)
            while true {
                env.pushTempFrame()
                let condVal = try await evaluate(expr: condExpr, in: env)
                let condTemps = env.popTempFrame()
                try await flushTempFrame(condTemps, in: env)
                guard case .boolean(let conditionMet) = condVal else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: condVal.typeName)
                }
                if !conditionMet { break }
                if loopEnv.hasLocalDeclarations {
                    loopEnv = LilaEnvironment(parent: env)
                } else {
                    loopEnv.resetLocalScope()
                }
                let outcome = try await executeStatements(body, in: loopEnv)
                try await cleanupScope(loopEnv)
                switch outcome {
                case .next, .continueLoop:
                    continue
                case .breakLoop:
                    return .next
                case .returnValue(let val):
                    return .returnValue(val)
                }
            }
            return .next

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            env.pushTempFrame()
            let startVal = try await evaluate(expr: startExpr, in: env)
            let endVal = try await evaluate(expr: endExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            switch (startVal, endVal) {
            case (.int8(let s), .int8(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .int8, wrap: { .int8($0) }, body: body, in: env)
            case (.int16(let s), .int16(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .int16, wrap: { .int16($0) }, body: body, in: env)
            case (.int32(let s), .int32(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .int32, wrap: { .int32($0) }, body: body, in: env)
            case (.int64(let s), .int64(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .int64, wrap: { .int64($0) }, body: body, in: env)
            case (.uint8(let s), .uint8(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .uint8, wrap: { .uint8($0) }, body: body, in: env)
            case (.uint16(let s), .uint16(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .uint16, wrap: { .uint16($0) }, body: body, in: env)
            case (.uint32(let s), .uint32(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .uint32, wrap: { .uint32($0) }, body: body, in: env)
            case (.uint64(let s), .uint64(let e)):
                return try await executeForLoop(varName: varName, start: s, end: e, type: .uint64, wrap: { .uint64($0) }, body: body, in: env)
            default:
                throw LilaRuntimeError.typeMismatch(expected: startVal.typeName, actual: endVal.typeName)
            }

        case .breakStmt:
            return .breakLoop

        case .continueStmt:
            return .continueLoop

        case .funcDecl(_, let annotations, _, let name, _, let params, let returnType, let body, _):
            let defaultEffects: LilaEffectSet = (name == "main") ? .all : .none
            let fn = LilaFunction(
                name: name,
                params: params,
                returnType: returnType,
                body: body,
                closureEnv: env,
                effects: annotations.effectiveEffects(default: defaultEffects),
                isPure: annotations.isPure
            )
            env.defineFunction(fn)
            return .next

        case .returnStmt(let expr):
            let val: LilaValue
            if let expr = expr {
                env.pushTempFrame()
                val = try await evaluate(expr: expr, in: env)
                let temps = env.popTempFrame()
                try await flushTempFrame(temps, in: env)
            } else {
                val = .void
            }
            return .returnValue(val)

        case .structDecl(_, let name, _, _, let fields, let deinitBody):
            let def = LilaStructDef(name: name, fields: fields, deinitBody: deinitBody)
            env.defineStruct(def)
            return .next

        case .unionDecl(_, let name, _, _, let variants):
            let def = LilaUnionDef(name: name, variants: variants)
            env.defineUnion(def)
            return .next

        case .matchStmt(let subjectExpr, let arms):
            env.pushTempFrame()
            let subjectVal = try await evaluate(expr: subjectExpr, in: env)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            for arm in arms {
                if let bindings = matchPattern(arm.pattern, value: subjectVal) {
                    let armEnv = LilaEnvironment(parent: env)
                    for (bName, bVal) in bindings {
                        try armEnv.define(name: bName, value: bVal, type: bVal.lilaType, isMutable: false)
                    }
                    let outcome = try await executeStatements(arm.body, in: armEnv)
                    try await cleanupScope(armEnv)
                    return outcome
                }
            }
            throw LilaRuntimeError.invalidControlFlow("non-exhaustive match at runtime")

        case .objectDecl(_, _, let isSync, let name, _, _, _, let fields, let initializer, let deinitDecl, let methods, _):
            let def = LilaObjectDef(
                name: name,
                isSynchronized: isSync,
                fields: fields,
                initializer: initializer,
                deinitBody: deinitDecl?.body,
                methods: methods,
                closureEnv: env
            )
            env.defineObject(def)
            return .next

        case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            return .next

        case .comptimeBlock:
            throw LilaRuntimeError.invalidTopLevelStatement("comptime")

        case .moduleHeader, .moduleDecl, .openDecl, .subscriptAssignment, .forEachLoop,
             .strictnessDirective, .documented, .closureDecl, .stmtWithWhere:
            throw LilaRuntimeError.invalidControlFlow("unlowered statement cannot be evaluated at runtime")

        case .expr(let expr):
            env.pushTempFrame()
            let val = try await evaluate(expr: expr, in: env)
            env.recordTemporary(val)
            let temps = env.popTempFrame()
            try await flushTempFrame(temps, in: env)
            return .next
        }
    }

    private func matchPattern(_ pattern: LilaPattern, value: LilaValue) -> [(String, LilaValue)]? {
        switch pattern {
        case .wildcard:
            return []
        case .binding(let name), .identifier(let name):
            return [(name, value)]
        case .variant(let expectedType, let expectedVariant, let subpatterns):
            guard case .unionInstance(let actualType, let actualVariant, _, let fieldValues) = value else {
                return nil
            }
            if let expectedType = expectedType, expectedType != actualType {
                return nil
            }
            guard actualVariant == expectedVariant, fieldValues.count == subpatterns.count else {
                return nil
            }
            var bindings: [(String, LilaValue)] = []
            for (subpat, fieldVal) in zip(subpatterns, fieldValues) {
                guard let subBindings = matchPattern(subpat, value: fieldVal) else {
                    return nil
                }
                bindings.append(contentsOf: subBindings)
            }
            return bindings
        }
    }

    private func executeForLoop<T: FixedWidthInteger>(
        varName: String,
        start: T,
        end: T,
        type: LilaType,
        wrap: (T) -> LilaValue,
        body: [LilaStmt],
        in env: LilaEnvironment
    ) async throws -> StmtOutcome {
        if start <= end {
            var current = start
            var loopEnv = LilaEnvironment(parent: env)
            while true {
                if loopEnv.hasLocalDeclarations {
                    loopEnv = LilaEnvironment(parent: env)
                } else {
                    loopEnv.resetLocalScope()
                }
                try loopEnv.define(name: varName, value: wrap(current), type: type, isMutable: false)
                let outcome = try await executeStatements(body, in: loopEnv)
                try await cleanupScope(loopEnv)
                switch outcome {
                case .next, .continueLoop:
                    break
                case .breakLoop:
                    return .next
                case .returnValue(let val):
                    return .returnValue(val)
                }
                if current == end { break }
                current += 1
            }
        }
        return .next
    }

    private func assignMemberTarget(
        target: LilaExpr,
        member: String,
        value: LilaValue,
        in env: LilaEnvironment,
        cleanupPrevious: Bool = true
    ) async throws {
        let callerPrivateType = env.lookupPrivateAccessType()
        switch target {
        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaRuntimeError.selfOutsideObject
            }
            let typeName = selfCtx.typeName
            let isFieldMutable: Bool
            let fieldType: LilaType
            if let objDef = selfCtx.objectDef {
                guard let fieldDef = objDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                isFieldMutable = fieldDef.isMutable
                fieldType = fieldDef.type
            } else if let structDef = selfCtx.structDef {
                guard let fieldDef = structDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                isFieldMutable = true
                fieldType = fieldDef.type
            } else {
                throw LilaRuntimeError.selfOutsideObject
            }
            guard fieldType.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: fieldType.descriptionName, actual: value.typeName)
            }
            let previous = selfCtx.getField(member)
            switch selfCtx.mode {
            case .readOnly:
                throw LilaRuntimeError.mutatingInNonMutatingMethod(member: member)
            case .mutating, .deinitializing:
                guard isFieldMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                selfCtx.setField(member, value: value)
            case .initializing:
                if !isFieldMutable {
                    if selfCtx.assignedLetFields.contains(member) {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                    }
                    selfCtx.assignedLetFields.insert(member)
                }
                selfCtx.setField(member, value: value)
            }
            if cleanupPrevious, let prev = previous {
                try await cleanupBindingValue(prev, in: env)
            }

        case .variable(let name):
            let previous = try env.assignMemberCheckingPrevious(variable: name, member: member, value: value, callerObjectType: callerPrivateType)
            if cleanupPrevious, let prev = previous {
                try await cleanupBindingValue(prev, in: env)
            }

        case .memberAccess(let innerTarget, let innerMember):
            let rawCurrentVal = try await evaluate(expr: target, in: env)
            if case .pointer(let kind, let box) = rawCurrentVal {
                guard kind.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: rawCurrentVal.typeName, field: member)
                }
                let previous: LilaValue?
                switch box.value {
                case .structInstance(let typeName, var fields):
                    guard let structDef = env.lookupStruct(name: typeName) else {
                        throw LilaRuntimeError.undefinedType(typeName)
                    }
                    guard let fieldDef = structDef.fieldsByName[member] else {
                        throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                    }
                    guard fieldDef.type.matches(value: value) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                    }
                    previous = fields[member]
                    fields[member] = value
                    box.value = .structInstance(type: typeName, fields: fields)
                case .objectInstance(let typeName, var fields):
                    guard let objectDef = env.lookupObject(name: typeName) else {
                        throw LilaRuntimeError.undefinedType(typeName)
                    }
                    guard let fieldDef = objectDef.fieldsByName[member] else {
                        throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                    }
                    guard fieldDef.visibility == .public || (fieldDef.visibility == .private && callerPrivateType == typeName) else {
                        throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                    }
                    guard fieldDef.isMutable else {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                    }
                    guard fieldDef.type.matches(value: value) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                    }
                    previous = fields[member]
                    fields[member] = value
                    box.value = .objectInstance(type: typeName, fields: fields)
                default:
                    throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: box.value.typeName)
                }
                if cleanupPrevious, let prev = previous {
                    try await cleanupBindingValue(prev, in: env)
                }
                return
            }
            let currentVal = rawCurrentVal
            let updatedVal: LilaValue
            let previous: LilaValue?
            switch currentVal {
            case .structInstance(let typeName, var fields):
                guard let structDef = env.lookupStruct(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = structDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                previous = fields[member]
                fields[member] = value
                updatedVal = .structInstance(type: typeName, fields: fields)

            case .objectInstance(let typeName, var fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fieldsByName[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                guard fieldDef.visibility == .public || (fieldDef.visibility == .private && callerPrivateType == typeName) else {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard fieldDef.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                previous = fields[member]
                fields[member] = value
                updatedVal = .objectInstance(type: typeName, fields: fields)

            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: currentVal.typeName)
            }
            try await assignMemberTarget(target: innerTarget, member: innerMember, value: updatedVal, in: env, cleanupPrevious: false)
            if cleanupPrevious, let prev = previous {
                try await cleanupBindingValue(prev, in: env)
            }

        default:
            throw LilaRuntimeError.undefinedVariable("invalid assignment target")
        }
    }

    /// Type-checks, lowers, and executes a program starting from global declarations, then invokes `main()`.
    /// - Returns: The integer exit code returned by `main()` (or 0 if `main()` returns `Void`).
    @discardableResult
    public func run(statements: [LilaStmt], environment: LilaEnvironment = LilaEnvironment()) async throws -> Int32 {
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            statements,
            comptimeBackend: backend,
            defaultStrictness: strictness
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
        return try await executeCheckedProgram(statements: checked.statements, mainName: checked.mainName, in: environment)
    }

    /// Parses, type-checks, lowers, and executes a multi-file LILA program.
    @discardableResult
    public func run(
        files: [LilaSourceFile],
        environment: LilaEnvironment = LilaEnvironment(),
        stdlibPath: String? = nil,
        sourceRoot: String? = nil
    ) async throws -> Int32 {
        let parsedFiles = try files.map {
            LilaParsedFile(name: $0.name, statements: try parseLila(source: $0.source), filePath: $0.filePath)
        }
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: parsedFiles,
            requireEntryFile: true,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            comptimeBackend: backend,
            defaultStrictness: strictness
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
        guard let mainName = checked.mainName else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return try await executeCheckedProgram(statements: checked.statements, mainName: mainName, in: environment)
    }

    /// Parses and type-checks a set of LILA files without executing `main()` (entry file optional for library checks).
    public static func checkOnly(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) throws {
        _ = try checkOnlyWithWarnings(files: files, stdlibPath: stdlibPath, sourceRoot: sourceRoot, backend: backend, strictness: strictness)
    }

    /// Parses and type-checks a set of LILA files without executing `main()`, returning compile warnings.
    public static func checkOnlyWithWarnings(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) throws -> [LilaCompileWarning] {
        let parsedFiles = try files.map {
            LilaParsedFile(name: $0.name, statements: try parseLila(source: $0.source), filePath: $0.filePath)
        }
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            comptimeBackend: backend,
            defaultStrictness: strictness
        )
        return checked.warnings
    }

    /// Compiles files to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        files: [LilaSourceFile],
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .beginner
    ) throws -> String {
        let parsedFiles = try files.map {
            LilaParsedFile(name: $0.name, statements: try parseLila(source: $0.source), filePath: $0.filePath)
        }
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            comptimeBackend: .vm,
            defaultStrictness: strictness
        )
        let irModule = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)
        if includeBytecode {
            let bc = LilaBytecodeCompiler.compile(irModule)
            return irModule.dump() + "\n\n" + bc.disassemble()
        }
        return irModule.dump()
    }

    /// Compiles a single source string to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        source: String,
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .beginner
    ) throws -> String {
        try dumpIR(files: [LilaSourceFile(name: "main.lila", source: source)], includeBytecode: includeBytecode, stdlibPath: stdlibPath, strictness: strictness)
    }

    private func executeCheckedProgram(
        statements: [LilaStmt],
        mainName: String,
        in environment: LilaEnvironment
    ) async throws -> Int32 {
        let coordinator = LilaThreadCoordinator()
        return try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                try await LilaTaskContext.$tempFrames.withValue(LilaTempFrameStack()) {
                    defer { coordinator.cancelAllRemaining() }

                    if backend == .vm {
                        let irModule = try LilaIRLowerer.lowerProgram(statements: statements, mainName: mainName)
                        let bcModule = LilaBytecodeCompiler.compile(irModule)
                        let vm = LilaVM(module: bcModule, mode: .runtime(output: outputHandler), runtimeHost: runtimeHost)
                        return try await vm.runProgram()
                    }

                    // Legacy tree-walk execution path
                    for stmt in statements {
                        switch stmt {
                        case .structDecl, .unionDecl, .objectDecl, .funcDecl:
                            try await execute(statement: stmt, in: environment)
                        default:
                            break
                        }
                    }
                    for stmt in statements {
                        switch stmt {
                        case .structDecl, .unionDecl, .objectDecl, .funcDecl:
                            break
                        default:
                            try await execute(statement: stmt, in: environment)
                        }
                    }

                    let mainCallResult = try await evaluate(expr: .call(name: mainName, args: []), in: environment)
                    try coordinator.checkFatalError()

                    switch mainCallResult {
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
            }
        }
    }

    /// Parses and executes a LILA program.
    @discardableResult
    public func run(source: String, environment: LilaEnvironment = LilaEnvironment()) async throws -> Int32 {
        let statements = try parseLila(source: source)
        return try await run(statements: statements, environment: environment)
    }

    /// Convenience utility to run a multi-file program and capture its output as a string.
    public static func runAndCaptureOutput(
        files: [LilaSourceFile],
        environment: LilaEnvironment = LilaEnvironment(),
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(
            files: files,
            environment: environment,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            backend: backend,
            strictness: strictness
        ).output
    }

    /// Convenience utility to run a multi-file program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        files: [LilaSourceFile],
        environment: LilaEnvironment = LilaEnvironment(),
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        let collector = OutputCollector()
        let warningCollector = WarningCollector()
        let interpreter = LilaInterpreter(
            backend: backend,
            strictness: strictness,
            output: { text in
                collector.append(text)
            },
            warningHandler: { warning in
                warningCollector.append(warning)
            }
        )
        _ = try await interpreter.run(
            files: files,
            environment: environment,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot
        )
        return (collector.buffer, warningCollector.warnings)
    }

    /// Interactive REPL execution: executes statements and expressions directly without requiring `fn main()`.
    @discardableResult
    public func runInteractive(
        source: String,
        environment: LilaEnvironment,
        strictness: LilaStrictnessLevel? = nil
    ) async throws -> LilaValue? {
        let statements = try parseLila(source: source)
        let (checkedStmts, nextTypeEnv, warnings) = try LilaTypeChecker.checkInteractiveWithWarnings(
            statements,
            in: environment.typeEnv,
            comptimeBackend: backend,
            defaultStrictness: strictness ?? self.strictness
        )
        for warning in warnings {
            warningHandler(warning)
        }
        let coordinator = LilaThreadCoordinator()
        return try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                try await LilaTaskContext.$tempFrames.withValue(LilaTempFrameStack()) {
                    defer { coordinator.cancelAllRemaining() }

                    if backend == .vm {
                        let state = environment.vmState ?? {
                            let s = LilaVMReplState()
                            environment.vmState = s
                            return s
                        }()
                        let snap = state.snapshot()
                        var lastValue: LilaValue? = nil
                        do {
                            let turn = try state.lowerer.lowerInteractiveTurn(statements: checkedStmts)
                            LilaBytecodeCompiler.sync(from: turn.module, into: &state.bytecode)
                            state.globals.ensureCapacity(state.bytecode.globals.count)
                            if let entryID = turn.entryFuncID {
                                let vm = LilaVM(
                                    module: state.bytecode,
                                    mode: .runtime(output: outputHandler),
                                    globals: state.globals,
                                    runtimeHost: runtimeHost
                                )
                                let val = try await vm.runAsync(funcID: entryID)
                                if turn.printsLastExpr {
                                    let lilaVal = val.toLilaValue(in: state.bytecode, fallbackEnv: environment)
                                    lastValue = lilaVal
                                    if val != .void {
                                        let str = val.format(in: state.bytecode) { ref in
                                            (try? LilaVM.readRefStatic(ref)) ?? .void
                                        }
                                        outputHandler(str + "\n")
                                    }
                                }
                            }
                            try coordinator.checkFatalError()
                        } catch {
                            state.restore(snap)
                            throw error
                        }
                        environment.typeEnv = nextTypeEnv
                        return lastValue
                    }

                    let snap = environment.snapshot()
                    var lastValue: LilaValue? = nil
                    do {
                        for stmt in checkedStmts {
                            switch stmt {
                            case .structDecl, .unionDecl, .objectDecl, .funcDecl:
                                try await execute(statement: stmt, in: environment)
                            default:
                                break
                            }
                        }
                        for stmt in checkedStmts {
                            switch stmt {
                            case .structDecl, .unionDecl, .objectDecl, .funcDecl:
                                break
                            case .expr(let expr):
                                let val = try await evaluate(expr: expr, in: environment)
                                lastValue = val
                                if val != .void {
                                    outputHandler(val.description + "\n")
                                }
                            default:
                                try await execute(statement: stmt, in: environment)
                            }
                        }
                        try coordinator.checkFatalError()
                    } catch {
                        environment.restore(snap)
                        throw error
                    }
                    environment.typeEnv = nextTypeEnv
                    return lastValue
                }
            }
        }
    }

    private final class OutputCollector: @unchecked Sendable {
        var buffer = ""
        let lock = NSLock()

        func append(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            buffer.append(text)
        }
    }

    private final class WarningCollector: @unchecked Sendable {
        var warnings: [LilaCompileWarning] = []
        let lock = NSLock()

        func append(_ warning: LilaCompileWarning) {
            lock.lock()
            defer { lock.unlock() }
            warnings.append(warning)
        }
    }

    /// Convenience utility to run a program and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        source: String,
        stdinLines: [String] = [],
        programArgs: [String] = [],
        environment: LilaEnvironment = LilaEnvironment(),
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (stdout: String, stderr: String) {
        try await runAndCaptureIO(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdinLines: stdinLines,
            programArgs: programArgs,
            environment: environment,
            backend: backend,
            strictness: strictness
        )
    }

    /// Convenience utility to run multi-file programs and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        files: [LilaSourceFile],
        stdinLines: [String] = [],
        programArgs: [String] = [],
        environment: LilaEnvironment = LilaEnvironment(),
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (stdout: String, stderr: String) {
        let outCollector = OutputCollector()
        let errCollector = OutputCollector()
        let stdinBox = StdinLineFeed(lines: stdinLines)
        let host = LilaRuntimeHost(
            output: { outCollector.append($0) },
            errorOutput: { errCollector.append($0) },
            readLineHandler: { stdinBox.nextLine() },
            flushHandler: {},
            programArgs: programArgs
        )
        let interpreter = LilaInterpreter(backend: backend, strictness: strictness, runtimeHost: host)
        _ = try await interpreter.run(
            files: files,
            environment: environment,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot
        )
        return (outCollector.buffer, errCollector.buffer)
    }

    private final class StdinLineFeed: @unchecked Sendable {
        private var lines: [String]
        private var index: Int = 0
        private let lock = NSLock()

        init(lines: [String]) {
            self.lines = lines
        }

        func nextLine() -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard index < lines.count else { return nil }
            let line = lines[index]
            index += 1
            return line
        }
    }

    /// Convenience utility to run a program and capture its output as a string.
    public static func runAndCaptureOutput(
        source: String,
        environment: LilaEnvironment = LilaEnvironment(),
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(source: source, environment: environment, backend: backend, strictness: strictness).output
    }

    /// Convenience utility to run a program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        source: String,
        environment: LilaEnvironment = LilaEnvironment(),
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        let collector = OutputCollector()
        let warningCollector = WarningCollector()
        let interpreter = LilaInterpreter(
            backend: backend,
            strictness: strictness,
            output: { text in
                collector.append(text)
            },
            warningHandler: { warning in
                warningCollector.append(warning)
            }
        )
        _ = try await interpreter.run(source: source, environment: environment)
        return (collector.buffer, warningCollector.warnings)
    }

    /// Convenience utility to run code in interactive mode and capture output and result.
    public static func runInteractiveAndCaptureOutput(
        source: String,
        environment: LilaEnvironment = LilaEnvironment(),
        backend: LilaExecutionBackend = .vm,
        strictness: LilaStrictnessLevel = .beginner
    ) async throws -> (output: String, value: LilaValue?) {
        let collector = OutputCollector()
        let interpreter = LilaInterpreter(backend: backend, strictness: strictness) { text in
            collector.append(text)
        }
        let val = try await interpreter.runInteractive(source: source, environment: environment, strictness: strictness)
        return (collector.buffer, val)
    }

    // MARK: - Numeric Conversions & Binary Operations Helpers

    private func convertInt<S: BinaryInteger, T: FixedWidthInteger>(
        _ src: S,
        from: String,
        to: T.Type,
        toName: String
    ) throws -> T {
        guard let converted = T(exactly: src) else {
            throw LilaRuntimeError.conversionOverflow(from: from, to: toName)
        }
        return converted
    }

    private func convertFloatToInt(
        _ d: Double,
        from: String,
        to target: LilaType
    ) throws -> LilaValue {
        guard d.isFinite else {
            throw LilaRuntimeError.conversionOverflow(from: from, to: target.descriptionName)
        }
        let truncated = d.rounded(.towardZero)
        switch target {
        case .int8:
            guard truncated >= -128.0 && truncated <= 127.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "Int8")
            }
            return .int8(Int8(truncated))
        case .int16:
            guard truncated >= -32768.0 && truncated <= 32767.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "Int16")
            }
            return .int16(Int16(truncated))
        case .int32:
            guard truncated >= -2147483648.0 && truncated <= 2147483647.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "Int32")
            }
            return .int32(Int32(truncated))
        case .int64:
            guard truncated >= -9223372036854775808.0 && truncated < 9223372036854775808.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "Int64")
            }
            return .int64(Int64(truncated))
        case .uint8:
            guard d >= 0.0 && truncated <= 255.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "UInt8")
            }
            return .uint8(UInt8(truncated))
        case .uint16:
            guard d >= 0.0 && truncated <= 65535.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "UInt16")
            }
            return .uint16(UInt16(truncated))
        case .uint32:
            guard d >= 0.0 && truncated <= 4294967295.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "UInt32")
            }
            return .uint32(UInt32(truncated))
        case .uint64:
            guard d >= 0.0 && truncated < 18446744073709551616.0 else {
                throw LilaRuntimeError.conversionOverflow(from: from, to: "UInt64")
            }
            return .uint64(UInt64(truncated))
        default:
            throw LilaRuntimeError.typeMismatch(expected: target.descriptionName, actual: from)
        }
    }

    private func convertFromInteger<S: BinaryInteger>(_ src: S, fromName: String, to target: LilaType) throws -> LilaValue {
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

    private func convertNumeric(_ value: LilaValue, to target: LilaType) throws -> LilaValue {
        if value.lilaType == target {
            return value
        }
        switch value {
        case .int8(let v): return try convertFromInteger(v, fromName: "Int8", to: target)
        case .int16(let v): return try convertFromInteger(v, fromName: "Int16", to: target)
        case .int32(let v): return try convertFromInteger(v, fromName: "Int32", to: target)
        case .int64(let v): return try convertFromInteger(v, fromName: "Int64", to: target)
        case .uint8(let v): return try convertFromInteger(v, fromName: "UInt8", to: target)
        case .uint16(let v): return try convertFromInteger(v, fromName: "UInt16", to: target)
        case .uint32(let v): return try convertFromInteger(v, fromName: "UInt32", to: target)
        case .uint64(let v): return try convertFromInteger(v, fromName: "UInt64", to: target)
        case .float32(let f):
            if target == .float64 {
                return .float64(Double(f))
            }
            return try convertFloatToInt(Double(f), from: "Float32", to: target)
        case .float64(let d):
            if target == .float32 {
                let f = Float(d)
                if d.isFinite && !f.isFinite {
                    throw LilaRuntimeError.conversionOverflow(from: "Float64", to: "Float32")
                }
                return .float32(f)
            }
            return try convertFloatToInt(d, from: "Float64", to: target)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "numeric", actual: value.typeName)
        }
    }

    private func checkedIntBinary<T: FixedWidthInteger>(_ op: LilaBinaryOp, _ l: T, _ r: T, typeName: String) throws -> T {
        switch op {
        case .add:
            let (res, overflow) = l.addingReportingOverflow(r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return res
        case .subtract:
            let (res, overflow) = l.subtractingReportingOverflow(r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return res
        case .multiply:
            let (res, overflow) = l.multipliedReportingOverflow(by: r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return res
        case .intDivide:
            guard r != 0 else { throw LilaRuntimeError.divisionByZero }
            let (res, overflow) = l.dividedReportingOverflow(by: r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return res
        case .intModulo:
            guard r != 0 else { throw LilaRuntimeError.divisionByZero }
            let (res, overflow) = l.remainderReportingOverflow(dividingBy: r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return res
        case .bitAnd:
            return l & r
        case .bitOr:
            return l | r
        case .bitXor:
            return l ^ r
        case .shl:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else {
                throw LilaRuntimeError.invalidShiftAmount(amount: String(r), type: typeName, bitWidth: T.bitWidth)
            }
            return LilaIntegerOps.logicalLeftShift(l, by: shift)
        case .shr:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else {
                throw LilaRuntimeError.invalidShiftAmount(amount: String(r), type: typeName, bitWidth: T.bitWidth)
            }
            return LilaIntegerOps.logicalRightShift(l, by: shift)
        default:
            fatalError("unexpected arithmetic op \(op)")
        }
    }

    private func floatBinary<T: FloatingPoint>(_ op: LilaBinaryOp, _ l: T, _ r: T) throws -> T {
        switch op {
        case .add: return l + r
        case .subtract: return l - r
        case .multiply: return l * r
        case .divide:
            guard r != 0 else { throw LilaRuntimeError.divisionByZero }
            return l / r
        default:
            fatalError("unexpected arithmetic op \(op)")
        }
    }

    private func compareNumericValues<T: Comparable>(_ op: LilaBinaryOp, _ l: T, _ r: T) -> Bool {
        switch op {
        case .lessThan: return l < r
        case .lessThanOrEqual: return l <= r
        case .greaterThan: return l > r
        case .greaterThanOrEqual: return l >= r
        default: fatalError("unexpected comparison op \(op)")
        }
    }

    private func evaluateBinary(op: LilaBinaryOp, lhs: LilaValue, rhs: LilaValue) throws -> LilaValue {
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
                throw LilaRuntimeError.typeMismatch(
                    expected: lhs.lilaType.isNumeric ? lhs.typeName : "numeric",
                    actual: lhs.lilaType.isNumeric ? rhs.typeName : lhs.typeName
                )
            }

        case .divide:
            switch (lhs, rhs) {
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(
                    expected: lhs.lilaType.isFloat ? lhs.typeName : "FloatingPoint",
                    actual: lhs.lilaType.isFloat ? rhs.typeName : lhs.typeName
                )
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
                throw LilaRuntimeError.typeMismatch(
                    expected: lhs.lilaType.isInteger ? lhs.typeName : "integer",
                    actual: lhs.lilaType.isInteger ? rhs.typeName : lhs.typeName
                )
            }

        case .logicalXor:
            guard case .boolean(let l) = lhs, case .boolean(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName)
            }
            return .boolean(l != r)

        case .concat:
            guard case .string(let l) = lhs, case .string(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: lhs.isString ? rhs.typeName : lhs.typeName)
            }
            return .string(l + r)

        case .equal:
            guard lhs.lilaType == rhs.lilaType else {
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
            return .boolean(lhs == rhs)

        case .notEqual:
            guard lhs.lilaType == rhs.lilaType else {
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
            return .boolean(lhs != rhs)

        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.int16(let l), .int16(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.int32(let l), .int32(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.int64(let l), .int64(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.uint8(let l), .uint8(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.uint16(let l), .uint16(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.uint32(let l), .uint32(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.uint64(let l), .uint64(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.float32(let l), .float32(let r)): return .boolean(compareNumericValues(op, l, r))
            case (.float64(let l), .float64(let r)): return .boolean(compareNumericValues(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(
                    expected: lhs.lilaType.isNumeric ? lhs.typeName : "numeric",
                    actual: lhs.lilaType.isNumeric ? rhs.typeName : lhs.typeName
                )
            }

        case .logicalAnd, .logicalOr:
            fatalError("logical operators are evaluated with short-circuiting")
        }
    }
}

private extension LilaValue {
    var isString: Bool {
        if case .string = self { return true }
        return false
    }
}
