// LilaIR.swift
//
// Typed Control-Flow Graph (CFG) Intermediate Representation for LILA.
// Serves as the single lowered target for both compile-time (`comptime`)
// and runtime execution via LilaBytecode + LilaVM, as well as future C and LLVM backends.

import Foundation

// MARK: - Identifiers

public typealias IRReg = Int
public typealias IRBlockID = Int
public typealias IRFuncID = Int
public typealias IRGlobalID = Int
public typealias IRTypeID = Int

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
    case channelHandle(IRType)
    case pointer(LilaPointerKind, IRType)
    case function
    case invocation
    case threadHandle
    case reflectDescriptor(LilaReflectType)
    case invocationInfo
    case ref(IRType)
    case captureCell(IRType)
    case any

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
        case .channelHandle(let elem): return "chan_handle<\(elem.displayName)>"
        case .pointer(let kind, let pointee): return "ptr(\(kind.modifierDescription))<\(pointee.displayName)>"
        case .function: return "fn"
        case .invocation: return "invocation"
        case .threadHandle: return "thread_handle"
        case .reflectDescriptor(let r): return r.descriptionName
        case .invocationInfo: return "InvocationInfo"
        case .ref(let inner): return "ref<\(inner.displayName)>"
        case .captureCell(let inner): return "cell<\(inner.displayName)>"
        case .any: return "any"
        }
    }
}

// MARK: - Module Metadata & Layouts

public struct IRStructFieldLayout: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let irType: IRType

    public init(name: String, type: LilaType, irType: IRType) {
        self.name = name
        self.type = type
        self.irType = irType
    }
}

public struct IRStructLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public let fields: [IRStructFieldLayout]
    public var deinitFunc: IRFuncID?
    public var needsDrop: Bool
    /// Synthetic positional aggregate lowered from a native tuple type.
    public let isTuple: Bool

    public init(
        id: IRTypeID,
        name: String,
        fields: [IRStructFieldLayout],
        deinitFunc: IRFuncID? = nil,
        needsDrop: Bool = false,
        isTuple: Bool = false
    ) {
        self.id = id
        self.name = name
        self.fields = fields
        self.deinitFunc = deinitFunc
        self.needsDrop = needsDrop
        self.isTuple = isTuple
    }

    public func fieldIndex(named name: String) -> Int? {
        fields.firstIndex(where: { $0.name == name })
    }
}

public struct IRObjectFieldLayout: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let irType: IRType
    public let isMutable: Bool
    public let visibility: LilaVisibility
    public var defaultFunc: IRFuncID?

    public init(
        name: String,
        type: LilaType,
        irType: IRType,
        isMutable: Bool,
        visibility: LilaVisibility,
        defaultFunc: IRFuncID? = nil
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.visibility = visibility
        self.defaultFunc = defaultFunc
    }
}

public struct IRMethodEntry: Equatable, Sendable {
    public let name: String
    public let funcID: IRFuncID
    public let isMutating: Bool
    public let visibility: LilaVisibility
    public let params: [LilaParam]
    public let returnType: LilaType

    public init(
        name: String,
        funcID: IRFuncID,
        isMutating: Bool,
        visibility: LilaVisibility,
        params: [LilaParam],
        returnType: LilaType
    ) {
        self.name = name
        self.funcID = funcID
        self.isMutating = isMutating
        self.visibility = visibility
        self.params = params
        self.returnType = returnType
    }
}

public struct IRObjectLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public let fields: [IRObjectFieldLayout]
    public var initFunc: IRFuncID?
    public let initVisibility: LilaVisibility
    public let initParams: [LilaParam]
    public var deinitFunc: IRFuncID?
    public var methods: [String: IRMethodEntry]
    public var needsDrop: Bool

    public init(
        id: IRTypeID,
        name: String,
        isSynchronized: Bool,
        isIsolated: Bool = false,
        fields: [IRObjectFieldLayout],
        initFunc: IRFuncID? = nil,
        initVisibility: LilaVisibility = .public,
        initParams: [LilaParam] = [],
        deinitFunc: IRFuncID? = nil,
        methods: [String: IRMethodEntry] = [:],
        needsDrop: Bool = false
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
    }

    public func fieldIndex(named name: String) -> Int? {
        fields.firstIndex(where: { $0.name == name })
    }

    /// Deterministic declaration-order method list for backend emission.
    public var orderedMethods: [IRMethodEntry] {
        methods.values.sorted { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
    }
}

public struct IRUnionVariantLayout: Equatable, Sendable {
    public let name: String
    public let fields: [IRStructFieldLayout]

    public init(name: String, fields: [IRStructFieldLayout]) {
        self.name = name
        self.fields = fields
    }
}

public struct IRUnionLayout: Equatable, Sendable {
    public let id: IRTypeID
    public let name: String
    public var variants: [IRUnionVariantLayout]
    public var needsDrop: Bool
    public var methods: [String: IRMethodEntry]

    public init(
        id: IRTypeID,
        name: String,
        variants: [IRUnionVariantLayout],
        needsDrop: Bool = false,
        methods: [String: IRMethodEntry] = [:]
    ) {
        self.id = id
        self.name = name
        self.variants = variants
        self.needsDrop = needsDrop
        self.methods = methods
    }

    public func variantIndex(named name: String) -> Int? {
        variants.firstIndex(where: { $0.name == name })
    }

    /// Deterministic declaration-order method list for backend emission.
    public var orderedMethods: [IRMethodEntry] {
        methods.values.sorted { lhs, rhs in
            (lhs.funcID, lhs.name) < (rhs.funcID, rhs.name)
        }
    }
}

public struct IRGlobal: Equatable, Sendable {
    public let id: IRGlobalID
    public let name: String
    public let type: LilaType
    public let irType: IRType
    public let isMutable: Bool
    public var initFunc: IRFuncID?
    /// Non-nil when this global is initialized together with other bindings by
    /// a single grouped initializer function (e.g. top-level destructuring).
    public var initGroupID: Int?

    public init(
        id: IRGlobalID,
        name: String,
        type: LilaType,
        irType: IRType,
        isMutable: Bool,
        initFunc: IRFuncID? = nil,
        initGroupID: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.initFunc = initFunc
        self.initGroupID = initGroupID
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
    case invocationInfo(InvocationDescriptor)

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

    var channelKind: IRChannelIntrinsic? {
        IRChannelIntrinsic(rawValue: rawValue)
    }

    var isChannelFamily: Bool {
        channelKind != nil
    }
}

/// Channel-family subset of `IRIntrinsic` used for exhaustive dispatch.
public enum IRChannelIntrinsic: String, CaseIterable, Equatable, Hashable, Sendable {
    case channelOneShotCreate = "__channelOneShotCreate"
    case channelBounded = "__channelBounded"
    case channelRendezvous = "__channelRendezvous"
    case channelMpscBounded = "__channelMpscBounded"
    case channelMpscRendezvous = "__channelMpscRendezvous"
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
}

// MARK: - Function & CFG Representation

/// Unified ownership & borrowing convention for lowered IR parameters and `self` receivers.
/// Maps today's `local [mut|multiple] ptr`, `mutating self`, and Option B automatic borrows
/// onto one ABI so `local ptr` can later be replaced by explicit `borrow` / `mut borrow`
/// syntax without changing IR/VM ownership or C/LLVM calling conventions.
public enum IRParamPassMode: Equatable, Hashable, Sendable {
    /// Small scalar or handle copied directly by value (`Int`, `Float`, `Bool`, `Void`, `synchronized object`).
    case byValue
    /// Non-owning read-only borrow (Option B aggregates/strings, `local [multiple] ptr`, read-only `self`).
    case borrowReadOnly
    /// Non-owning exclusive mutable borrow (`local mut ptr`, `mutating`/`init`/`deinit` `self`, future `mut borrow`).
    case borrowMutable
    /// Ownership transferred into the callee (`takes single [mut] ptr`; callee runs `deinit`/drop).
    case ownedTransfer
    /// Persistent shared pointer handle (`multiple [mut] ptr`).
    case sharedPointer

    /// Whether the callee takes ownership and is responsible for dropping this parameter on exit.
    public var calleeOwnsParameter: Bool {
        self == .ownedTransfer
    }

    /// Whether this parameter is a temporary, non-owning borrow (read-only or mutable).
    public var isBorrow: Bool {
        self == .borrowReadOnly || self == .borrowMutable
    }
}

public struct IRParam: Equatable, Sendable {
    public let name: String
    public let lilaType: LilaType
    public let irType: IRType
    public let isTake: Bool
    public let passMode: IRParamPassMode
    /// True when a backend must pass this parameter indirectly (by reference)
    /// instead of copy-in/copy-out. Required for mutable borrows of values that
    /// transitively contain cyclic `link T` (`multiple mut ptr T`) graphs.
    public let requiresReference: Bool

    public init(
        name: String,
        lilaType: LilaType,
        irType: IRType,
        isTake: Bool = false,
        passMode: IRParamPassMode = .byValue,
        requiresReference: Bool = false
    ) {
        self.name = name
        self.lilaType = lilaType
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
    case unary(dst: IRReg, op: LilaUnaryOp, src: IRReg)
    case binary(dst: IRReg, op: LilaBinaryOp, lhs: IRReg, rhs: IRReg)
    case numericConvert(dst: IRReg, target: LilaType, src: IRReg)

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
    case pushRegion(obj: IRReg)
    case popRegion

    // Calls, IO, Monitors & Intrinsics
    case callDirect(dst: IRReg, funcID: IRFuncID, args: [IRReg])
    case callIndirect(dst: IRReg, callee: IRReg, args: [IRReg])
    case lockMonitor(syncObj: IRReg)
    case unlockMonitor(syncObj: IRReg)
    case createInvocation(dst: IRReg, funcID: IRFuncID, captures: [IRReg], args: [IRReg])
    case intrinsic(dst: IRReg, op: IRIntrinsic, typeArgs: [LilaType], args: [IRReg])

    // Compile-Time Only
    case compileError(msg: IRReg)
    case reflect(dst: IRReg, method: String, targetType: LilaType?, args: [IRReg])
    case reflectMethod(dst: IRReg, target: IRReg, method: String, args: [IRReg])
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

public struct IRBasicBlock: Equatable, Sendable {
    public let id: IRBlockID
    public let label: String
    public var instructions: [IRInst]
    public var terminator: IRTerminator

    public init(
        id: IRBlockID,
        label: String,
        instructions: [IRInst] = [],
        terminator: IRTerminator = .unreachable
    ) {
        self.id = id
        self.label = label
        self.instructions = instructions
        self.terminator = terminator
    }
}

public struct IRFunction: Equatable, Sendable {
    public let id: IRFuncID
    public let name: String
    public let displayName: String
    public let params: [IRParam]
    public let returnType: LilaType
    public let returnIRType: IRType
    public let effects: LilaEffectSet
    public let annotations: LilaAnnotations
    public let captureCount: Int
    public let isSynchronizedMethod: Bool
    public let isIsolatedObjectMethod: Bool
    public let isComptimeOnly: Bool
    public var paramRegs: [IRReg]
    public var locals: [IRLocal]
    public var blocks: [IRBasicBlock]

    public var isPure: Bool { effects.isPure }

    public init(
        id: IRFuncID,
        name: String,
        displayName: String? = nil,
        params: [IRParam],
        returnType: LilaType,
        returnIRType: IRType,
        effects: LilaEffectSet = .contained,
        annotations: LilaAnnotations = .empty,
        captureCount: Int = 0,
        isSynchronizedMethod: Bool = false,
        isIsolatedObjectMethod: Bool = false,
        isComptimeOnly: Bool = false,
        paramRegs: [IRReg] = [],
        locals: [IRLocal] = [],
        blocks: [IRBasicBlock] = []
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
        self.isSynchronizedMethod = isSynchronizedMethod
        self.isIsolatedObjectMethod = isIsolatedObjectMethod
        self.isComptimeOnly = isComptimeOnly
        self.paramRegs = paramRegs
        self.locals = locals
        self.blocks = blocks
    }
}

public struct IRLayoutTable: Equatable, Sendable {
    public var structs: [IRStructLayout] = []
    public var objects: [IRObjectLayout] = []
    public var unions: [IRUnionLayout] = []
    public var globals: [IRGlobal] = []
    public var globalInitOrder: [IRGlobalID] = []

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
             .selfType, .buffer, .channelHandle, .pointer, .associated, .function,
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
             .function, .reflectDescriptor, .constant, .inferred, .channelHandle:
            return false
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle:
            return true
        case .buffer(let elem):
            return typeNeedsDrop(elem)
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

    /// Exact-type drop query used by backends that operate on `IRType` directly
    /// (matching the lowering-time `needsDropForIRType` contract).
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
             .function, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell, .syncObjectType, .channelHandle:
            return false
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle:
            return true
        case .buffer(let elem):
            return typeNeedsDrop(elem, visited: &visited)
        case .structType(let sid):
            guard structs.indices.contains(sid) else { return false }
            return structs[sid].needsDrop
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return objects[oid].needsDrop
        case .unionType(let uid):
            guard unions.indices.contains(uid) else { return false }
            return unions[uid].needsDrop
        case .any:
            return true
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
        case .buffer(let elem), .channelHandle(let elem), .ref(let elem), .captureCell(let elem):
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
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .function, .invocation, .threadHandle, .reflectDescriptor,
             .invocationInfo, .any:
            return false
        }
    }

    /// Heap-pointer kind helper (`link T` == `multiple mut ptr T`).
    public func containsLinkPointer(_ lilaType: LilaType) -> Bool {
        containsLinkPointer(lowerType(lilaType))
    }

    /// Backend pass-by-reference requirement: values transitively containing
    /// cyclic `link T` graphs must not be copied in/out for mutable borrows.
    public func requiresReferencePass(_ lilaType: LilaType) -> Bool {
        containsLinkPointer(lilaType)
    }

    /// Exact-type version of `isBorrowedValueType(_ lilaType:)`.
    public func isBorrowedValueType(_ irType: IRType) -> Bool {
        if Self.irTypeContainsSyncPointer(irType) {
            return false
        }
        switch irType {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .reflectDescriptor, .invocationInfo,
             .pointer, .invocation, .threadHandle, .channelHandle,
             .ref, .captureCell:
            return false
        case .string, .buffer:
            return true
        case .structType, .unionType, .any:
            return true
        case .objectType(let oid):
            guard objects.indices.contains(oid) else { return false }
            return !objects[oid].isSynchronized
        case .syncObjectType:
            return false
        }
    }

    private static func irTypeContainsSyncPointer(_ irType: IRType) -> Bool {
        switch irType {
        case .pointer(let kind, let inner):
            return kind.isSync || irTypeContainsSyncPointer(inner)
        case .buffer(let elem), .channelHandle(let elem), .ref(let elem), .captureCell(let elem):
            return irTypeContainsSyncPointer(elem)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .function, .invocation, .threadHandle, .reflectDescriptor,
             .invocationInfo, .any:
            return false
        }
    }

    private static func lilaTypeContainsSyncPtr(_ type: LilaType) -> Bool {
        switch type {
        case .pointer(let kind, let inner):
            return kind.isSync || lilaTypeContainsSyncPtr(inner)
        case .buffer(let elem), .localComposite(let elem):
            return lilaTypeContainsSyncPtr(elem)
        case .tuple(let elements):
            return elements.contains(where: lilaTypeContainsSyncPtr)
        case .generic(_, let args):
            return args.contains(where: lilaTypeContainsSyncPtr)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .associated, .function,
             .invocation, .threadHandle, .constant, .channelHandle,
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
        case .buffer(let inner), .channelHandle(let inner):
            return lilaTypeContainsLocal(inner)
        case .tuple(let elements):
            return elements.contains(where: lilaTypeContainsLocal)
        case .generic(_, let args):
            return args.contains(where: lilaTypeContainsLocal)
        case .function(let params, let returnType, _):
            return params.contains(where: lilaTypeContainsLocal) || lilaTypeContainsLocal(returnType)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return lilaTypeContainsLocal(returnType)
        case .associated(let base, _):
            return lilaTypeContainsLocal(base)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred:
            return false
        }
    }

    public func isBorrowedValueType(_ lilaType: LilaType) -> Bool {
        if Self.lilaTypeContainsSyncPtr(lilaType) {
            return false
        }
        // Matches the checker's Option B rule: ordinary link-bearing values are not
        // automatically borrowed read-only (their cyclic handle graphs are explicit).
        if !lilaType.isPointer
            && !Self.lilaTypeContainsLocal(lilaType)
            && containsLinkPointer(lilaType) {
            return false
        }
        switch lilaType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .reflectDescriptor, .constant, .inferred,
             .pointer, .invocation, .threadHandle, .channelHandle:
            return false
        case .string, .buffer, .tuple:
            return true
        case .custom, .generic:
            switch resolveNominal(lilaType) {
            case .objectType(let oid):
                return !objects[oid].isSynchronized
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
            case .single: return .ownedTransfer
            case .multiple, .sync: return .sharedPointer
            }
        }
        if isTake {
            return .ownedTransfer
        }
        if isMutable {
            return .borrowMutable
        }
        // Non-copyable value parameters own fresh rvalues passed by callers:
        // the callee is responsible for dropping or moving the value into
        // storage, and callers must not schedule duplicate temporary cleanup.
        if !lilaType.isPointer,
           !Self.lilaTypeContainsLocal(lilaType),
           typeNeedsDrop(lilaType) {
            return .ownedTransfer
        }
        return isBorrowedValueType(lilaType) ? .borrowReadOnly : .byValue
    }

    public func paramPassMode(for param: LilaParam) -> IRParamPassMode {
        paramPassMode(for: param.type, isTake: param.isTake, isMutable: param.isMutable)
    }

    public func lowerType(_ lilaType: LilaType) -> IRType {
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
            case nil: return .any
            }
        case .tuple:
            switch resolveNominal(lilaType) {
            case .structType(let sid): return .structType(sid)
            case nil, .objectType, .unionType: return .any
            }
        case .buffer(let elem):
            return .buffer(lowerType(elem))
        case .channelHandle(let elem):
            return .channelHandle(lowerType(elem))
        case .pointer(let kind, let pointee):
            if kind.isSync {
                return lowerType(pointee)
            }
            return .pointer(kind, lowerType(pointee))
        case .function:
            return .function
        case .invocation:
            return .invocation
        case .threadHandle:
            return .threadHandle
        case .reflectDescriptor(let r):
            return .reflectDescriptor(r)
        case .localComposite(let inner):
            return lowerType(inner)
        case .selfType, .associated, .constant, .inferred:
            return .any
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

    public func lowerType(_ lilaType: LilaType) -> IRType {
        layouts.lowerType(lilaType)
    }
}

// MARK: - Human-Readable IR Dumper

extension IRModule {
    private func funcRefSuffix(_ label: String, _ id: IRFuncID?) -> String {
        id.map { " \(label)=fn#\($0)" } ?? ""
    }

    private func dropSuffix(_ needsDrop: Bool) -> String {
        needsDrop ? " [needsDrop]" : ""
    }

    public func dump() -> String {
        var lines: [String] = []
        lines.append("=== LILA IR Module ===")

        if !structs.isEmpty {
            lines.append("")
            lines.append("-- Structs --")
            for st in structs {
                let fieldStr = st.fields.map { "\($0.name): \($0.irType.displayName)" }.joined(separator: ", ")
                let deinitStr = funcRefSuffix("deinit", st.deinitFunc)
                let dropStr = dropSuffix(st.needsDrop)
                lines.append("struct#\(st.id) \(st.name) { \(fieldStr) }\(deinitStr)\(dropStr)")
            }
        }

        if !objects.isEmpty {
            lines.append("")
            lines.append("-- Objects --")
            for obj in objects {
                let kind = obj.isSynchronized ? "synchronized object" : (obj.isIsolated ? "isolated object" : "object")
                let fieldStr = obj.fields.map { "\($0.isMutable ? "var" : "let") \($0.name): \($0.irType.displayName)" }.joined(separator: ", ")
                let initStr = funcRefSuffix("init", obj.initFunc)
                let deinitStr = funcRefSuffix("deinit", obj.deinitFunc)
                let dropStr = dropSuffix(obj.needsDrop)
                lines.append("\(kind)#\(obj.id) \(obj.name) { \(fieldStr) }\(initStr)\(deinitStr)\(dropStr)")
            }
        }

        if !unions.isEmpty {
            lines.append("")
            lines.append("-- Unions --")
            for u in unions {
                let variants = u.variants.enumerated().map { idx, v in
                    let fStr = v.fields.map { "\($0.name): \($0.irType.displayName)" }.joined(separator: ", ")
                    return fStr.isEmpty ? "#\(idx) \(v.name)" : "#\(idx) \(v.name)(\(fStr))"
                }.joined(separator: " | ")
                let dropStr = dropSuffix(u.needsDrop)
                lines.append("union#\(u.id) \(u.name) = \(variants)\(dropStr)")
            }
        }

        if !globals.isEmpty {
            lines.append("")
            lines.append("-- Globals --")
            for g in globals {
                let mutStr = g.isMutable ? "var" : "let"
                let initStr = funcRefSuffix("init", g.initFunc)
                lines.append("global#\(g.id) \(mutStr) \(g.name): \(g.irType.displayName)\(initStr)")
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
            let capStr = fn.captureCount > 0 ? " captures=\(fn.captureCount)" : ""
            let mainStr = (mainFuncID == fn.id) ? " [entry]" : ""
            lines.append("func#\(fn.id) \(fn.name)(\(paramStr)) -> \(fn.returnIRType.displayName)\(capStr)\(mainStr) {")
            if !fn.locals.isEmpty {
                let localDecls = fn.locals.map { "%r\($0.reg):\($0.type.displayName)\($0.name.isEmpty ? "" : "(\($0.name))")" }
                lines.append("  ; locals: \(localDecls.joined(separator: ", "))")
            }
            for block in fn.blocks {
                lines.append("  bb\(block.id) (\(block.label)):")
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
            return "%r\(dst) = convert \(target.descriptionName) %r\(src)"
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
        case .dropValue(let src):
            return "drop %r\(src)"
        case .dropIfLive(let src, let flag):
            return "drop_if_live %r\(src), flag=%r\(flag)"
        case .pushDropGuard(let reg):
            return "push_drop_guard %r\(reg)"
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
        case .reflectMethod(let dst, let target, let method, let args):
            return "%r\(dst) = reflect_method %r\(target).\(method)(\(regs(args)))"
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
