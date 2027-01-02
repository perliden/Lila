// LilaIR.swift
//
// Typed Control-Flow Graph (CFG) Intermediate Representation for LILA.
// Serves as the single lowered target for both compile-time (`comptime`)
// and runtime execution via LilaBytecode + LilaVM, as well as future C and LLVM backends.
//
// All metadata stored in IR objects is IR-owned value data (see IRValueTypes.swift);
// AST/checker value types are only accepted by lowering/bridge helper methods.

import Foundation

// MARK: - Identifiers

public typealias IRReg = Int
public typealias IRBlockID = Int
public typealias IRFuncID = Int
public typealias IRGlobalID = Int
public typealias IRTypeID = Int
public typealias IRMethodID = Int

// MARK: - Type lowering error

public enum IRTypeLoweringError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownNominalType(String)
    case unsupportedType(String)

    public var description: String {
        switch self {
        case .unknownNominalType(let name):
            return "IR type lowering error: unknown nominal type '\(name)' (no registered layout)"
        case .unsupportedType(let name):
            return "IR type lowering error: unsupported runtime type '\(name)'"
        }
    }
}

// MARK: - Lowered IR Types

public indirect enum IRType: Equatable, Hashable, Sendable {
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
    case structType(IRTypeID)
    case objectType(IRTypeID)
    case syncObjectType(IRTypeID)
    case unionType(IRTypeID)
    case buffer(IRType)
    case moveRoot(IRType)
    case channelHandle(IRType)
    case pipeControlHandle
    case pendingHandle
    case pointer(IRPointerKind, IRType)
    case function(IRFunctionSignature)
    case erasedClosure(IRFunctionSignature)
    case invocation(IRFunctionSignature)
    case threadHandle(IRFunctionSignature)
    case reflectDescriptor(IRReflectType)
    case invocationInfo
    case ref(IRType)
    case captureCell(IRType)

    public var descriptionName: String { displayName }

    public var displayName: String {
        switch self {
        case .int8: return "i8"
        case .int16: return "i16"
        case .int32: return "i32"
        case .int64: return "i64"
        case .uint8: return "u8"
        case .uint16: return "u16"
        case .uint32: return "u32"
        case .uint64: return "u64"
        case .float32: return "f32"
        case .float64: return "f64"
        case .string: return "str"
        case .bool: return "bool"
        case .void: return "void"
        case .structType(let id): return "struct#\(id)"
        case .objectType(let id): return "obj#\(id)"
        case .syncObjectType(let id): return "sync#\(id)"
        case .unionType(let id): return "union#\(id)"
        case .buffer(let elem): return "buf<\(elem.displayName)>"
        case .moveRoot(let elem): return "move_root<\(elem.displayName)>"
        case .channelHandle(let elem): return "chan_handle<\(elem.displayName)>"
        case .pipeControlHandle: return "pipe_ctrl"
        case .pendingHandle: return "pending_handle"
        case .pointer(let kind, let pointee): return "ptr(\(kind.modifierDescription))<\(pointee.displayName)>"
        case .function(let sig): return "fn(\(sig.params.map(\.displayName).joined(separator: ",")))->\(sig.returnType.displayName)"
        case .erasedClosure(let sig): return "closure(\(sig.params.map(\.displayName).joined(separator: ",")))->\(sig.returnType.displayName)"
        case .invocation(let sig): return "invocation->\(sig.returnType.displayName)"
        case .threadHandle(let sig): return "thread_handle->\(sig.returnType.displayName)"
        case .reflectDescriptor(let r): return r.descriptionName
        case .invocationInfo: return "InvocationInfo"
        case .ref(let inner): return "ref<\(inner.displayName)>"
        case .captureCell(let inner): return "cell<\(inner.displayName)>"
        }
    }

    /// Human-readable name resolved against module layouts when available.
    public func displayName(in module: IRModule) -> String {
        displayName(in: module.layouts)
    }

    public func displayName(in layouts: IRLayoutTable) -> String {
        switch self {
        case .structType(let id):
            return layouts.structs.indices.contains(id) ? layouts.structs[id].name : "struct#\(id)"
        case .objectType(let id), .syncObjectType(let id):
            return layouts.objects.indices.contains(id) ? layouts.objects[id].name : "obj#\(id)"
        case .unionType(let id):
            return layouts.unions.indices.contains(id) ? layouts.unions[id].name : "union#\(id)"
        case .buffer(let elem): return "__Buffer<\(elem.displayName(in: layouts))>"
        case .moveRoot(let elem): return "__MoveRoot<\(elem.displayName(in: layouts))>"
        case .channelHandle(let elem): return "__ChannelHandle<\(elem.displayName(in: layouts))>"
        case .pipeControlHandle: return "__PipeControlHandle"
        case .pendingHandle: return "__PendingHandle"
        case .pointer(let kind, let pointee):
            return "\(kind.modifierDescription) \(pointee.displayName(in: layouts))"
        case .function(let sig):
            let params = sig.params.map { $0.displayName(in: layouts) }.joined(separator: ", ")
            return "fn(\(params)) -> \(sig.returnType.displayName(in: layouts))"
        case .erasedClosure(let sig):
            let params = sig.params.map { $0.displayName(in: layouts) }.joined(separator: ", ")
            return "closure(\(params)) -> \(sig.returnType.displayName(in: layouts))"
        case .invocation(let sig):
            return "Invocation<\(sig.returnType.displayName(in: layouts))>"
        case .threadHandle(let sig):
            return "LiThreadHandle<\(sig.returnType.displayName(in: layouts))>"
        case .ref(let inner): return "Ref<\(inner.displayName(in: layouts))>"
        case .captureCell(let inner): return "CaptureCell<\(inner.displayName(in: layouts))>"
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo:
            return displayName
        }
    }

    /// Canonical mangled name for module-independent runtime type keys.
    public func mangledName(in layouts: IRLayoutTable) -> String {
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
        case .void: return "Void"
        case .structType(let id):
            return layouts.structs.indices.contains(id) ? layouts.structs[id].name : "struct#\(id)"
        case .objectType(let id), .syncObjectType(let id):
            return layouts.objects.indices.contains(id) ? layouts.objects[id].name : "obj#\(id)"
        case .unionType(let id):
            return layouts.unions.indices.contains(id) ? layouts.unions[id].name : "union#\(id)"
        case .buffer(let elem): return "__Buffer$\(elem.mangledName(in: layouts))"
        case .moveRoot(let elem): return "__MoveRoot$\(elem.mangledName(in: layouts))"
        case .channelHandle(let elem): return "__ChannelHandle$\(elem.mangledName(in: layouts))"
        case .pipeControlHandle: return "__PipeControlHandle"
        case .pendingHandle: return "__PendingHandle"
        case .pointer(let kind, let pointee):
            let tag: String
            switch kind {
            case .single(false): tag = "SingleConstPtr"
            case .single(true): tag = "SingleMutPtr"
            case .multiple(false): tag = "MultipleConstPtr"
            case .multiple(true): tag = "MultipleMutPtr"
            case .sync(false): tag = "SyncConstPtr"
            case .sync(true): tag = "SyncMutPtr"
            case .local(false): tag = "View"
            case .local(true): tag = "Mut"
            }
            return "\(tag)<\(pointee.mangledName(in: layouts))>"
        case .function(let sig):
            let params = sig.params.map { $0.mangledName(in: layouts) }.joined(separator: ",")
            let eff = sig.effects.isPure ? "@Pure" : sig.effects.isContained ? "@Contained" : "@\(sig.effects.names.joined(separator: "+"))"
            return "Fn<(\(params)),\(sig.returnType.mangledName(in: layouts))\(eff)>"
        case .erasedClosure(let sig):
            let params = sig.params.map { $0.mangledName(in: layouts) }.joined(separator: ",")
            let eff = sig.effects.isPure ? "@Pure" : sig.effects.isContained ? "@Contained" : "@\(sig.effects.names.joined(separator: "+"))"
            return "Closure<(\(params)),\(sig.returnType.mangledName(in: layouts))\(eff)>"
        case .invocation(let sig):
            let eff = sig.effects.isPure ? "@Pure" : sig.effects.isContained ? "@Contained" : "@\(sig.effects.names.joined(separator: "+"))"
            return "Invocation<\(sig.returnType.mangledName(in: layouts))\(eff)>"
        case .threadHandle(let sig):
            return "LiThreadHandle<\(sig.returnType.mangledName(in: layouts))>"
        case .reflectDescriptor(let r): return r.descriptionName
        case .invocationInfo: return "InvocationInfo"
        case .ref(let inner): return "Ref<\(inner.mangledName(in: layouts))>"
        case .captureCell(let inner): return "CaptureCell<\(inner.mangledName(in: layouts))>"
        }
    }

    /// Recursive child types for validation and layout traversal.
    public func forEachChild(_ body: (IRType) throws -> Void) rethrows {
        switch self {
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem),
             .ref(let elem), .captureCell(let elem):
            try body(elem)
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
            for param in sig.params { try body(param) }
            try body(sig.returnType)
            for capture in sig.captures { try body(capture.type) }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
            break
        }
    }
}

// MARK: - ABI / Cleanup Metadata

public enum IRStorageRepresentation: String, Equatable, Hashable, Sendable {
    case value
    case heapBox
    case regionHeap
    case sharedHandle
    case bufferStorage
    case captureCell
    case closureEnv
    case stringValue
    case reference
}

public enum IRUnionTagEncoding: String, Equatable, Hashable, Sendable {
    case uint32VariantIndex

    public var byteWidth: Int {
        switch self {
        case .uint32VariantIndex: return 4
        }
    }

    public var byteAlignment: Int {
        switch self {
        case .uint32VariantIndex: return 4
        }
    }
}

/// Single drop/deinit ABI for IR nominal values:
/// - `T_deinit(T*)` / `T_drop(T*)` always takes the value indirectly as `.ref(T)`.
/// - For struct/object types with a declared `deinit`, `deinitFunc` is `T_deinit(T*)`
///   and fields are dropped in reverse declaration order after it returns.
/// - Unions synthesize `deinitFunc` as a tag-switched drop `T_drop(T*)` when needed.
public enum IRDestructorABI: String, Equatable, Hashable, Sendable {
    case none
    case userDeinitThenFields
    case synthesizedUnionDrop
    case pointerBox
    case bufferElements
    case closureCaptures
    case captureCell
    case channelHandle
    case pipeControlHandle
    case pendingHandle
    case invocationPayload
    case threadHandle
    case valueRecord
}

public struct IRDestructorRecord: Equatable, Hashable, Sendable {
    public let abi: IRDestructorABI
    public let deinitFunc: IRFuncID?
    public let dropsFieldsAfterDeinit: Bool

    public static let none = IRDestructorRecord(abi: .none, deinitFunc: nil, dropsFieldsAfterDeinit: false)

    public init(abi: IRDestructorABI, deinitFunc: IRFuncID? = nil, dropsFieldsAfterDeinit: Bool = false) {
        self.abi = abi
        self.deinitFunc = deinitFunc
        self.dropsFieldsAfterDeinit = dropsFieldsAfterDeinit
    }
}

public struct IRDropRecord: Equatable, Hashable, Sendable {
    public let type: IRType
    public let needsDrop: Bool
    public let destructor: IRDestructorRecord
    public let representation: IRStorageRepresentation
    /// Per-element storage/drop contract for `buffer<T>` values; nil for non-buffer types.
    public let bufferLayout: IRBufferLayout?

    public init(
        type: IRType,
        needsDrop: Bool,
        destructor: IRDestructorRecord,
        representation: IRStorageRepresentation,
        bufferLayout: IRBufferLayout? = nil
    ) {
        self.type = type
        self.needsDrop = needsDrop
        self.destructor = destructor
        self.representation = representation
        self.bufferLayout = bufferLayout
    }
}

// MARK: - Special Layout Classification Metadata

public enum IRStructSpecialKind: String, Equatable, Hashable, Sendable {
    case range
    case closedRange
}

public struct IRStructFieldRoles: Equatable, Hashable, Sendable {
    public let start: Int?
    public let end: Int?

    public init(start: Int? = nil, end: Int? = nil) {
        self.start = start
        self.end = end
    }

    public var isEmpty: Bool { start == nil && end == nil }
}

public enum IRObjectSpecialKind: String, Equatable, Hashable, Sendable {
    case array
    case fixedArray
    case slice
    case mutSlice
    case stringSlice
    case channelEndpoint
}

public struct IRObjectFieldRoles: Equatable, Hashable, Sendable {
    public let storage: Int?
    public let length: Int?
    public let capacity: Int?
    public let buffer: Int?
    public let offset: Int?
    public let base: Int?
    public let byteOffset: Int?
    public let byteLength: Int?
    public let handle: Int?

    public init(
        storage: Int? = nil,
        length: Int? = nil,
        capacity: Int? = nil,
        buffer: Int? = nil,
        offset: Int? = nil,
        base: Int? = nil,
        byteOffset: Int? = nil,
        byteLength: Int? = nil,
        handle: Int? = nil
    ) {
        self.storage = storage
        self.length = length
        self.capacity = capacity
        self.buffer = buffer
        self.offset = offset
        self.base = base
        self.byteOffset = byteOffset
        self.byteLength = byteLength
        self.handle = handle
    }

    public var isEmpty: Bool {
        storage == nil && length == nil && capacity == nil && buffer == nil
            && offset == nil && base == nil && byteOffset == nil && byteLength == nil
            && handle == nil
    }
}

public enum IRUnionSpecialKind: String, Equatable, Hashable, Sendable {
    case optional
    case result
    case fsError
    case channelSendResult
    case channelTrySendResult
    case channelRecvResult
    case channelTryRecvResult
    case reflectSideEffect
    case reflectPointerAccess
    case reflectParamAccess
}

public enum IRFsErrorVariantRole: String, CaseIterable, Equatable, Hashable, Sendable {
    case notFound = "NotFound"
    case permissionDenied = "PermissionDenied"
    case alreadyExists = "AlreadyExists"
    case isDirectory = "IsDirectory"
    case notDirectory = "NotDirectory"
    case invalidUtf8 = "InvalidUtf8"
    case ioFailure = "IoFailure"
}

public enum IRReflectSideEffectVariantRole: Equatable, Hashable, Sendable {
    case pure
    case contained
    case effect(IREffect)
    case unknown
}

public struct IRUnionVariantRoles: Equatable, Hashable, Sendable {
    public let some: Int?
    public let none: Int?
    public let ok: Int?
    public let err: Int?
    public let sent: Int?
    public let full: Int?
    public let disconnected: Int?
    public let value: Int?
    public let take: Int?
    public let empty: Int?
    public let closed: Int?
    public let pure: Int?
    public let contained: Int?
    public let single: Int?
    public let multiple: Int?
    public let sync: Int?
    public let isolated: Int?
    public let local: Int?
    public let notAPointer: Int?
    /// For `.fsError`: role per declaration index (nil for unknown/unmapped variants).
    public let fsErrorRoles: [IRFsErrorVariantRole?]
    /// For `.reflectSideEffect`: role per declaration index.
    public let reflectSideEffectRoles: [IRReflectSideEffectVariantRole]
    /// For channel result unions: exact element type stored at layout registration.
    public let channelElementType: IRTypeDescriptor?

    public init(
        some: Int? = nil,
        none: Int? = nil,
        ok: Int? = nil,
        err: Int? = nil,
        sent: Int? = nil,
        full: Int? = nil,
        disconnected: Int? = nil,
        value: Int? = nil,
        empty: Int? = nil,
        closed: Int? = nil,
        pure: Int? = nil,
        contained: Int? = nil,
        single: Int? = nil,
        multiple: Int? = nil,
        sync: Int? = nil,
        isolated: Int? = nil,
        local: Int? = nil,
        notAPointer: Int? = nil,
        take: Int? = nil,
        fsErrorRoles: [IRFsErrorVariantRole?] = [],
        reflectSideEffectRoles: [IRReflectSideEffectVariantRole] = [],
        channelElementType: IRTypeDescriptor? = nil
    ) {
        self.some = some
        self.none = none
        self.ok = ok
        self.err = err
        self.sent = sent
        self.full = full
        self.disconnected = disconnected
        self.value = value
        self.take = take
        self.empty = empty
        self.closed = closed
        self.pure = pure
        self.contained = contained
        self.single = single
        self.multiple = multiple
        self.sync = sync
        self.isolated = isolated
        self.local = local
        self.notAPointer = notAPointer
        self.fsErrorRoles = fsErrorRoles
        self.reflectSideEffectRoles = reflectSideEffectRoles
        self.channelElementType = channelElementType
    }

    public var isEmpty: Bool {
        some == nil && none == nil && ok == nil && err == nil
            && sent == nil && full == nil && disconnected == nil
            && value == nil && empty == nil && closed == nil
            && pure == nil && contained == nil
            && single == nil && multiple == nil && sync == nil
            && isolated == nil && local == nil && notAPointer == nil
            && fsErrorRoles.isEmpty && reflectSideEffectRoles.isEmpty
            && channelElementType == nil
    }
}

// MARK: - Buffer Storage Drop Contract

public enum IRBufferDropStrategy: String, Equatable, Hashable, Sendable {
    /// Element storage has no drop obligation; dropping the buffer is a no-op.
    case none
    /// Traverse initialized buffer slots once in reverse order using `elementType`.
    case traverseElements
}

public struct IRBufferLayout: Equatable, Hashable, Sendable {
    public let elementType: IRType
    public let elementSize: Int
    public let elementAlignment: Int
    public let elementNeedsDrop: Bool
    public let elementDestructor: IRDestructorRecord
    /// Buffers support uninitialized/sparse slots (nil elements are skipped).
    public let skipsUninitializedSlots: Bool
    public let dropStrategy: IRBufferDropStrategy

    public init(
        elementType: IRType,
        elementSize: Int,
        elementAlignment: Int,
        elementNeedsDrop: Bool,
        elementDestructor: IRDestructorRecord,
        skipsUninitializedSlots: Bool = true,
        dropStrategy: IRBufferDropStrategy
    ) {
        self.elementType = elementType
        self.elementSize = elementSize
        self.elementAlignment = elementAlignment
        self.elementNeedsDrop = elementNeedsDrop
        self.elementDestructor = elementDestructor
        self.skipsUninitializedSlots = skipsUninitializedSlots
        self.dropStrategy = dropStrategy
    }
}

public enum IRBuiltinLayoutKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case string
    case buffer
    case moveRoot
    case channelHandle
    case pipeControlHandle
    case pendingHandle
    case invocationPayload
    case closure
    case captureCell
    case invocation
    case threadHandle
    case ref
    case invocationInfo
}

public struct IRBuiltinLayout: Equatable, Hashable, Sendable {
    public let kind: IRBuiltinLayoutKind
    public let size: Int
    public let alignment: Int
    public let representation: IRStorageRepresentation
    public let needsDrop: Bool
    public let destructorABI: IRDestructorABI

    public init(
        kind: IRBuiltinLayoutKind,
        size: Int,
        alignment: Int,
        representation: IRStorageRepresentation,
        needsDrop: Bool,
        destructorABI: IRDestructorABI
    ) {
        self.kind = kind
        self.size = size
        self.alignment = alignment
        self.representation = representation
        self.needsDrop = needsDrop
        self.destructorABI = destructorABI
    }
}

/// Deterministic ABI sizing/alignment constants used by `IRLayoutTable.finalizeABI()`.
public enum IRABI {
    public static let pointerSize = 8
    public static let pointerAlignment = 8
    public static let unionTagEncoding: IRUnionTagEncoding = .uint32VariantIndex
    public static let unionTagWidth = unionTagEncoding.byteWidth

    public static func alignUp(_ value: Int, to alignment: Int) -> Int {
        guard alignment > 1 else { return value }
        let rem = value % alignment
        return rem == 0 ? value : value + (alignment - rem)
    }
}

// MARK: - Module Metadata & Layouts

public struct IRStructFieldLayout: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: IRType
    public var offset: Int
    public var size: Int
    public var alignment: Int

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: IRType,
        offset: Int = 0,
        size: Int = 0,
        alignment: Int = 1
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.offset = offset
        self.size = size
        self.alignment = alignment
    }
}

public struct IRCallableStructTarget: Equatable, Hashable, Sendable {
    public let funcID: IRFuncID
    public let takesSelf: Bool
    public let tier: CallableTier

    public init(funcID: IRFuncID, takesSelf: Bool, tier: CallableTier = .call) {
        self.funcID = funcID
        self.takesSelf = takesSelf
        self.tier = tier
    }
}

public struct IRStructLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public var fields: [IRStructFieldLayout]
    public var deinitFunc: IRFuncID?
    public var needsDrop: Bool
    /// Synthetic positional aggregate lowered from a native tuple type.
    public let isTuple: Bool
    public var size: Int
    public var alignment: Int
    public var representation: IRStorageRepresentation
    public var destructor: IRDestructorRecord
    /// IR-owned classification of stdlib special-layout structs (never derived by name in the VM).
    public var specialKind: IRStructSpecialKind?
    public var fieldRoles: IRStructFieldRoles
    /// Direct static call target for compiler-synthesized unboxed closure/function-item structs.
    public var callableTarget: IRCallableStructTarget?

    public init(
        id: IRTypeID,
        name: String,
        fields: [IRStructFieldLayout],
        deinitFunc: IRFuncID? = nil,
        needsDrop: Bool = false,
        isTuple: Bool = false,
        size: Int = 0,
        alignment: Int = 1,
        representation: IRStorageRepresentation = .value,
        destructor: IRDestructorRecord = .none,
        specialKind: IRStructSpecialKind? = nil,
        fieldRoles: IRStructFieldRoles = IRStructFieldRoles(),
        callableTarget: IRCallableStructTarget? = nil
    ) {
        self.id = id
        self.name = name
        self.fields = fields
        self.deinitFunc = deinitFunc
        self.needsDrop = needsDrop
        self.isTuple = isTuple
        self.size = size
        self.alignment = alignment
        self.representation = representation
        self.destructor = destructor
        self.specialKind = specialKind
        self.fieldRoles = fieldRoles
        self.callableTarget = callableTarget
    }

    public func fieldIndex(named name: String) -> Int? {
        fields.firstIndex(where: { $0.name == name })
    }
}

public struct IRObjectFieldLayout: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: IRType
    public let isMutable: Bool
    public let visibility: IRVisibility
    public var defaultFunc: IRFuncID?
    public var offset: Int
    public var size: Int
    public var alignment: Int

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: IRType,
        isMutable: Bool,
        visibility: IRVisibility,
        defaultFunc: IRFuncID? = nil,
        offset: Int = 0,
        size: Int = 0,
        alignment: Int = 1
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.visibility = visibility
        self.defaultFunc = defaultFunc
        self.offset = offset
        self.size = size
        self.alignment = alignment
    }
}

public struct IRMethodEntry: Equatable, Sendable {
    public let name: String
    public var methodID: IRMethodID
    public let funcID: IRFuncID
    public let isMutating: Bool
    public let isConsuming: Bool
    public let visibility: IRVisibility
    public let params: [IRParam]
    public let returnType: IRTypeDescriptor
    public let returnIRType: IRType

    public init(
        name: String,
        methodID: IRMethodID = 0,
        funcID: IRFuncID,
        isMutating: Bool,
        isConsuming: Bool = false,
        visibility: IRVisibility,
        params: [IRParam],
        returnType: IRTypeDescriptor,
        returnIRType: IRType? = nil
    ) {
        self.name = name
        self.methodID = methodID
        self.funcID = funcID
        self.isMutating = isMutating
        self.isConsuming = isConsuming
        self.visibility = visibility
        self.params = params
        self.returnType = returnType
        self.returnIRType = returnIRType ?? returnType.primitiveIRType ?? .void
    }
}

public struct IRObjectLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public var fields: [IRObjectFieldLayout]
    public var initFunc: IRFuncID?
    public let initVisibility: IRVisibility
    public var initParams: [IRParam]
    public var deinitFunc: IRFuncID?
    public var methods: [IRMethodEntry]
    public var needsDrop: Bool
    public var size: Int
    public var alignment: Int
    public var representation: IRStorageRepresentation
    public var destructor: IRDestructorRecord
    /// IR-owned classification of stdlib special-layout objects (never derived by name in the VM).
    public var specialKind: IRObjectSpecialKind?
    public var fieldRoles: IRObjectFieldRoles

    public init(
        id: IRTypeID,
        name: String,
        isSynchronized: Bool,
        isIsolated: Bool = false,
        fields: [IRObjectFieldLayout],
        initFunc: IRFuncID? = nil,
        initVisibility: IRVisibility = .public,
        initParams: [IRParam] = [],
        deinitFunc: IRFuncID? = nil,
        methods: [IRMethodEntry] = [],
        needsDrop: Bool = false,
        size: Int = 0,
        alignment: Int = 1,
        representation: IRStorageRepresentation = .value,
        destructor: IRDestructorRecord = .none,
        specialKind: IRObjectSpecialKind? = nil,
        fieldRoles: IRObjectFieldRoles = IRObjectFieldRoles()
    ) {
        self.id = id
        self.name = name
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.fields = fields
        self.initFunc = initFunc
        self.initVisibility = initVisibility
        self.initParams = initParams
        self.deinitFunc = deinitFunc
        self.methods = methods
        self.needsDrop = needsDrop
        self.size = size
        self.alignment = alignment
        self.representation = representation
        self.destructor = destructor
        self.specialKind = specialKind
        self.fieldRoles = fieldRoles
        self.normalizeMethods()
    }

    public mutating func normalizeMethods() {
        methods.sort { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
        for idx in methods.indices {
            methods[idx].methodID = idx
        }
    }

    public mutating func addMethod(_ entry: IRMethodEntry) {
        methods.append(entry)
        normalizeMethods()
    }

    public func fieldIndex(named name: String) -> Int? {
        fields.firstIndex(where: { $0.name == name })
    }

    public func methodIndex(named name: String) -> Int? {
        methods.firstIndex(where: { $0.name == name })
    }

    public func methodEntry(named name: String) -> IRMethodEntry? {
        guard let idx = methodIndex(named: name) else { return nil }
        return methods[idx]
    }

    public func methodEntry(id: IRMethodID) -> IRMethodEntry? {
        guard methods.indices.contains(id), methods[id].methodID == id else { return nil }
        return methods[id]
    }

    /// Deterministic ordered method list for backend emission.
    public var orderedMethods: [IRMethodEntry] {
        methods.sorted { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
    }
}

public struct IRUnionVariantLayout: Equatable, Sendable {
    public let name: String
    public var fields: [IRStructFieldLayout]
    public var payloadOffset: Int
    public var payloadSize: Int
    public var payloadAlignment: Int

    public init(
        name: String,
        fields: [IRStructFieldLayout],
        payloadOffset: Int = 0,
        payloadSize: Int = 0,
        payloadAlignment: Int = 1
    ) {
        self.name = name
        self.fields = fields
        self.payloadOffset = payloadOffset
        self.payloadSize = payloadSize
        self.payloadAlignment = payloadAlignment
    }
}

public struct IRUnionLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public var variants: [IRUnionVariantLayout]
    public var needsDrop: Bool
    public var methods: [IRMethodEntry]
    public var deinitFunc: IRFuncID?
    public var tagWidth: Int
    public var tagEncoding: IRUnionTagEncoding
    public var payloadOffset: Int
    public var size: Int
    public var alignment: Int
    public var representation: IRStorageRepresentation
    public var destructor: IRDestructorRecord
    /// IR-owned classification of stdlib/builtin special unions (never derived by name in the VM).
    public var specialKind: IRUnionSpecialKind?
    public var variantRoles: IRUnionVariantRoles

    public init(
        id: IRTypeID,
        name: String,
        variants: [IRUnionVariantLayout],
        needsDrop: Bool = false,
        methods: [IRMethodEntry] = [],
        deinitFunc: IRFuncID? = nil,
        tagWidth: Int = 0,
        tagEncoding: IRUnionTagEncoding = .uint32VariantIndex,
        payloadOffset: Int = 0,
        size: Int = 0,
        alignment: Int = 1,
        representation: IRStorageRepresentation = .value,
        destructor: IRDestructorRecord = .none,
        specialKind: IRUnionSpecialKind? = nil,
        variantRoles: IRUnionVariantRoles = IRUnionVariantRoles()
    ) {
        self.id = id
        self.name = name
        self.variants = variants
        self.needsDrop = needsDrop
        self.methods = methods
        self.deinitFunc = deinitFunc
        self.tagWidth = tagWidth
        self.tagEncoding = tagEncoding
        self.payloadOffset = payloadOffset
        self.size = size
        self.alignment = alignment
        self.representation = representation
        self.destructor = destructor
        self.specialKind = specialKind
        self.variantRoles = variantRoles
        self.normalizeMethods()
    }

    public mutating func normalizeMethods() {
        methods.sort { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
        for idx in methods.indices {
            methods[idx].methodID = idx
        }
    }

    public mutating func addMethod(_ entry: IRMethodEntry) {
        methods.append(entry)
        normalizeMethods()
    }

    public func variantIndex(named name: String) -> Int? {
        variants.firstIndex(where: { $0.name == name })
    }

    public func methodIndex(named name: String) -> Int? {
        methods.firstIndex(where: { $0.name == name })
    }

    public func methodEntry(named name: String) -> IRMethodEntry? {
        guard let idx = methodIndex(named: name) else { return nil }
        return methods[idx]
    }

    public func methodEntry(id: IRMethodID) -> IRMethodEntry? {
        guard methods.indices.contains(id), methods[id].methodID == id else { return nil }
        return methods[id]
    }

    /// Deterministic ordered method list for backend emission.
    public var orderedMethods: [IRMethodEntry] {
        methods.sorted { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
    }
}

public struct IRGlobal: Equatable, Sendable {
    public let id: IRGlobalID
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: IRType
    public let isMutable: Bool
    public var initFunc: IRFuncID?
    /// Non-nil when this global is initialized together with other bindings by
    /// a single grouped initializer function (e.g. top-level destructuring).
    public var initGroupID: Int?
    public var needsDrop: Bool
    public var destructor: IRDestructorRecord
    public var hasMovedState: Bool

    /// Convenience alias for the global destructor slot (`T_deinit(T*)`/`T_drop(T*)`).
    public var deinitFunc: IRFuncID? { destructor.deinitFunc }
    /// Convenience alias for the moved-bit storage requirement.
    public var isMoveTracked: Bool { hasMovedState }

    public init(
        id: IRGlobalID,
        name: String,
        type: IRTypeDescriptor,
        irType: IRType,
        isMutable: Bool,
        initFunc: IRFuncID? = nil,
        initGroupID: Int? = nil,
        needsDrop: Bool = false,
        destructor: IRDestructorRecord = .none,
        hasMovedState: Bool = true
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.initFunc = initFunc
        self.initGroupID = initGroupID
        self.needsDrop = needsDrop
        self.destructor = destructor
        self.hasMovedState = hasMovedState
    }
}

// MARK: - Constants & Intrinsics

public enum IRConst: Equatable, Hashable, Sendable {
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
    case invocationInfo(IRInvocationDescriptor)
    case methodReference(String)

    public var displayString: String {
        switch self {
        case .int8(let v): return "\(v)i8"
        case .int16(let v): return "\(v)i16"
        case .int32(let v): return "\(v)i32"
        case .int64(let v): return "\(v)i64"
        case .uint8(let v): return "\(v)u8"
        case .uint16(let v): return "\(v)u16"
        case .uint32(let v): return "\(v)u32"
        case .uint64(let v): return "\(v)u64"
        case .float32(let v): return "\(v)f32"
        case .float64(let v): return "\(v)f64"
        case .string(let s): return "\"\(s.replacingOccurrences(of: "\n", with: "\\n"))\""
        case .bool(let b): return b ? "true" : "false"
        case .void: return "void"
        case .uninitialized: return "<uninit>"
        case .invocationInfo(let d): return "invocation_info(\(d.targetDisplayName))"
        case .methodReference(let key): return "method_reference(\(key))"
        }
    }
}

public enum IRIntrinsic: String, CaseIterable, Equatable, Hashable, Sendable {
    case trap = "__trap"
    case bufAlloc = "__bufAlloc"
    case bufGet = "__bufGet"
    case bufSet = "__bufSet"
    case bufSetMut = "__bufSetMut"
    case bufClear = "__bufClear"
    case bufClearMut = "__bufClearMut"
    case bufLen = "__bufLen"
    case bufAt = "__bufAt"
    case bufAtMut = "__bufAtMut"
    case bufSwap = "__bufSwap"
    case bufResize = "__bufResize"
    case bufTake = "__bufTake"
    case bufShiftRight = "__bufShiftRight"
    case bufShiftLeft = "__bufShiftLeft"
    case bufMutDup = "__bufMutDup"
    case bufEmpty = "__bufEmpty"
    case bufEmptyVal = "__bufEmptyVal"
    case moveRootDetach = "__moveRootDetach"
    case moveRootEmpty = "__moveRootEmpty"
    case moveRootTake = "__moveRootTake"
    case moveRootClear = "__moveRootClear"
    case moveRootAt = "__moveRootAt"
    case formatValue = "__formatValue"
    case builtinCompare = "__builtinCompare"
    case builtinHash = "__builtinHash"
    case executeInvocation = "__executeInvocation"
    case spawnUnchecked = "__spawnUnchecked"
    case joinThread = "__joinThread"

    // String (Unicode scalar semantics & UTF-8 byte views)
    case strLen = "__strLen"
    case strByteLen = "__strByteLen"
    case strCharAt = "__strCharAt"
    case strSlice = "__strSlice"
    case strValidateUtf8Range = "__strValidateUtf8Range"
    case strByteSlice = "__strByteSlice"
    case strCodePointAt = "__strCodePointAt"
    case strFromCodePoint = "__strFromCodePoint"
    case strIndexOf = "__strIndexOf"
    case strLastIndexOf = "__strLastIndexOf"
    case strToLower = "__strToLower"
    case strToUpper = "__strToUpper"
    case strTrim = "__strTrim"
    case strTrimStart = "__strTrimStart"
    case strTrimEnd = "__strTrimEnd"

    // Float parsing / formatting
    case floatToString = "__floatToString"
    case parseFloatValid = "__parseFloatValid"
    case parseFloatValue = "__parseFloatValue"

    // Math (Float64)
    case mathSqrt = "__mathSqrt"
    case mathCbrt = "__mathCbrt"
    case mathPow = "__mathPow"
    case mathSin = "__mathSin"
    case mathCos = "__mathCos"
    case mathTan = "__mathTan"
    case mathAsin = "__mathAsin"
    case mathAcos = "__mathAcos"
    case mathAtan = "__mathAtan"
    case mathAtan2 = "__mathAtan2"
    case mathHypot = "__mathHypot"
    case mathExp = "__mathExp"
    case mathLn = "__mathLn"
    case mathLog10 = "__mathLog10"
    case mathLog2 = "__mathLog2"
    case mathFloor = "__mathFloor"
    case mathCeil = "__mathCeil"
    case mathRound = "__mathRound"
    case mathTrunc = "__mathTrunc"
    case mathFmod = "__mathFmod"
    case mathIsNaN = "__mathIsNaN"
    case mathIsInfinite = "__mathIsInfinite"
    case mathIsFinite = "__mathIsFinite"

    // Deterministic PRNG (SplitMix64)
    case rngNext = "__rngNext"
    case rngMix = "__rngMix"
    case rngToUnitFloat = "__rngToUnitFloat"

    // Console I/O
    case ioWrite = "__ioWrite"
    case ioWriteLine = "__ioWriteLine"
    case ioWriteErr = "__ioWriteErr"
    case ioWriteErrLine = "__ioWriteErrLine"
    case ioReadLine = "__ioReadLine"
    case ioFlush = "__ioFlush"
    case debugPrintln = "__debugPrintln"
    case debugNoOp = "__debugNoOp"

    // File System
    case fsReadText = "__fsReadText"
    case fsWriteText = "__fsWriteText"
    case fsAppendText = "__fsAppendText"
    case fsExists = "__fsExists"
    case fsIsFile = "__fsIsFile"
    case fsIsDir = "__fsIsDir"
    case fsRemoveFile = "__fsRemoveFile"
    case fsRemoveDir = "__fsRemoveDir"
    case fsCreateDirAll = "__fsCreateDirAll"
    case fsListDir = "__fsListDir"

    // Environment & Process
    case envGet = "__envGet"
    case envSet = "__envSet"
    case envUnset = "__envUnset"
    case envArgs = "__envArgs"
    case envCwd = "__envCwd"
    case envSetCwd = "__envSetCwd"

    // Time & System Random
    case timeNowUnixNanos = "__timeNowUnixNanos"
    case timeMonotonicNanos = "__timeMonotonicNanos"
    case timeSleepMillis = "__timeSleepMillis"
    case randUInt64 = "__randUInt64"

    // Channels (`std.channels`; each carries the monomorphized element type `T`)
    case channelOneShotCreate = "__channelOneShotCreate"
    case channelBounded = "__channelBounded"
    case channelRendezvous = "__channelRendezvous"
    case channelMpscBounded = "__channelMpscBounded"
    case channelMpscRendezvous = "__channelMpscRendezvous"
    case channelMpmcBounded = "__channelMpmcBounded"
    case channelMpmcRendezvous = "__channelMpmcRendezvous"
    case channelOneShotSend = "__channelOneShotSend"
    case channelOneShotRecv = "__channelOneShotRecv"
    case channelSend = "__channelSend"
    case channelTrySend = "__channelTrySend"
    case channelRecv = "__channelRecv"
    case channelTryRecv = "__channelTryRecv"
    case channelCloseSender = "__channelCloseSender"
    case channelCloseReceiver = "__channelCloseReceiver"
    case channelSenderIsClosed = "__channelSenderIsClosed"
    case channelReceiverIsClosed = "__channelReceiverIsClosed"
    case channelMpscCloneSender = "__channelMpscCloneSender"
    case channelMpmcCloneSender = "__channelMpmcCloneSender"
    case channelMpmcCloneReceiver = "__channelMpmcCloneReceiver"

    var channelKind: IRChannelIntrinsic? {
        IRChannelIntrinsic(rawValue: rawValue)
    }

    var isChannelFamily: Bool {
        channelKind != nil
    }

    // Parallel pipeline (`std.parallel.pipe`) internal runtime intrinsics
    case pipeControlCreate = "__pipeControlCreate"
    case pipeControlCancel = "__pipeControlCancel"
    case pipeControlIsCancelled = "__pipeControlIsCancelled"
    case pipeControlThrowIfTrapped = "__pipeControlThrowIfTrapped"
    case pipeControlDrainAborted = "__pipeControlDrainAborted"
    case pipeControlRegisterChannel = "__pipeControlRegisterChannel"
    case pipeControlAttachLastReceiverCancel = "__pipeControlAttachLastReceiverCancel"
    case pipeRecvAbortable = "__pipeRecvAbortable"
    case pipeRecvAbortablePush = "__pipeRecvAbortablePush"
    case pipeSpawn = "__pipeSpawn"
    case pipeCallSinkGuarded = "__pipeCallSinkGuarded"
    case pipeArrayTakeAt = "__pipeArrayTakeAt"
    case pipeOptionalPush = "__pipeOptionalPush"

    var pipeKind: IRPipeIntrinsic? {
        IRPipeIntrinsic(rawValue: rawValue)
    }

    var isPipeFamily: Bool {
        pipeKind != nil
    }

    // Non-ambient parallel runtime (`std.parallel` Core & Layers 1-2) intrinsics
    case parallelOffload = "__parallelOffload"
    case parallelRunInline = "__parallelRunInline"
    case parallelWait = "__parallelWait"
    case parallelHasTrap = "__parallelHasTrap"
    case parallelRethrow = "__parallelRethrow"
    case parallelTakeResult = "__parallelTakeResult"
    case parallelPendingDrop = "__parallelPendingDrop"
    case parallelWorkerCount = "__parallelWorkerCount"
    case parallelArrayTakeAt = "__parallelArrayTakeAt"
    case parallelScopedMapChunks = "__parallelScopedMapChunks"
    case parallelScopedForEachChunkMut = "__parallelScopedForEachChunkMut"
    case parallelScopedMap = "__parallelScopedMap"
    case parallelScopedForEachMut = "__parallelScopedForEachMut"
    case parallelScopedJoin = "__parallelScopedJoin"
    case parallelScopedRun = "__parallelScopedRun"
    case parallelBatchSlice = "__parallelBatchSlice"
    case parallelBatchMove = "__parallelBatchMove"
    case parallelBatchShouldStop = "__parallelBatchShouldStop"
    case parallelBatchMarkDecisive = "__parallelBatchMarkDecisive"

    var parallelKind: IRParallelIntrinsic? {
        IRParallelIntrinsic(rawValue: rawValue)
    }

    var isParallelFamily: Bool {
        parallelKind != nil
    }
}

/// Non-ambient parallel runtime subset of `IRIntrinsic` used for exhaustive dispatch.
public enum IRParallelIntrinsic: String, CaseIterable, Equatable, Hashable, Sendable {
    case parallelOffload = "__parallelOffload"
    case parallelRunInline = "__parallelRunInline"
    case parallelWait = "__parallelWait"
    case parallelHasTrap = "__parallelHasTrap"
    case parallelRethrow = "__parallelRethrow"
    case parallelTakeResult = "__parallelTakeResult"
    case parallelPendingDrop = "__parallelPendingDrop"
    case parallelWorkerCount = "__parallelWorkerCount"
    case parallelArrayTakeAt = "__parallelArrayTakeAt"
    case parallelScopedMapChunks = "__parallelScopedMapChunks"
    case parallelScopedForEachChunkMut = "__parallelScopedForEachChunkMut"
    case parallelScopedMap = "__parallelScopedMap"
    case parallelScopedForEachMut = "__parallelScopedForEachMut"
    case parallelScopedJoin = "__parallelScopedJoin"
    case parallelScopedRun = "__parallelScopedRun"
    case parallelBatchSlice = "__parallelBatchSlice"
    case parallelBatchMove = "__parallelBatchMove"
    case parallelBatchShouldStop = "__parallelBatchShouldStop"
    case parallelBatchMarkDecisive = "__parallelBatchMarkDecisive"
}

/// Pipe-family subset of `IRIntrinsic` used for exhaustive dispatch.
public enum IRPipeIntrinsic: String, CaseIterable, Equatable, Hashable, Sendable {
    case pipeControlCreate = "__pipeControlCreate"
    case pipeControlCancel = "__pipeControlCancel"
    case pipeControlIsCancelled = "__pipeControlIsCancelled"
    case pipeControlThrowIfTrapped = "__pipeControlThrowIfTrapped"
    case pipeControlDrainAborted = "__pipeControlDrainAborted"
    case pipeControlRegisterChannel = "__pipeControlRegisterChannel"
    case pipeControlAttachLastReceiverCancel = "__pipeControlAttachLastReceiverCancel"
    case pipeRecvAbortable = "__pipeRecvAbortable"
    case pipeRecvAbortablePush = "__pipeRecvAbortablePush"
    case pipeSpawn = "__pipeSpawn"
    case pipeCallSinkGuarded = "__pipeCallSinkGuarded"
    case pipeArrayTakeAt = "__pipeArrayTakeAt"
    case pipeOptionalPush = "__pipeOptionalPush"
}

/// Channel-family subset of `IRIntrinsic` used for exhaustive dispatch.
public enum IRChannelIntrinsic: String, CaseIterable, Equatable, Hashable, Sendable {
    case channelOneShotCreate = "__channelOneShotCreate"
    case channelBounded = "__channelBounded"
    case channelRendezvous = "__channelRendezvous"
    case channelMpscBounded = "__channelMpscBounded"
    case channelMpscRendezvous = "__channelMpscRendezvous"
    case channelMpmcBounded = "__channelMpmcBounded"
    case channelMpmcRendezvous = "__channelMpmcRendezvous"
    case channelOneShotSend = "__channelOneShotSend"
    case channelOneShotRecv = "__channelOneShotRecv"
    case channelSend = "__channelSend"
    case channelTrySend = "__channelTrySend"
    case channelRecv = "__channelRecv"
    case channelTryRecv = "__channelTryRecv"
    case channelCloseSender = "__channelCloseSender"
    case channelCloseReceiver = "__channelCloseReceiver"
    case channelSenderIsClosed = "__channelSenderIsClosed"
    case channelReceiverIsClosed = "__channelReceiverIsClosed"
    case channelMpscCloneSender = "__channelMpscCloneSender"
    case channelMpmcCloneSender = "__channelMpmcCloneSender"
    case channelMpmcCloneReceiver = "__channelMpmcCloneReceiver"
}

// MARK: - Function & CFG Representation

public enum IRParamPassMode: Equatable, Hashable, Sendable {
    case byValue
    case borrowReadOnly
    case borrowMutable
    case ownedTransfer
    case sharedPointer

    public var calleeOwnsParameter: Bool { self == .ownedTransfer }
    public var isBorrow: Bool { self == .borrowReadOnly || self == .borrowMutable }
}

public struct IRParam: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: IRType
    public let isTake: Bool
    public let passMode: IRParamPassMode
    /// True when a backend must pass this parameter indirectly (by reference)
    /// instead of copy-in/copy-out. Required for mutable borrows of values that
    /// transitively contain cyclic `link T` (`multiple mut ptr T`) graphs.
    public let requiresReference: Bool

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: IRType,
        isTake: Bool = false,
        passMode: IRParamPassMode = .byValue,
        requiresReference: Bool = false
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isTake = isTake
        self.passMode = passMode
        self.requiresReference = requiresReference
    }
}

public struct IRLocal: Equatable, Sendable {
    public let reg: IRReg
    public let name: String
    public let type: IRType
    public let needsDrop: Bool
    public let isMoveFlag: Bool

    public init(reg: IRReg, name: String, type: IRType, needsDrop: Bool = false, isMoveFlag: Bool = false) {
        self.reg = reg
        self.name = name
        self.type = type
        self.needsDrop = needsDrop
        self.isMoveFlag = isMoveFlag
    }
}

public enum IRInst: Equatable, Sendable {
    // Constants & Moves
    case loadConst(dst: IRReg, value: IRConst)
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

    // Closures / Capture Cells (Option 4A)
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
}

public struct IRSwitchCase: Equatable, Sendable {
    public let variantIndex: Int
    public let block: IRBlockID

    public init(variantIndex: Int, block: IRBlockID) {
        self.variantIndex = variantIndex
        self.block = block
    }
}

public enum IRTerminator: Equatable, Sendable {
    case jump(IRBlockID)
    case branch(cond: IRReg, thenBlock: IRBlockID, elseBlock: IRBlockID)
    case switchTag(tag: IRReg, cases: [IRSwitchCase], defaultBlock: IRBlockID)
    case returnValue(IRReg?)
    case unreachable
}

/// Explicit frame-unwind contract for monitor locks and trap edges.
/// A non-VM backend must, when a trap/unreachable edge exits a frame, unlock
/// each monitor listed for the active site in reverse acquisition order.
public struct IRMonitorUnwindSite: Equatable, Sendable {
    public let blockID: IRBlockID
    /// Instruction index within the block, or `nil` for the block terminator.
    public let instructionIndex: Int?
    /// Active monitors at this site in acquisition order (unlock in reverse).
    public let monitors: [IRReg]

    public init(blockID: IRBlockID, instructionIndex: Int?, monitors: [IRReg]) {
        self.blockID = blockID
        self.instructionIndex = instructionIndex
        self.monitors = monitors
    }
}

public struct IRMonitorUnwindContract: Equatable, Sendable {
    public enum Policy: String, Equatable, Sendable {
        case none
        case unlockActiveLIFO
    }

    public let policy: Policy
    public let sites: [IRMonitorUnwindSite]

    public init(policy: Policy, sites: [IRMonitorUnwindSite]) {
        self.policy = policy
        self.sites = sites
    }

    public static let none = IRMonitorUnwindContract(policy: .none, sites: [])

    public var hasMonitors: Bool { policy == .unlockActiveLIFO }

    /// Computes the deterministic trap/unwind sites from CFG monitor stacks.
    public static func compute(blocks: [IRBasicBlock]) -> IRMonitorUnwindContract {
        guard !blocks.isEmpty else { return .none }
        var entryMonitors = [IRBlockID: [IRReg]](minimumCapacity: blocks.count)
        entryMonitors[0] = []
        var worklist: [IRBlockID] = [0]
        var seen = Set<IRBlockID>([0])
        var hasAnyLock = false
        while !worklist.isEmpty {
            let blockID = worklist.removeFirst()
            guard let startStack = entryMonitors[blockID] else { continue }
            let block = blocks[blockID]
            var stack = startStack
            for inst in block.instructions {
                switch inst {
                case .lockMonitor(let reg):
                    hasAnyLock = true
                    stack.append(reg)
                case .unlockMonitor(let reg):
                    if let idx = stack.lastIndex(of: reg) {
                        stack.remove(at: idx)
                    }
                default:
                    break
                }
            }
            let successors: [IRBlockID]
            switch block.terminator {
            case .jump(let target): successors = [target]
            case .branch(_, let thenBlock, let elseBlock): successors = [thenBlock, elseBlock]
            case .switchTag(_, let cases, let defaultBlock): successors = cases.map(\.block) + [defaultBlock]
            case .returnValue, .unreachable: successors = []
            }
            for succ in successors where blocks.indices.contains(succ) {
                if entryMonitors[succ] == nil {
                    entryMonitors[succ] = stack
                }
                if seen.insert(succ).inserted {
                    worklist.append(succ)
                }
            }
        }
        guard hasAnyLock else { return .none }
        var sites: [IRMonitorUnwindSite] = []
        for block in blocks {
            guard let startStack = block.entryMonitorsForUnwind(initial: entryMonitors[block.id] ?? []) else { continue }
            var stack = startStack
            for (idx, inst) in block.instructions.enumerated() {
                switch inst {
                case .lockMonitor(let reg):
                    stack.append(reg)
                case .unlockMonitor(let reg):
                    if let pos = stack.lastIndex(of: reg) { stack.remove(at: pos) }
                default:
                    break
                }
                if !stack.isEmpty {
                    sites.append(IRMonitorUnwindSite(blockID: block.id, instructionIndex: idx, monitors: stack))
                }
            }
            if !stack.isEmpty {
                sites.append(IRMonitorUnwindSite(blockID: block.id, instructionIndex: nil, monitors: stack))
            }
        }
        return IRMonitorUnwindContract(policy: .unlockActiveLIFO, sites: sites)
    }
}

private extension IRBasicBlock {
    /// Helper preserving deterministic entry monitor stack computation above.
    func entryMonitorsForUnwind(initial: [IRReg]) -> [IRReg]? {
        initial
    }
}

public struct IRBasicBlock: Equatable, Sendable {
    public let id: IRBlockID
    public let label: String
    public var instructions: [IRInst]
    public var terminator: IRTerminator
    /// Active monitors that may need release on a trap edge from this block,
    /// in acquisition order (outermost-to-innermost). Exact per-site stacks are
    /// recorded on `IRFunction.monitorUnwind`.
    public var trapUnwindMonitors: [IRReg]

    public init(
        id: IRBlockID,
        label: String,
        instructions: [IRInst] = [],
        terminator: IRTerminator = .unreachable,
        trapUnwindMonitors: [IRReg] = []
    ) {
        self.id = id
        self.label = label
        self.instructions = instructions
        self.terminator = terminator
        self.trapUnwindMonitors = trapUnwindMonitors
    }
}

public struct IRFunction: Equatable, Sendable {
    public let id: IRFuncID
    public let name: String
    public let displayName: String
    public let params: [IRParam]
    public let returnType: IRTypeDescriptor
    public let returnIRType: IRType
    public let effects: IREffectSet
    public let annotations: IRAnnotations
    public let captureCount: Int
    public let captures: [IRCaptureSignature]
    public let isSynchronizedMethod: Bool
    public let isIsolatedObjectMethod: Bool
    public let isComptimeOnly: Bool
    public var paramRegs: [IRReg]
    public var locals: [IRLocal]
    public var blocks: [IRBasicBlock]
    public var monitorUnwind: IRMonitorUnwindContract

    public var isPure: Bool { effects.isPure }

    public var signature: IRFunctionSignature {
        IRFunctionSignature(
            params: params.map(\.irType),
            paramIsTake: params.map { $0.passMode == .ownedTransfer },
            returnType: returnIRType,
            effects: effects,
            captures: captures
        )
    }

    public init(
        id: IRFuncID,
        name: String,
        displayName: String? = nil,
        params: [IRParam],
        returnType: IRTypeDescriptor,
        returnIRType: IRType,
        effects: IREffectSet = .contained,
        annotations: IRAnnotations = .empty,
        captureCount: Int = 0,
        captures: [IRCaptureSignature] = [],
        isSynchronizedMethod: Bool = false,
        isIsolatedObjectMethod: Bool = false,
        isComptimeOnly: Bool = false,
        paramRegs: [IRReg] = [],
        locals: [IRLocal] = [],
        blocks: [IRBasicBlock] = [],
        monitorUnwind: IRMonitorUnwindContract? = nil
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName ?? name
        self.params = params
        self.returnType = returnType
        self.returnIRType = returnIRType
        self.effects = effects
        self.annotations = annotations
        self.captureCount = captureCount
        self.captures = captures
        self.isSynchronizedMethod = isSynchronizedMethod
        self.isIsolatedObjectMethod = isIsolatedObjectMethod
        self.isComptimeOnly = isComptimeOnly
        self.paramRegs = paramRegs
        self.locals = locals
        self.blocks = blocks
        self.monitorUnwind = monitorUnwind ?? IRMonitorUnwindContract.compute(blocks: blocks)
    }

    /// Recomputes block trap-unwind metadata and the explicit frame contract.
    public mutating func refreshMonitorUnwind() {
        let contract = IRMonitorUnwindContract.compute(blocks: blocks)
        monitorUnwind = contract
        var perBlock: [IRBlockID: [IRReg]] = [:]
        for site in contract.sites {
            var target = perBlock[site.blockID] ?? []
            for mon in site.monitors where !target.contains(mon) {
                target.append(mon)
            }
            perBlock[site.blockID] = target
        }
        for idx in blocks.indices {
            blocks[idx].trapUnwindMonitors = perBlock[blocks[idx].id] ?? []
        }
    }
}

/// Data-flow-derived ABI metadata for an entire module (deterministically computed).
public extension IRLayoutTable {
    mutating func finalizeABI(extraBufferElementTypes: [IRType] = []) throws {
        normalizeLayouts()
        classifyMissingSpecialLayouts()
        try computeNominalABI()
        applyBuiltinABI()
        applyDestructorABI()
        applyBufferLayouts(extraElementTypes: extraBufferElementTypes)
        applyGlobalABI()
    }

    mutating func normalizeLayouts() {
        for idx in objects.indices {
            objects[idx].normalizeMethods()
        }
        for idx in unions.indices {
            unions[idx].normalizeMethods()
        }
    }

    private mutating func applyGlobalABI() {
        for idx in globals.indices {
            let irType = globals[idx].irType
            let needsDrop = typeNeedsDrop(irType)
            globals[idx].needsDrop = needsDrop
            globals[idx].destructor = needsDrop ? destructorRecord(for: irType) : .none
            globals[idx].hasMovedState = true
        }
    }

    private mutating func applyDestructorABI() {
        for idx in structs.indices {
            let needs = structs[idx].needsDrop
            let deinitFn = structs[idx].deinitFunc
            let abi: IRDestructorABI
            if deinitFn != nil {
                abi = .userDeinitThenFields
            } else if needs {
                abi = .valueRecord
            } else {
                abi = .none
            }
            structs[idx].destructor = IRDestructorRecord(
                abi: abi,
                deinitFunc: deinitFn,
                dropsFieldsAfterDeinit: needs
            )
        }
        for idx in objects.indices {
            let needs = objects[idx].needsDrop
            let deinitFn = objects[idx].deinitFunc
            let abi: IRDestructorABI
            if deinitFn != nil {
                abi = .userDeinitThenFields
            } else if needs {
                abi = .valueRecord
            } else {
                abi = .none
            }
            objects[idx].destructor = IRDestructorRecord(
                abi: abi,
                deinitFunc: deinitFn,
                dropsFieldsAfterDeinit: needs
            )
        }
        for idx in unions.indices {
            let needs = unions[idx].needsDrop
            let deinitFn = unions[idx].deinitFunc
            let abi: IRDestructorABI = (needs && deinitFn != nil) ? .synthesizedUnionDrop : (needs ? .valueRecord : .none)
            unions[idx].destructor = IRDestructorRecord(
                abi: abi,
                deinitFunc: deinitFn,
                dropsFieldsAfterDeinit: needs
            )
        }
    }

    private mutating func applyBuiltinABI() {
        builtinLayouts = [
            IRBuiltinLayout(kind: .string, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .stringValue, needsDrop: false, destructorABI: .none),
            IRBuiltinLayout(kind: .buffer, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .bufferStorage, needsDrop: true, destructorABI: .bufferElements),
            IRBuiltinLayout(kind: .moveRoot, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .sharedHandle, needsDrop: false, destructorABI: .none),
            IRBuiltinLayout(kind: .channelHandle, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .sharedHandle, needsDrop: true, destructorABI: .channelHandle),
            IRBuiltinLayout(kind: .pipeControlHandle, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .sharedHandle, needsDrop: true, destructorABI: .pipeControlHandle),
            IRBuiltinLayout(kind: .pendingHandle, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .sharedHandle, needsDrop: true, destructorABI: .pendingHandle),
            IRBuiltinLayout(kind: .closure, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .closureEnv, needsDrop: true, destructorABI: .closureCaptures),
            IRBuiltinLayout(kind: .captureCell, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .captureCell, needsDrop: false, destructorABI: .captureCell),
            IRBuiltinLayout(kind: .invocation, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .heapBox, needsDrop: true, destructorABI: .invocationPayload),
            IRBuiltinLayout(kind: .threadHandle, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .sharedHandle, needsDrop: true, destructorABI: .threadHandle),
            IRBuiltinLayout(kind: .ref, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .reference, needsDrop: false, destructorABI: .none),
            IRBuiltinLayout(kind: .invocationInfo, size: IRABI.pointerSize, alignment: IRABI.pointerAlignment, representation: .value, needsDrop: false, destructorABI: .none),
        ]
    }

    private mutating func applyBufferLayouts(extraElementTypes: [IRType]) {
        var elementTypes = Set<IRType>(bufferLayouts.map(\.elementType))
        collectBufferElementTypes(in: self, into: &elementTypes)
        var visited = Set<IRType>()
        for type in extraElementTypes {
            collectBufferElementTypes(in: type, into: &elementTypes, visited: &visited)
        }
        bufferLayouts = elementTypes
            .map { elementType in
                makeBufferLayout(for: elementType)
            }
            .sorted { lhs, rhs in
                let lKey = lhs.elementType.mangledName(in: self)
                let rKey = rhs.elementType.mangledName(in: self)
                if lKey != rKey { return lKey < rKey }
                return lhs.elementType.displayName(in: self) < rhs.elementType.displayName(in: self)
            }
    }

    private func makeBufferLayout(for elementType: IRType) -> IRBufferLayout {
        let (size, alignment) = layoutSizeAndAlignment(of: elementType)
        let needsDrop = typeNeedsDrop(elementType)
        let destructor = needsDrop ? destructorRecord(for: elementType) : .none
        return IRBufferLayout(
            elementType: elementType,
            elementSize: size,
            elementAlignment: alignment,
            elementNeedsDrop: needsDrop,
            elementDestructor: destructor,
            skipsUninitializedSlots: true,
            dropStrategy: needsDrop ? .traverseElements : .none
        )
    }

    /// Resolves the stored per-element buffer storage/drop contract, computing it
    /// from layout metadata if the table was not finalized for this element type.
    func bufferLayout(for elementType: IRType) -> IRBufferLayout? {
        if let stored = bufferLayouts.first(where: { $0.elementType == elementType }) {
            return stored
        }
        return makeBufferLayout(for: elementType)
    }

    private func collectBufferElementTypes(in table: IRLayoutTable, into types: inout Set<IRType>) {
        var visited = Set<IRType>()
        for st in table.structs {
            for field in st.fields {
                collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
            }
        }
        for obj in table.objects {
            for field in obj.fields {
                collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
            }
        }
        for union in table.unions {
            for variant in union.variants {
                for field in variant.fields {
                    collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
                }
            }
        }
        for global in table.globals {
            collectBufferElementTypes(in: global.irType, into: &types, visited: &visited)
        }
        for builtin in table.bufferLayouts {
            collectBufferElementTypes(in: builtin.elementType, into: &types, visited: &visited)
        }
    }

    private func collectBufferElementTypes(
        in type: IRType,
        into types: inout Set<IRType>,
        visited: inout Set<IRType>
    ) {
        guard visited.insert(type).inserted else { return }
        switch type {
        case .buffer(let elementType), .moveRoot(let elementType):
            types.insert(elementType)
            collectBufferElementTypes(in: elementType, into: &types, visited: &visited)
        case .channelHandle(let elementType), .pointer(_, let elementType),
             .ref(let elementType), .captureCell(let elementType):
            collectBufferElementTypes(in: elementType, into: &types, visited: &visited)
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
            for param in sig.params {
                collectBufferElementTypes(in: param, into: &types, visited: &visited)
            }
            collectBufferElementTypes(in: sig.returnType, into: &types, visited: &visited)
            for capture in sig.captures {
                collectBufferElementTypes(in: capture.type, into: &types, visited: &visited)
            }
        case .structType(let sid):
            if structs.indices.contains(sid) {
                for field in structs[sid].fields {
                    collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
                }
            }
        case .objectType(let oid), .syncObjectType(let oid):
            if objects.indices.contains(oid) {
                for field in objects[oid].fields {
                    collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
                }
            }
        case .unionType(let uid):
            if unions.indices.contains(uid) {
                for variant in unions[uid].variants {
                    for field in variant.fields {
                        collectBufferElementTypes(in: field.irType, into: &types, visited: &visited)
                    }
                }
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
            break
        }
    }

    private mutating func computeNominalABI() throws {
        var state: [String: Int] = [:] // 1 visiting, 2 done
        var memo: [String: (size: Int, alignment: Int)] = [:]
        var localStructs = structs
        var localObjects = objects
        var localUnions = unions

        func layoutType(_ type: IRType, path: [String]) throws -> (size: Int, alignment: Int) {
            switch type {
            case .int8, .uint8, .bool:
                return (1, 1)
            case .int16, .uint16:
                return (2, 2)
            case .int32, .uint32, .float32:
                return (4, 4)
            case .int64, .uint64, .float64:
                return (8, 8)
            case .void:
                return (0, 1)
            case .string, .pointer, .ref, .captureCell, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .invocation, .threadHandle, .invocationInfo:
                return (IRABI.pointerSize, IRABI.pointerAlignment)
            case .erasedClosure:
                return (IRABI.pointerSize * 2, IRABI.pointerAlignment)
            case .buffer, .moveRoot:
                return (IRABI.pointerSize, IRABI.pointerAlignment)
            case .reflectDescriptor:
                return (IRABI.pointerSize, IRABI.pointerAlignment)
            case .structType(let sid):
                guard localStructs.indices.contains(sid) else { return (0, 1) }
                let key = "struct#\(sid)"
                guard let result = try computeNominal(key: key, path: path) else { return (0, 1) }
                return result
            case .objectType(let oid):
                guard localObjects.indices.contains(oid) else { return (0, 1) }
                if localObjects[oid].isSynchronized {
                    return (IRABI.pointerSize, IRABI.pointerAlignment)
                }
                let key = "object#\(oid)"
                guard let result = try computeNominal(key: key, path: path) else { return (0, 1) }
                return result
            case .syncObjectType(let oid):
                guard localObjects.indices.contains(oid) else { return (0, 1) }
                return (IRABI.pointerSize, IRABI.pointerAlignment)
            case .unionType(let uid):
                guard localUnions.indices.contains(uid) else { return (0, 1) }
                let key = "union#\(uid)"
                guard let result = try computeNominal(key: key, path: path) else { return (0, 1) }
                return result
            }
        }

        func computeNominal(key: String, path: [String]) throws -> (size: Int, alignment: Int)? {
            if let done = memo[key] { return done }
            if state[key] == 1 {
                // Value-recursive layouts are rejected by `IRVerifier`; keep ABI
                // computation deterministic and terminating here so lowering/type
                // checking can still report source-level diagnostics first.
                return (0, 1)
            }
            state[key] = 1
            let nextPath = path + [key]
            if key.hasPrefix("struct#"), let sid = Int(key.dropFirst("struct#".count)), localStructs.indices.contains(sid) {
                var offset = 0
                var maxAlign = 1
                var updated = localStructs[sid]
                for idx in updated.fields.indices {
                    let field = updated.fields[idx]
                    let layout = try layoutType(field.irType, path: nextPath)
                    let align = max(1, layout.alignment)
                    offset = IRABI.alignUp(offset, to: align)
                    updated.fields[idx].offset = offset
                    updated.fields[idx].size = layout.size
                    updated.fields[idx].alignment = align
                    offset += layout.size
                    maxAlign = max(maxAlign, align)
                }
                let size = IRABI.alignUp(offset, to: maxAlign)
                updated.size = size
                updated.alignment = maxAlign
                updated.representation = .value
                localStructs[sid] = updated
                let result = (size, maxAlign)
                memo[key] = result
                state[key] = 2
                return result
            }
            if key.hasPrefix("object#"), let oid = Int(key.dropFirst("object#".count)), localObjects.indices.contains(oid) {
                var offset = 0
                var maxAlign = 1
                var updated = localObjects[oid]
                for idx in updated.fields.indices {
                    let field = updated.fields[idx]
                    let layout = try layoutType(field.irType, path: nextPath)
                    let align = max(1, layout.alignment)
                    offset = IRABI.alignUp(offset, to: align)
                    updated.fields[idx].offset = offset
                    updated.fields[idx].size = layout.size
                    updated.fields[idx].alignment = align
                    offset += layout.size
                    maxAlign = max(maxAlign, align)
                }
                let size = IRABI.alignUp(offset, to: maxAlign)
                updated.size = size
                updated.alignment = maxAlign
                updated.representation = updated.isIsolated ? .regionHeap : .value
                localObjects[oid] = updated
                let result = (size, maxAlign)
                memo[key] = result
                state[key] = 2
                return result
            }
            if key.hasPrefix("union#"), let uid = Int(key.dropFirst("union#".count)), localUnions.indices.contains(uid) {
                var updated = localUnions[uid]
                let tagWidth = IRABI.unionTagWidth
                let tagEncoding = IRABI.unionTagEncoding
                let tagAlign = tagEncoding.byteAlignment
                var maxVariantAlign = 1
                var variantMeasured: [(size: Int, fields: [IRStructFieldLayout])] = []
                for variant in updated.variants {
                    var off = 0
                    var align = 1
                    var fields = variant.fields
                    for idx in fields.indices {
                        let field = fields[idx]
                        let layout = try layoutType(field.irType, path: nextPath)
                        let fieldAlign = max(1, layout.alignment)
                        off = IRABI.alignUp(off, to: fieldAlign)
                        fields[idx].offset = off
                        fields[idx].size = layout.size
                        fields[idx].alignment = fieldAlign
                        off += layout.size
                        align = max(align, fieldAlign)
                    }
                    let payloadSize = IRABI.alignUp(off, to: align)
                    maxVariantAlign = max(maxVariantAlign, align)
                    variantMeasured.append((payloadSize, fields))
                }
                let totalAlign = max(tagAlign, maxVariantAlign)
                let payloadOffset = IRABI.alignUp(tagWidth, to: totalAlign)
                let maxPayload = variantMeasured.map(\.size).max() ?? 0
                let totalSize = IRABI.alignUp(payloadOffset + maxPayload, to: totalAlign)
                for idx in updated.variants.indices {
                    updated.variants[idx].fields = variantMeasured[idx].fields
                    updated.variants[idx].payloadSize = variantMeasured[idx].size
                    updated.variants[idx].payloadOffset = payloadOffset
                    updated.variants[idx].payloadAlignment = maxVariantAlign
                }
                updated.tagWidth = tagWidth
                updated.tagEncoding = tagEncoding
                updated.payloadOffset = payloadOffset
                updated.size = totalSize
                updated.alignment = totalAlign
                updated.representation = .value
                localUnions[uid] = updated
                let result = (totalSize, totalAlign)
                memo[key] = result
                state[key] = 2
                return result
            }
            state[key] = 2
            return nil
        }

        for sid in localStructs.indices {
            _ = try computeNominal(key: "struct#\(sid)", path: [])
        }
        for oid in localObjects.indices {
            _ = try computeNominal(key: "object#\(oid)", path: [])
        }
        for uid in localUnions.indices {
            _ = try computeNominal(key: "union#\(uid)", path: [])
        }
        structs = localStructs
        objects = localObjects
        unions = localUnions
    }

    func layoutSizeAndAlignment(of irType: IRType) -> (size: Int, alignment: Int) {
        switch irType {
        case .int8, .uint8, .bool: return (1, 1)
        case .int16, .uint16: return (2, 2)
        case .int32, .uint32, .float32: return (4, 4)
        case .int64, .uint64, .float64: return (8, 8)
        case .void: return (0, 1)
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return (0, 1) }
            return (structs[sid].size, structs[sid].alignment)
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return (0, 1) }
            if objects[oid].isSynchronized { return (IRABI.pointerSize, IRABI.pointerAlignment) }
            return (objects[oid].size, objects[oid].alignment)
        case .syncObjectType:
            return (IRABI.pointerSize, IRABI.pointerAlignment)
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return (0, 1) }
            return (unions[uid].size, unions[uid].alignment)
        case .erasedClosure:
            return (IRABI.pointerSize * 2, IRABI.pointerAlignment)
        case .buffer, .moveRoot, .pointer, .function, .invocation, .threadHandle,
             .channelHandle, .pipeControlHandle, .pendingHandle, .ref, .captureCell, .reflectDescriptor, .invocationInfo, .string:
            return (IRABI.pointerSize, IRABI.pointerAlignment)
        }
    }

    /// Unified drop metadata for any IR type (used by `dropValue`/`dropIfLive`).
    func dropRecord(for irType: IRType) -> IRDropRecord {
        let needsDrop = typeNeedsDrop(irType)
        let destructor = needsDrop ? destructorRecord(for: irType) : .none
        let resolvedBufferLayout: IRBufferLayout?
        if case .buffer(let elementType) = irType {
            resolvedBufferLayout = bufferLayout(for: elementType)
        } else {
            resolvedBufferLayout = nil
        }
        return IRDropRecord(
            type: irType,
            needsDrop: needsDrop,
            destructor: destructor,
            representation: representation(for: irType),
            bufferLayout: resolvedBufferLayout
        )
    }

    func destructorRecord(for irType: IRType) -> IRDestructorRecord {
        switch irType {
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return .none }
            return structs[sid].destructor
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return .none }
            return objects[oid].destructor
        case .syncObjectType:
            return .none
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return .none }
            return unions[uid].destructor
        case .pointer(.single, _):
            return IRDestructorRecord(abi: .pointerBox, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .buffer:
            return IRDestructorRecord(abi: .bufferElements, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .moveRoot:
            return .none
        case .erasedClosure:
            return IRDestructorRecord(abi: .closureCaptures, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .captureCell:
            return IRDestructorRecord(abi: .captureCell, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .channelHandle:
            return IRDestructorRecord(abi: .channelHandle, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .pipeControlHandle:
            return IRDestructorRecord(abi: .pipeControlHandle, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .pendingHandle:
            return IRDestructorRecord(abi: .pendingHandle, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .invocation:
            return IRDestructorRecord(abi: .invocationPayload, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .threadHandle:
            return IRDestructorRecord(abi: .threadHandle, deinitFunc: nil, dropsFieldsAfterDeinit: false)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .pointer, .function, .reflectDescriptor, .invocationInfo, .ref:
            return .none
        }
    }

    func representation(for irType: IRType) -> IRStorageRepresentation {
        switch irType {
        case .structType(let sid):
            return structs.indices.contains(sid) ? structs[sid].representation : .value
        case .objectType(let oid):
            return objects.indices.contains(oid) ? objects[oid].representation : .value
        case .unionType(let uid):
            return unions.indices.contains(uid) ? unions[uid].representation : .value
        case .syncObjectType:
            return .sharedHandle
        case .buffer: return .bufferStorage
        case .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .threadHandle: return .sharedHandle
        case .erasedClosure: return .closureEnv
        case .function: return .value
        case .captureCell: return .captureCell
        case .invocation: return .heapBox
        case .pointer(.single, _): return .heapBox
        case .pointer(.multiple(true), _): return .regionHeap
        case .pointer: return .reference
        case .ref: return .reference
        case .string: return .stringValue
        case .invocationInfo: return .value
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .reflectDescriptor:
            return .value
        }
    }

    func builtinLayout(for kind: IRBuiltinLayoutKind) -> IRBuiltinLayout? {
        builtinLayouts.first(where: { $0.kind == kind })
    }

    func layoutRecord(for irType: IRType) -> IRBuiltinLayout? {
        switch irType {
        case .string: return builtinLayout(for: .string)
        case .buffer: return builtinLayout(for: .buffer)
        case .moveRoot: return builtinLayout(for: .moveRoot)
        case .channelHandle: return builtinLayout(for: .channelHandle)
        case .pipeControlHandle: return builtinLayout(for: .pipeControlHandle)
        case .pendingHandle: return builtinLayout(for: .pendingHandle)
        case .erasedClosure: return builtinLayout(for: .closure)
        case .captureCell: return builtinLayout(for: .captureCell)
        case .invocation: return builtinLayout(for: .invocation)
        case .threadHandle: return builtinLayout(for: .threadHandle)
        case .ref: return builtinLayout(for: .ref)
        case .invocationInfo: return builtinLayout(for: .invocationInfo)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .pointer, .function, .reflectDescriptor:
            return nil
        }
    }
}

public struct IRLayoutTable: Equatable, Sendable {
    public var structs: [IRStructLayout] = []
    public var objects: [IRObjectLayout] = []
    public var unions: [IRUnionLayout] = []
    public var globals: [IRGlobal] = []
    public var globalInitOrder: [IRGlobalID] = []
    public var builtinLayouts: [IRBuiltinLayout] = []
    /// Deterministic per-element-type buffer storage/drop contracts.
    public var bufferLayouts: [IRBufferLayout] = []

    public var structIDByName: [String: IRTypeID] = [:]
    public var objectIDByName: [String: IRTypeID] = [:]
    public var unionIDByName: [String: IRTypeID] = [:]
    public var globalIDByName: [String: IRGlobalID] = [:]

    public init() {}

    private enum NominalKind {
        case structType(IRTypeID)
        case objectType(IRTypeID)
        case unionType(IRTypeID)
    }

    /// Nominal IDs in the `*IDByName` tables are array indices into the matching layout array.
    private func resolveNominal(_ lilaType: LilaType) -> NominalKind? {
        let name: String
        switch lilaType {
        case .custom(let n):
            name = n
        case .generic, .tuple:
            name = lilaType.mangledName
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure,
             .invocation, .threadHandle, .constant, .reflectDescriptor,
             .localComposite, .inferred:
            return nil
        }
        if let sid = structIDByName[name] { return .structType(sid) }
        if let oid = objectIDByName[name] { return .objectType(oid) }
        if let uid = unionIDByName[name] { return .unionType(uid) }
        return nil
    }

    public func typeNeedsDrop(_ lilaType: LilaType) -> Bool {
        switch lilaType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .constant, .inferred:
            return false
        case .function:
            return false
        case .erasedClosure:
            return true
        case .channelHandle, .pipeControlHandle, .pendingHandle:
            return true
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle:
            return true
        case .buffer(let elem):
            return typeNeedsDrop(elem)
        case .moveRoot:
            return false
        case .tuple(let elements):
            return elements.contains(where: typeNeedsDrop)
        case .custom, .generic:
            switch resolveNominal(lilaType) {
            case .structType(let sid):
                guard structs.indices.contains(sid) else { return false }
                return structs[sid].needsDrop
            case .objectType(let oid):
                guard objects.indices.contains(oid) else { return false }
                return objects[oid].needsDrop
            case .unionType(let uid):
                guard unions.indices.contains(uid) else { return false }
                return unions[uid].needsDrop
            case nil: return false
            }
        case .selfType, .associated:
            return false
        case .localComposite(let inner):
            return typeNeedsDrop(inner)
        }
    }

    /// Exact-type drop query used by backends that operate on `IRType` directly.
    public func typeNeedsDrop(_ irType: IRType) -> Bool {
        var visited = Set<IRType>()
        return typeNeedsDrop(irType, visited: &visited)
    }

    private func typeNeedsDrop(_ irType: IRType, visited: inout Set<IRType>) -> Bool {
        guard visited.insert(irType).inserted else { return false }
        switch irType {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo,
             .ref, .captureCell, .syncObjectType, .function:
            return false
        case .erasedClosure, .channelHandle, .pipeControlHandle, .pendingHandle, .invocation, .threadHandle:
            return true
        case .pointer(let kind, _):
            return kind.isSingle
        case .buffer(let elem):
            return typeNeedsDrop(elem, visited: &visited)
        case .moveRoot:
            return false
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return false }
            return structs[sid].needsDrop
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return objects[oid].needsDrop
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return false }
            return unions[uid].needsDrop
        }
    }

    /// True when `irType` transitively contains a cyclic `link T` pointer
    /// (`multiple mut ptr T`), directly or through nominal fields/variants.
    public func containsLinkPointer(_ irType: IRType) -> Bool {
        var visited = Set<IRType>()
        return containsLinkPointer(irType, visited: &visited)
    }

    private func containsLinkPointer(_ irType: IRType, visited: inout Set<IRType>) -> Bool {
        guard visited.insert(irType).inserted else { return false }
        switch irType {
        case .pointer(let kind, let inner):
            if kind.isLink { return true }
            return containsLinkPointer(inner, visited: &visited)
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .ref(let elem), .captureCell(let elem):
            return containsLinkPointer(elem, visited: &visited)
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return false }
            return structs[sid].fields.contains { containsLinkPointer($0.irType, visited: &visited) }
        case .objectType(let oid), .syncObjectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return objects[oid].fields.contains { containsLinkPointer($0.irType, visited: &visited) }
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return false }
            return unions[uid].variants.contains { variant in
                variant.fields.contains { containsLinkPointer($0.irType, visited: &visited) }
            }
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
            return sig.params.contains { containsLinkPointer($0, visited: &visited) }
                || containsLinkPointer(sig.returnType, visited: &visited)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    /// Heap-pointer kind helper (`link T` == `multiple mut ptr T`).
    public func containsLinkPointer(_ lilaType: LilaType) -> Bool {
        switch lilaType {
        case .pointer(let kind, let inner):
            if kind.isLink { return true }
            return containsLinkPointer(inner)
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .localComposite(let elem):
            return containsLinkPointer(elem)
        case .tuple(let elements):
            return elements.contains(where: containsLinkPointer)
        case .function(let params, let returnType, _), .erasedClosure(let params, let returnType, _):
            return params.contains { containsLinkPointer($0.type) } || containsLinkPointer(returnType)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return containsLinkPointer(returnType)
        case .associated(let base, _):
            return containsLinkPointer(base)
        case .custom, .generic:
            if case .generic(_, let args) = lilaType, args.contains(where: containsLinkPointer) {
                return true
            }
            if let resolved = resolveNominal(lilaType) {
                switch resolved {
                case .structType(let sid):
                    return structs.indices.contains(sid) && structs[sid].fields.contains { containsLinkPointer($0.irType) }
                case .objectType(let oid):
                    return objects.indices.contains(oid) && objects[oid].fields.contains { containsLinkPointer($0.irType) }
                case .unionType(let uid):
                    return unions.indices.contains(uid) && unions[uid].variants.contains { variant in
                        variant.fields.contains { containsLinkPointer($0.irType) }
                    }
                }
            }
            return false
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    public func requiresReferencePass(_ lilaType: LilaType) -> Bool {
        containsLinkPointer(lilaType)
    }

    /// Exact-type version of `isBorrowedValueType(_ lilaType:)`.
    public func isBorrowedValueType(_ irType: IRType) -> Bool {
        if irTypeContainsSyncPointer(irType) {
            return false
        }
        switch irType {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .erasedClosure, .reflectDescriptor, .invocationInfo,
             .pointer, .invocation, .threadHandle, .channelHandle, .pipeControlHandle, .pendingHandle,
             .ref, .captureCell:
            return false
        case .string, .buffer:
            return true
        case .moveRoot:
            return false
        case .structType, .unionType:
            return true
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return !objects[oid].isSynchronized
        case .syncObjectType:
            return false
        }
    }

    public func irTypeContainsSyncPointer(_ irType: IRType) -> Bool {
        var visited = Set<IRType>()
        return irTypeContainsSyncPointer(irType, visited: &visited)
    }

    private func irTypeContainsSyncPointer(_ irType: IRType, visited: inout Set<IRType>) -> Bool {
        guard visited.insert(irType).inserted else { return false }
        switch irType {
        case .syncObjectType:
            return true
        case .pointer(let kind, let inner):
            return kind.isSync || irTypeContainsSyncPointer(inner, visited: &visited)
        case .buffer(let elem), .moveRoot(let elem), .ref(let elem), .captureCell(let elem):
            return irTypeContainsSyncPointer(elem, visited: &visited)
        case .channelHandle:
            return false
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return false }
            return structs[sid].fields.contains { irTypeContainsSyncPointer($0.irType, visited: &visited) }
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return objects[oid].fields.contains { irTypeContainsSyncPointer($0.irType, visited: &visited) }
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return false }
            return unions[uid].variants.contains { variant in
                variant.fields.contains { irTypeContainsSyncPointer($0.irType, visited: &visited) }
            }
        case .function, .erasedClosure, .invocation, .threadHandle:
            return false
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    /// Structural Copyable approximation used by lowering for receiver passing and ABI decisions.
    public func irTypeIsCopyable(_ irType: IRType) -> Bool {
        var visited = Set<IRType>()
        return irTypeIsCopyable(irType, visited: &visited)
    }

    private func irTypeIsCopyable(_ irType: IRType, visited: inout Set<IRType>) -> Bool {
        guard visited.insert(irType).inserted else { return true }
        switch irType {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .function, .reflectDescriptor, .invocationInfo:
            return true
        case .syncObjectType:
            return true
        case .pointer(let kind, _):
            switch kind {
            case .single, .local(isMutable: true):
                return false
            case .local(isMutable: false), .multiple, .sync:
                return true
            }
        case .buffer(let elem):
            return irTypeIsCopyable(elem, visited: &visited)
        case .moveRoot:
            return true
        case .erasedClosure, .invocation, .threadHandle, .channelHandle, .pipeControlHandle, .pendingHandle,
             .ref, .captureCell:
            return false
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return false }
            let layout = structs[sid]
            if layout.deinitFunc != nil { return false }
            return layout.fields.allSatisfy { irTypeIsCopyable($0.irType, visited: &visited) }
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            let layout = objects[oid]
            if layout.isIsolated || layout.deinitFunc != nil { return false }
            return layout.fields.allSatisfy { irTypeIsCopyable($0.irType, visited: &visited) }
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return false }
            return unions[uid].variants.allSatisfy { variant in
                variant.fields.allSatisfy { irTypeIsCopyable($0.irType, visited: &visited) }
            }
        }
    }

    private func lilaTypeContainsSyncPtr(_ type: LilaType) -> Bool {
        var visited = Set<LilaType>()
        return lilaTypeContainsSyncPtr(type, visited: &visited)
    }

    private func lilaTypeContainsSyncPtr(_ type: LilaType, visited: inout Set<LilaType>) -> Bool {
        guard visited.insert(type).inserted else { return false }
        switch type {
        case .pointer(let kind, let inner):
            return kind.isSync || lilaTypeContainsSyncPtr(inner, visited: &visited)
        case .buffer(let elem), .moveRoot(let elem), .localComposite(let elem):
            return lilaTypeContainsSyncPtr(elem, visited: &visited)
        case .tuple(let elements):
            return elements.contains { lilaTypeContainsSyncPtr($0, visited: &visited) }
        case .custom, .generic:
            switch resolveNominal(type) {
            case .structType(let sid):
                return irTypeContainsSyncPointer(.structType(sid))
            case .objectType(let oid):
                return irTypeContainsSyncPointer(.objectType(oid))
            case .unionType(let uid):
                return irTypeContainsSyncPointer(.unionType(uid))
            case nil:
                if case .generic(_, let args) = type {
                    return args.contains { lilaTypeContainsSyncPtr($0, visited: &visited) }
                }
                return false
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .function, .erasedClosure,
             .invocation, .threadHandle, .constant, .channelHandle, .pipeControlHandle, .pendingHandle,
             .reflectDescriptor, .inferred:
            return false
        }
    }

    private static func lilaTypeContainsLocal(_ type: LilaType) -> Bool {
        switch type {
        case .localComposite:
            return true
        case .pointer(let kind, let inner):
            return kind.isLocal || lilaTypeContainsLocal(inner)
        case .buffer(let inner), .moveRoot(let inner), .channelHandle(let inner):
            return lilaTypeContainsLocal(inner)
        case .tuple(let elements):
            return elements.contains(where: lilaTypeContainsLocal)
        case .generic(_, let args):
            return args.contains(where: lilaTypeContainsLocal)
        case .function(let params, let returnType, _), .erasedClosure(let params, let returnType, _):
            return params.contains { lilaTypeContainsLocal($0.type) } || lilaTypeContainsLocal(returnType)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return lilaTypeContainsLocal(returnType)
        case .associated(let base, _):
            return lilaTypeContainsLocal(base)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    public func isBorrowedValueType(_ lilaType: LilaType) -> Bool {
        if lilaTypeContainsSyncPtr(lilaType) {
            return false
        }
        if !lilaType.isPointer
            && !Self.lilaTypeContainsLocal(lilaType)
            && containsLinkPointer(lilaType) {
            return false
        }
        switch lilaType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .erasedClosure, .reflectDescriptor, .constant, .inferred,
             .pointer, .invocation, .threadHandle, .channelHandle, .pipeControlHandle, .pendingHandle:
            return false
        case .string, .buffer, .tuple:
            return true
        case .moveRoot:
            return false
        case .custom, .generic:
            switch resolveNominal(lilaType) {
            case .objectType(let oid):
                return objects.indices.contains(oid) && !objects[oid].isSynchronized
            case .structType, .unionType:
                return true
            case nil:
                if case .generic = lilaType { return true }
                return false
            }
        case .selfType, .associated:
            return true
        case .localComposite(let inner):
            return isBorrowedValueType(inner)
        }
    }

    public func paramPassMode(
        for lilaType: LilaType,
        isTake: Bool = false,
        isMutable: Bool = false
    ) -> IRParamPassMode {
        if case .pointer(let kind, _) = lilaType {
            switch kind {
            case .local(false): return .borrowReadOnly
            case .local(true): return .borrowMutable
            case .single: return isTake ? .ownedTransfer : .borrowReadOnly
            case .multiple, .sync: return .sharedPointer
            }
        }
        if case .pipeControlHandle = lilaType {
            return .sharedPointer
        }
        if case .pendingHandle = lilaType {
            return .sharedPointer
        }
        if isTake {
            return .ownedTransfer
        }
        if isMutable {
            return .borrowMutable
        }
        return isBorrowedValueType(lilaType) ? .borrowReadOnly : .byValue
    }

    public func paramPassMode(for param: LilaParam) -> IRParamPassMode {
        paramPassMode(for: param.type, isTake: param.isTake, isMutable: param.isMutable)
    }

    public func lowerType(_ lilaType: LilaType) throws -> IRType {
        switch lilaType {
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
        case .custom, .generic:
            switch resolveNominal(lilaType) {
            case .structType(let sid): return .structType(sid)
            case .objectType(let oid):
                return objects[oid].isSynchronized ? .syncObjectType(oid) : .objectType(oid)
            case .unionType(let uid): return .unionType(uid)
            case nil:
                throw IRTypeLoweringError.unknownNominalType(lilaType.descriptionName)
            }
        case .tuple:
            switch resolveNominal(lilaType) {
            case .structType(let sid): return .structType(sid)
            case .objectType, .unionType:
                throw IRTypeLoweringError.unsupportedType("tuple type '\(lilaType.descriptionName)' resolved to a non-struct nominal layout")
            case nil:
                throw IRTypeLoweringError.unknownNominalType(lilaType.descriptionName)
            }
        case .buffer(let elem):
            return .buffer(try lowerType(elem))
        case .moveRoot(let elem):
            return .moveRoot(try lowerType(elem))
        case .channelHandle(let elem):
            return .channelHandle(try lowerType(elem))
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let kind, let pointee):
            if kind.isSync {
                return try lowerType(pointee)
            }
            return .pointer(IRPointerKind(kind), try lowerType(pointee))
        case .function(let params, let returnType, let effects):
            let sig = IRFunctionSignature(
                params: try params.map { try lowerType($0.type) },
                paramIsTake: params.map(\.isTake),
                returnType: try lowerType(returnType),
                effects: IREffectSet(effects),
                captures: []
            )
            return .function(sig)
        case .erasedClosure(let params, let returnType, let effects):
            let sig = IRFunctionSignature(
                params: try params.map { try lowerType($0.type) },
                paramIsTake: params.map(\.isTake),
                returnType: try lowerType(returnType),
                effects: IREffectSet(effects),
                captures: []
            )
            return .erasedClosure(sig)
        case .invocation(let returnType, let effects):
            let sig = IRFunctionSignature(
                params: [],
                returnType: try lowerType(returnType),
                effects: IREffectSet(effects),
                captures: []
            )
            return .invocation(sig)
        case .threadHandle(let returnType):
            let sig = IRFunctionSignature(
                params: [],
                returnType: try lowerType(returnType),
                effects: .unannotatedDefault,
                captures: []
            )
            return .threadHandle(sig)
        case .reflectDescriptor(let r):
            return .reflectDescriptor(IRReflectType(r))
        case .localComposite(let inner):
            return try lowerType(inner)
        case .selfType, .associated, .constant, .inferred:
            throw IRTypeLoweringError.unsupportedType(lilaType.descriptionName)
        }
    }
}

public extension IRTypeDescriptor {
    /// Best-effort primitive lowering used only by convenience initializers.
    var primitiveIRType: IRType? {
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
        case .bool: return .bool
        case .void: return .void
        case .reflectDescriptor(let r): return .reflectDescriptor(r)
        case .buffer(let e): return e.primitiveIRType.map { .buffer($0) }
        case .channelHandle(let e): return e.primitiveIRType.map { .channelHandle($0) }
        case .pipeControlHandle: return .pipeControlHandle
        case .pendingHandle: return .pendingHandle
        case .pointer(let k, let p): return p.primitiveIRType.map { .pointer(k, $0) }
        case .localComposite(let inner): return inner.primitiveIRType
        default: return nil
        }
    }
}

/// Source-span metadata parallel to each basic block's instructions and terminator.
/// Kept outside `IRInst`/`BytecodeOp` case shapes so IR value equality stays structural.
public struct IRFunctionSourceSpans: Equatable, Sendable {
    public let instructionSpans: [[SourceSpan?]]
    public let terminatorSpans: [SourceSpan?]

    public init(instructionSpans: [[SourceSpan?]] = [], terminatorSpans: [SourceSpan?] = []) {
        self.instructionSpans = instructionSpans
        self.terminatorSpans = terminatorSpans
    }
}

public struct IRModule: Equatable, Sendable {
    public var layouts = IRLayoutTable()
    public var functions: [IRFunction] = []
    public var mainFuncID: IRFuncID? = nil
    public var funcIDByName: [String: IRFuncID] = [:]
    /// Parser-derived source spans parallel to lowered instructions.
    public var functionSourceSpans: [IRFuncID: IRFunctionSourceSpans] = [:]

    /// Compiler-side source spans do not participate in structural IR equality.
    public static func == (lhs: IRModule, rhs: IRModule) -> Bool {
        lhs.layouts == rhs.layouts
            && lhs.functions == rhs.functions
            && lhs.mainFuncID == rhs.mainFuncID
            && lhs.funcIDByName == rhs.funcIDByName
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

    public var builtinLayouts: [IRBuiltinLayout] {
        get { layouts.builtinLayouts }
        set { layouts.builtinLayouts = newValue }
    }

    public var bufferLayouts: [IRBufferLayout] {
        get { layouts.bufferLayouts }
        set { layouts.bufferLayouts = newValue }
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

    public func typeNeedsDrop(_ lilaType: LilaType) -> Bool {
        layouts.typeNeedsDrop(lilaType)
    }

    public func typeNeedsDrop(_ irType: IRType) -> Bool {
        layouts.typeNeedsDrop(irType)
    }

    public func isBorrowedValueType(_ lilaType: LilaType) -> Bool {
        layouts.isBorrowedValueType(lilaType)
    }

    public func isBorrowedValueType(_ irType: IRType) -> Bool {
        layouts.isBorrowedValueType(irType)
    }

    public func containsLinkPointer(_ lilaType: LilaType) -> Bool {
        layouts.containsLinkPointer(lilaType)
    }

    public func containsLinkPointer(_ irType: IRType) -> Bool {
        layouts.containsLinkPointer(irType)
    }

    public func requiresReferencePass(_ lilaType: LilaType) -> Bool {
        layouts.requiresReferencePass(lilaType)
    }

    public func paramPassMode(for param: LilaParam) -> IRParamPassMode {
        layouts.paramPassMode(for: param)
    }

    public func paramPassMode(
        for lilaType: LilaType,
        isTake: Bool = false,
        isMutable: Bool = false
    ) -> IRParamPassMode {
        layouts.paramPassMode(for: lilaType, isTake: isTake, isMutable: isMutable)
    }

    public func lowerType(_ lilaType: LilaType) throws -> IRType {
        try layouts.lowerType(lilaType)
    }

    public func dropRecord(for irType: IRType) -> IRDropRecord {
        layouts.dropRecord(for: irType)
    }

    /// Finalizes layout ABI metadata and buffer storage contracts for every IR
    /// type reachable from layouts, globals, and function bodies.
    public mutating func finalizeABI() throws {
        try layouts.finalizeABI(extraBufferElementTypes: collectBufferElementTypes())
    }

    func collectBufferElementTypes() -> [IRType] {
        var types = Set<IRType>()
        func collect(_ type: IRType) {
            switch type {
            case .buffer(let elementType):
                types.insert(elementType)
                collect(elementType)
            case .moveRoot(let elementType), .channelHandle(let elementType), .pointer(_, let elementType),
                 .ref(let elementType), .captureCell(let elementType):
                collect(elementType)
            case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
                for param in sig.params { collect(param) }
                collect(sig.returnType)
                for capture in sig.captures { collect(capture.type) }
            case .structType, .objectType, .syncObjectType, .unionType:
                break
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
                break
            }
        }
        for st in layouts.structs {
            for field in st.fields { collect(field.irType) }
        }
        for obj in layouts.objects {
            for field in obj.fields { collect(field.irType) }
        }
        for union in layouts.unions {
            for variant in union.variants {
                for field in variant.fields { collect(field.irType) }
            }
        }
        for global in layouts.globals {
            collect(global.irType)
        }
        for builtin in layouts.bufferLayouts {
            collect(builtin.elementType)
        }
        for fn in functions {
            collect(fn.returnIRType)
            for param in fn.params { collect(param.irType) }
            for capture in fn.captures { collect(capture.type) }
            for local in fn.locals { collect(local.type) }
            for block in fn.blocks {
                for inst in block.instructions {
                    switch inst {
                    case .numericConvert(_, let target, _):
                        collect(target)
                    case .dropValue(_, let drop), .dropIfLive(_, _, let drop):
                        collect(drop.type)
                    case .intrinsic(_, _, let typeArgs, _):
                        for arg in typeArgs {
                            if let ir = arg.primitiveIRType {
                                collect(ir)
                            }
                        }
                    case .loadConst, .copy, .unary, .binary,
                         .loadGlobal, .storeGlobal, .takeGlobal, .markGlobalMoved,
                         .allocCell, .loadCell, .storeCell, .makeClosure, .loadCapture,
                         .constructStruct, .constructObject, .constructSyncObject,
                         .constructUnion, .constructBuffer, .getField, .getUnionTag,
                         .getUnionField, .refLocal, .refGlobal, .refCell, .refPointer,
                         .refField, .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
                         .allocPointer, .convertPointer, .derefPointer,
                         .initMoveFlag, .markMoved, .markLive, .checkNotMoved,
                         .pushDropGuard, .pushConditionalDropGuard, .popDropGuard, .pushRegion, .popRegion,
                         .callDirect, .callIndirect, .lockMonitor, .unlockMonitor,
                         .createInvocation, .compileError, .reflect, .reflectMethod:
                        break
                    }
                }
            }
        }
        return types.sorted { $0.mangledName(in: layouts) < $1.mangledName(in: layouts) }
    }
}

// MARK: - Human-Readable IR Dumper

extension IRModule {
    private func funcRefSuffix(_ label: String, _ id: IRFuncID?) -> String {
        id.map { " \(label)=fn#\($0)" } ?? ""
    }

    private func formatDestructor(_ record: IRDestructorRecord) -> String {
        guard record.abi != .none else { return "" }
        let fnPart = record.deinitFunc.map { " fn#\($0)" } ?? ""
        return " [drop=\(record.abi.rawValue)\(fnPart)]"
    }

    private func formatStructSpecial(_ layout: IRStructLayout) -> String {
        guard let kind = layout.specialKind else { return "" }
        var parts = ["special=\(kind.rawValue)"]
        if let start = layout.fieldRoles.start { parts.append("start=\(start)") }
        if let end = layout.fieldRoles.end { parts.append("end=\(end)") }
        return " [\(parts.joined(separator: ", "))]"
    }

    private func formatObjectSpecial(_ layout: IRObjectLayout) -> String {
        guard let kind = layout.specialKind else { return "" }
        let roles = layout.fieldRoles
        var parts = ["special=\(kind.rawValue)"]
        let fields: [(String, Int?)] = [
            ("storage", roles.storage), ("len", roles.length), ("cap", roles.capacity),
            ("buf", roles.buffer), ("offset", roles.offset), ("base", roles.base),
            ("byteOffset", roles.byteOffset), ("byteLength", roles.byteLength),
            ("handle", roles.handle),
        ]
        for (name, value) in fields {
            if let value { parts.append("\(name)=\(value)") }
        }
        return " [\(parts.joined(separator: ", "))]"
    }

    private func formatUnionSpecial(_ layout: IRUnionLayout) -> String {
        guard let kind = layout.specialKind else { return "" }
        let roles = layout.variantRoles
        var parts = ["special=\(kind.rawValue)"]
        let fields: [(String, Int?)] = [
            ("some", roles.some), ("none", roles.none), ("ok", roles.ok), ("err", roles.err),
            ("sent", roles.sent), ("full", roles.full), ("disconnected", roles.disconnected),
            ("value", roles.value), ("empty", roles.empty), ("closed", roles.closed),
            ("pure", roles.pure), ("contained", roles.contained),
            ("single", roles.single), ("multiple", roles.multiple), ("sync", roles.sync),
            ("isolated", roles.isolated), ("local", roles.local), ("notAPointer", roles.notAPointer),
        ]
        for (name, value) in fields {
            if let value { parts.append("\(name)=\(value)") }
        }
        if !roles.fsErrorRoles.isEmpty {
            let values = roles.fsErrorRoles.enumerated().map { idx, role in
                "\(idx):\(role?.rawValue ?? "?")"
            }.joined(separator: ",")
            parts.append("fsError=[\(values)]")
        }
        if !roles.reflectSideEffectRoles.isEmpty {
            let values = roles.reflectSideEffectRoles.enumerated().map { idx, role -> String in
                let label: String
                switch role {
                case .pure: label = "Pure"
                case .contained: label = "Contained"
                case .effect(let effect): label = effect.reflectVariantName
                case .unknown: label = "Unknown"
                }
                return "\(idx):\(label)"
            }.joined(separator: ",")
            parts.append("sideEffects=[\(values)]")
        }
        if let elem = roles.channelElementType {
            parts.append("channelElem=\(elem.descriptionName)")
        }
        return " [\(parts.joined(separator: ", "))]"
    }

    public func dump() -> String {
        var lines: [String] = []
        lines.append("=== LILA IR Module ===")

        if !structs.isEmpty {
            lines.append("")
            lines.append("-- Structs --")
            for st in structs {
                let fieldStr = st.fields.map {
                    "\($0.name)@\($0.offset): \($0.irType.displayName) [size=\($0.size), align=\($0.alignment)]"
                }.joined(separator: ", ")
                let deinitStr = funcRefSuffix("deinit", st.deinitFunc)
                let dropStr = (st.needsDrop ? " [needsDrop]" : "") + formatDestructor(st.destructor)
                let specialStr = formatStructSpecial(st)
                lines.append("struct#\(st.id) \(st.name) [size=\(st.size), align=\(st.alignment), repr=\(st.representation.rawValue)] { \(fieldStr) }\(deinitStr)\(dropStr)\(specialStr)")
            }
        }

        if !objects.isEmpty {
            lines.append("")
            lines.append("-- Objects --")
            for obj in objects {
                let kind = obj.isSynchronized ? "synchronized object" : (obj.isIsolated ? "isolated object" : "object")
                let fieldStr = obj.fields.map {
                    "\($0.isMutable ? "var" : "let") \($0.name)@\($0.offset): \($0.irType.displayName) [size=\($0.size), align=\($0.alignment)]"
                }.joined(separator: ", ")
                let initStr = funcRefSuffix("init", obj.initFunc)
                let deinitStr = funcRefSuffix("deinit", obj.deinitFunc)
                let dropStr = (obj.needsDrop ? " [needsDrop]" : "") + formatDestructor(obj.destructor)
                let methodStr = obj.methods.isEmpty ? "" : " methods=[\(obj.methods.map { "\($0.name)#\($0.methodID):fn#\($0.funcID)" }.joined(separator: ", "))]"
                let specialStr = formatObjectSpecial(obj)
                lines.append("\(kind)#\(obj.id) \(obj.name) [size=\(obj.size), align=\(obj.alignment), repr=\(obj.representation.rawValue)] { \(fieldStr) }\(initStr)\(deinitStr)\(dropStr)\(methodStr)\(specialStr)")
            }
        }

        if !unions.isEmpty {
            lines.append("")
            lines.append("-- Unions --")
            for u in unions {
                let variants = u.variants.enumerated().map { idx, v in
                    let fStr = v.fields.map { "\($0.name)@\($0.offset): \($0.irType.displayName)" }.joined(separator: ", ")
                    return fStr.isEmpty ? "#\(idx) \(v.name)@payload=\(v.payloadOffset)" : "#\(idx) \(v.name)@payload=\(v.payloadOffset)(\(fStr))"
                }.joined(separator: " | ")
                let deinitStr = funcRefSuffix("deinit", u.deinitFunc)
                let dropStr = (u.needsDrop ? " [needsDrop]" : "") + formatDestructor(u.destructor)
                let methodStr = u.methods.isEmpty ? "" : " methods=[\(u.methods.map { "\($0.name)#\($0.methodID):fn#\($0.funcID)" }.joined(separator: ", "))]"
                let specialStr = formatUnionSpecial(u)
                lines.append("union#\(u.id) \(u.name) [size=\(u.size), align=\(u.alignment), tag=\(u.tagEncoding.rawValue):\(u.tagWidth), payload=\(u.payloadOffset), repr=\(u.representation.rawValue)] = \(variants)\(deinitStr)\(dropStr)\(methodStr)\(specialStr)")
            }
        }

        if !globals.isEmpty {
            lines.append("")
            lines.append("-- Globals --")
            for g in globals {
                let mutStr = g.isMutable ? "var" : "let"
                let initStr = funcRefSuffix("init", g.initFunc)
                let dropStr = g.needsDrop ? " [needsDrop]" : ""
                let destructorStr = formatDestructor(g.destructor)
                let moveStr = g.hasMovedState ? " [movedState]" : ""
                lines.append("global#\(g.id) \(mutStr) \(g.name): \(g.irType.displayName)\(initStr)\(dropStr)\(destructorStr)\(moveStr)")
            }
        }

        if !builtinLayouts.isEmpty {
            lines.append("")
            lines.append("-- Builtin ABI Layouts --")
            for layout in builtinLayouts {
                lines.append("builtin \(layout.kind.rawValue): size=\(layout.size), align=\(layout.alignment), repr=\(layout.representation.rawValue), drop=\(layout.destructorABI.rawValue)")
            }
        }

        if !bufferLayouts.isEmpty {
            lines.append("")
            lines.append("-- Buffer Storage Drop Layouts --")
            for layout in bufferLayouts {
                let elementName = layout.elementType.displayName(in: layouts)
                let destructorPart = layout.elementDestructor.abi == .none
                    ? "none"
                    : layout.elementDestructor.abi.rawValue
                lines.append("buffer<\(elementName)>: elemSize=\(layout.elementSize), elemAlign=\(layout.elementAlignment), elemNeedsDrop=\(layout.elementNeedsDrop), strategy=\(layout.dropStrategy.rawValue), slots=\(layout.skipsUninitializedSlots ? "optional" : "dense"), elemDrop=\(destructorPart)")
            }
        }

        for fn in functions {
            lines.append("")
            let paramStr = fn.params.map {
                let modePrefix: String
                switch $0.passMode {
                case .borrowReadOnly: modePrefix = "borrow "
                case .borrowMutable: modePrefix = "mut borrow "
                case .ownedTransfer: modePrefix = "take "
                case .byValue, .sharedPointer: modePrefix = ""
                }
                let refSuffix = $0.requiresReference ? " [byref]" : ""
                return "\(modePrefix)\($0.name): \($0.irType.displayName)\(refSuffix)"
            }.joined(separator: ", ")
            let capStr = fn.captureCount > 0
                ? " captures=\(fn.captureCount)[\(fn.captures.map { "\($0.name):\($0.type.displayName)" }.joined(separator: ", "))]"
                : ""
            let mainStr = (mainFuncID == fn.id) ? " [entry]" : ""
            lines.append("func#\(fn.id) \(fn.name)(\(paramStr)) -> \(fn.returnIRType.displayName)\(capStr)\(mainStr) {")
            lines.append("  ; effects: \(fn.effects.canonicalString)")
            if fn.monitorUnwind.hasMonitors {
                let sites = fn.monitorUnwind.sites.prefix(8).map { site in
                    let idx = site.instructionIndex.map(String.init) ?? "term"
                    return "bb\(site.blockID):\(idx)=[\(site.monitors.map { "%r\($0)" }.joined(separator: ", "))]"
                }.joined(separator: "; ")
                lines.append("  ; monitor-unwind policy=\(fn.monitorUnwind.policy.rawValue) sites=[\(sites)]")
            }
            if !fn.locals.isEmpty {
                let localDecls = fn.locals.map { "%r\($0.reg):\($0.type.displayName)\($0.name.isEmpty ? "" : "(\($0.name))")" }
                lines.append("  ; locals: \(localDecls.joined(separator: ", "))")
            }
            for block in fn.blocks {
                let trapStr = block.trapUnwindMonitors.isEmpty
                    ? ""
                    : " trapUnwind=[\(block.trapUnwindMonitors.map { "%r\($0)" }.joined(separator: ", "))]"
                lines.append("  bb\(block.id) (\(block.label))\(trapStr):")
                for inst in block.instructions {
                    lines.append("    \(inst.format(in: self))")
                }
                lines.append("    \(block.terminator.format)")
            }
            lines.append("}")
        }

        return lines.joined(separator: "\n")
    }
}

extension IRInst {
    private func functionName(_ id: IRFuncID, in module: IRModule) -> String {
        module.functions.indices.contains(id) ? module.functions[id].name : "fn#\(id)"
    }

    private func globalName(_ id: IRGlobalID, in module: IRModule) -> String {
        module.globals.indices.contains(id) ? module.globals[id].name : "g#\(id)"
    }

    private func structName(_ id: IRTypeID, in module: IRModule) -> String {
        module.structs.indices.contains(id) ? module.structs[id].name : "struct#\(id)"
    }

    private func objectName(_ id: IRTypeID, fallbackPrefix: String, in module: IRModule) -> String {
        module.objects.indices.contains(id) ? module.objects[id].name : "\(fallbackPrefix)#\(id)"
    }

    private func unionName(_ id: IRTypeID, in module: IRModule) -> String {
        module.unions.indices.contains(id) ? module.unions[id].name : "union#\(id)"
    }

    private static func formatBufferDrop(_ drop: IRDropRecord, in module: IRModule) -> String {
        guard let bufferLayout = drop.bufferLayout else { return "" }
        let elemName = bufferLayout.elementType.displayName(in: module.layouts)
        return ", bufferDrop=\(bufferLayout.dropStrategy.rawValue):\(elemName)"
    }

    public func format(in module: IRModule) -> String {
        func regs(_ rs: [IRReg]) -> String { rs.map { "%r\($0)" }.joined(separator: ", ") }
        switch self {
        case .loadConst(let dst, let val):
            return "%r\(dst) = load_const \(val.displayString)"
        case .copy(let dst, let src):
            return "%r\(dst) = copy %r\(src)"
        case .unary(let dst, let op, let src):
            let symbol: String
            switch op {
            case .negate: symbol = "-"
            case .not: symbol = "!"
            case .bitNot: symbol = "bitNot"
            }
            return "%r\(dst) = unary \(symbol) %r\(src)"
        case .binary(let dst, let op, let lhs, let rhs):
            return "%r\(dst) = binary '\(op.symbol)' %r\(lhs), %r\(rhs)"
        case .numericConvert(let dst, let target, let src):
            return "%r\(dst) = convert \(target.displayName) %r\(src)"
        case .loadGlobal(let dst, let gid):
            let name = globalName(gid, in: module)
            return "%r\(dst) = load_global @\(name) (#\(gid))"
        case .storeGlobal(let gid, let src):
            let name = globalName(gid, in: module)
            return "store_global @\(name) (#\(gid)), %r\(src)"
        case .takeGlobal(let dst, let gid, let name):
            return "%r\(dst) = take_global @\(name) (#\(gid))"
        case .markGlobalMoved(let gid, let name):
            return "mark_global_moved @\(name) (#\(gid))"
        case .allocCell(let dst, let initial):
            return "%r\(dst) = alloc_cell %r\(initial)"
        case .loadCell(let dst, let cell):
            return "%r\(dst) = load_cell %r\(cell)"
        case .storeCell(let cell, let src, let dropOld):
            return "store_cell %r\(cell), %r\(src)\(dropOld ? " [drop_old]" : "")"
        case .makeClosure(let dst, let funcID, let captures):
            let fnName = functionName(funcID, in: module)
            return "%r\(dst) = make_closure @\(fnName) (#\(funcID)) [\(regs(captures))]"
        case .loadCapture(let dst, let index):
            return "%r\(dst) = load_capture #\(index)"
        case .constructStruct(let dst, let typeID, let fields):
            let name = structName(typeID, in: module)
            return "%r\(dst) = construct_struct \(name) (\(regs(fields)))"
        case .constructObject(let dst, let typeID, let fields):
            let name = objectName(typeID, fallbackPrefix: "obj", in: module)
            return "%r\(dst) = construct_object \(name) (\(regs(fields)))"
        case .constructSyncObject(let dst, let typeID, let fields):
            let name = objectName(typeID, fallbackPrefix: "sync", in: module)
            return "%r\(dst) = construct_sync_object \(name) (\(regs(fields)))"
        case .constructUnion(let dst, let typeID, let variantIndex, let fields):
            let name = unionName(typeID, in: module)
            return "%r\(dst) = construct_union \(name)#\(variantIndex) (\(regs(fields)))"
        case .constructBuffer(let dst, let elements, let capacity):
            return "%r\(dst) = construct_buffer cap=\(capacity) [\(regs(elements))]"
        case .getField(let dst, let target, let fieldIndex):
            return "%r\(dst) = get_field %r\(target), #\(fieldIndex)"
        case .getUnionTag(let dst, let target):
            return "%r\(dst) = get_union_tag %r\(target)"
        case .getUnionField(let dst, let target, let fieldIndex):
            return "%r\(dst) = get_union_field %r\(target), #\(fieldIndex)"
        case .refLocal(let dst, let target):
            return "%r\(dst) = ref_local %r\(target)"
        case .refGlobal(let dst, let gid):
            return "%r\(dst) = ref_global #\(gid)"
        case .refCell(let dst, let cell):
            return "%r\(dst) = ref_cell %r\(cell)"
        case .refPointer(let dst, let ptr):
            return "%r\(dst) = ref_pointer %r\(ptr)"
        case .refField(let dst, let baseRef, let fieldIndex, let autoDeref):
            return "%r\(dst) = ref_field %r\(baseRef), #\(fieldIndex)\(autoDeref ? " [auto_deref]" : "")"
        case .loadRef(let dst, let ref):
            return "%r\(dst) = load_ref %r\(ref)"
        case .storeRef(let ref, let src, let dropOld):
            return "store_ref %r\(ref), %r\(src)\(dropOld ? " [drop_old]" : "")"
        case .swapRef(let dst, let ref, let src):
            return "%r\(dst) = swap_ref %r\(ref), %r\(src)"
        case .makeLocalPtrFromRef(let dst, let kind, let ref):
            return "%r\(dst) = make_local_ptr (\(kind.modifierDescription)) %r\(ref)"
        case .allocPointer(let dst, let kind, let src):
            return "%r\(dst) = alloc_ptr (\(kind.modifierDescription)) %r\(src)"
        case .convertPointer(let dst, let kind, let src):
            return "%r\(dst) = convert_ptr (\(kind.modifierDescription)) %r\(src)"
        case .derefPointer(let dst, let ptr):
            return "%r\(dst) = deref_ptr %r\(ptr)"
        case .initMoveFlag(let flag, let isMoved):
            return "%r\(flag) = init_move_flag \(isMoved)"
        case .markMoved(let flag):
            return "mark_moved %r\(flag)"
        case .markLive(let flag):
            return "mark_live %r\(flag)"
        case .checkNotMoved(let flag, let name):
            return "check_not_moved %r\(flag), '\(name)'"
        case .dropValue(let src, let drop):
            return "drop %r\(src) [\(drop.type.displayName), \(drop.destructor.abi.rawValue)\(Self.formatBufferDrop(drop, in: module))]"
        case .dropIfLive(let src, let flag, let drop):
            return "drop_if_live %r\(src), flag=%r\(flag) [\(drop.type.displayName), \(drop.destructor.abi.rawValue)\(Self.formatBufferDrop(drop, in: module))]"
        case .pushDropGuard(let reg):
            return "push_drop_guard %r\(reg)"
        case .pushConditionalDropGuard(let reg, let flag):
            return "push_cond_drop_guard %r\(reg), flag=%r\(flag)"
        case .popDropGuard(let count):
            return "pop_drop_guard #\(count)"
        case .pushRegion(let obj):
            return "push_region %r\(obj)"
        case .popRegion:
            return "pop_region"
        case .callDirect(let dst, let funcID, let args):
            let fnName = functionName(funcID, in: module)
            return "%r\(dst) = call @\(fnName) (#\(funcID))(\(regs(args)))"
        case .callIndirect(let dst, let callee, let args):
            return "%r\(dst) = call_indirect %r\(callee)(\(regs(args)))"
        case .lockMonitor(let syncObj):
            return "lock_monitor %r\(syncObj)"
        case .unlockMonitor(let syncObj):
            return "unlock_monitor %r\(syncObj)"
        case .createInvocation(let dst, let funcID, let captures, let args):
            let fnName = functionName(funcID, in: module)
            return "%r\(dst) = create_invocation @\(fnName) captures=[\(regs(captures))] args=(\(regs(args)))"
        case .intrinsic(let dst, let op, let typeArgs, let args):
            let typeSuffix = typeArgs.isEmpty ? "" : "<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
            return "%r\(dst) = intrinsic \(op.rawValue)\(typeSuffix)(\(regs(args)))"
        case .compileError(let msg):
            return "compile_error %r\(msg)"
        case .reflect(let dst, let method, let targetType, let args):
            let tt = targetType.map { "<\($0.descriptionName)>" } ?? ""
            return "%r\(dst) = reflect.\(method)\(tt)(\(regs(args)))"
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            let idPart = methodID.map { "#\($0)" } ?? ""
            return "%r\(dst) = reflect_method %r\(target).\(method)\(idPart)(\(regs(args)))"
        }
    }
}

extension IRTerminator {
    public var format: String {
        switch self {
        case .jump(let target):
            return "jump bb\(target)"
        case .branch(let cond, let thenBlock, let elseBlock):
            return "branch %r\(cond), bb\(thenBlock), bb\(elseBlock)"
        case .switchTag(let tag, let cases, let defaultBlock):
            let caseStr = cases.map { "\($0.variantIndex) -> bb\($0.block)" }.joined(separator: ", ")
            return "switch_tag %r\(tag) [\(caseStr), default -> bb\(defaultBlock)]"
        case .returnValue(let reg):
            if let reg { return "return %r\(reg)" }
            return "return"
        case .unreachable:
            return "unreachable"
        }
    }
}
