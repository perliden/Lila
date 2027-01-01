// IRValueTypes.swift
//
// IR-owned value records mirroring the metadata a backend needs without storing
// AST/checker types inside `IRModule`, `BytecodeModule`, instructions, or
// constants. Conversions from AST/checker value types live in `IRASTBridge.swift`.

import Foundation

// MARK: - Pointer, visibility, and reflection descriptors

public enum IRPointerKind: Equatable, Hashable, Sendable {
    case single(isMutable: Bool)
    case multiple(isMutable: Bool)
    case sync(isMutable: Bool)
    case local(isMutable: Bool)

    public var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    public var isSync: Bool {
        if case .sync = self { return true }
        return false
    }

    public var isSingle: Bool {
        if case .single = self { return true }
        return false
    }

    public var isMultiple: Bool {
        if case .multiple = self { return true }
        return false
    }

    public var isLink: Bool {
        self == .multiple(isMutable: true)
    }

    public var isMutable: Bool {
        switch self {
        case .single(let m), .multiple(let m), .sync(let m), .local(let m): return m
        }
    }

    public var modifierDescription: String {
        switch self {
        case .single(false): return "single const ptr"
        case .single(true): return "single mut ptr"
        case .multiple(false): return "multiple const ptr"
        case .multiple(true): return "link"
        case .sync(false): return "sync const ptr"
        case .sync(true): return "sync mut ptr"
        case .local(false): return "view"
        case .local(true): return "mut"
        }
    }
}

public enum IRVisibility: String, Equatable, Hashable, Sendable, CaseIterable {
    case `public`
    case `private`
    case `fileprivate`
    case `isolated`

    public var displayName: String { rawValue }
}

public enum IRReflectType: String, Equatable, Hashable, Sendable, CaseIterable {
    case fieldInfo
    case variantInfo
    case paramInfo
    case typeInfo

    public var descriptionName: String {
        switch self {
        case .fieldInfo: return "ReflectFieldInfo"
        case .variantInfo: return "ReflectVariantInfo"
        case .paramInfo: return "ReflectParamInfo"
        case .typeInfo: return "ReflectType"
        }
    }
}

// MARK: - Effects and annotations

public enum IREffect: String, Equatable, Hashable, Sendable, CaseIterable {
    case outside = "Outside"
    case io = "IO"
    case ioConsole = "IO.Console"
    case ioFileSystem = "IO.FileSystem"
    case ioNetwork = "IO.Network"
    case environment = "Environment"
    case time = "Time"
    case random = "Random"
    case concurrency = "Concurrency"
    case channels = "Channels"
    case channelsSend = "Channels.Send"
    case channelsRecv = "Channels.Recv"
    case threads = "Threads"
    case sync = "Sync"
    case syncRead = "Sync.Read"
    case syncWrite = "Sync.Write"
    case blocking = "Blocking"
    case globals = "Globals"
    case globalsRead = "Globals.Read"
    case globalsWrite = "Globals.Write"

    public var displayName: String { rawValue }

    public var reflectVariantName: String {
        switch self {
        case .outside: return "Outside"
        case .io: return "IO"
        case .ioConsole: return "IOConsole"
        case .ioFileSystem: return "IOFileSystem"
        case .ioNetwork: return "IONetwork"
        case .environment: return "Environment"
        case .time: return "Time"
        case .random: return "Random"
        case .concurrency: return "Concurrency"
        case .channels: return "Channels"
        case .channelsSend: return "ChannelsSend"
        case .channelsRecv: return "ChannelsRecv"
        case .threads: return "Threads"
        case .sync: return "Sync"
        case .syncRead: return "SyncRead"
        case .syncWrite: return "SyncWrite"
        case .blocking: return "Blocking"
        case .globals: return "Globals"
        case .globalsRead: return "GlobalsRead"
        case .globalsWrite: return "GlobalsWrite"
        }
    }

    public init?(reflectVariantName: String) {
        guard let effect = Self.allCases.first(where: { $0.reflectVariantName == reflectVariantName }) else {
            return nil
        }
        self = effect
    }

    public var effectSet: IREffectSet {
        switch self {
        case .outside: return .outside
        case .io: return .io
        case .ioConsole: return .ioConsole
        case .ioFileSystem: return .ioFileSystem
        case .ioNetwork: return .ioNetwork
        case .environment: return .environment
        case .time: return .time
        case .random: return .random
        case .concurrency: return .concurrency
        case .channels: return .channels
        case .channelsSend: return .channelsSend
        case .channelsRecv: return .channelsRecv
        case .threads: return .threads
        case .sync: return .sync
        case .syncRead: return .syncRead
        case .syncWrite: return .syncWrite
        case .blocking: return .blocking
        case .globals: return .globals
        case .globalsRead: return .globalsRead
        case .globalsWrite: return .globalsWrite
        }
    }
}

/// IR-owned mirror of the checker's side-effect bitmask (same canonical bit layout).
public struct IREffectSet: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let localMutation = IREffectSet(rawValue: 1 << 0)
    public static let ioConsole     = IREffectSet(rawValue: 1 << 1)
    public static let ioFileSystem  = IREffectSet(rawValue: 1 << 2)
    public static let ioNetwork     = IREffectSet(rawValue: 1 << 3)
    public static let environment   = IREffectSet(rawValue: 1 << 4)
    public static let time          = IREffectSet(rawValue: 1 << 5)
    public static let random        = IREffectSet(rawValue: 1 << 6)
    public static let channelsSend  = IREffectSet(rawValue: 1 << 7)
    public static let channelsRecv  = IREffectSet(rawValue: 1 << 8)
    public static let threads       = IREffectSet(rawValue: 1 << 9)
    public static let syncRead      = IREffectSet(rawValue: 1 << 10)
    public static let syncWrite     = IREffectSet(rawValue: 1 << 11)
    public static let blocking      = IREffectSet(rawValue: 1 << 12)
    public static let globalsRead   = IREffectSet(rawValue: 1 << 13)
    public static let globalsWrite  = IREffectSet(rawValue: 1 << 14)

    public static let pure: IREffectSet        = []
    public static let contained: IREffectSet   = [.localMutation]

    public static let io: IREffectSet          = [.ioConsole, .ioFileSystem, .ioNetwork]
    public static let outside: IREffectSet     = [.io, .environment, .time, .random]
    public static let channels: IREffectSet    = [.channelsSend, .channelsRecv]
    public static let sync: IREffectSet        = [.syncRead, .syncWrite]
    public static let concurrency: IREffectSet = [.channels, .threads, .sync]
    public static let globals: IREffectSet     = [.globalsRead, .globalsWrite]
    public static let allAmbient: IREffectSet  = [.outside, .concurrency, .blocking, .globals]
    public static let all: IREffectSet         = [.localMutation, .allAmbient]

    public static let unannotatedForbidden: IREffectSet = .globals
    public static let unannotatedDefault: IREffectSet = forbidding(.unannotatedForbidden)
    public static let pureReadConditionForbidden: IREffectSet = [.globalsWrite, .sync]
    public static let sharedGlobalBorrowForbidden: IREffectSet = .globalsWrite
    public static let exclusiveGlobalBorrowForbidden: IREffectSet = .globals
    public static let synchronizedObjectForbidden: IREffectSet = [.globals, .blocking, .threads, .sync]
    public static let synchronizedObjectCeiling: IREffectSet = forbidding(.synchronizedObjectForbidden)

    public static func forbidding(_ forbidden: IREffectSet) -> IREffectSet {
        all.subtracting(forbidden.ambientOnly)
    }

    public static func normalizedAmbient(_ mask: IREffectSet) -> IREffectSet {
        mask.ambientOnly.isEmpty ? mask : mask.union(.localMutation)
    }

    public var isPure: Bool { self == .pure }
    public var isContained: Bool { self == .contained }
    public var ambientOnly: IREffectSet { subtracting(.localMutation) }
    public var hasAmbientEffects: Bool { !ambientOnly.isEmpty }

    public func violatesForbiddenMask(_ forbidden: IREffectSet) -> Bool {
        !intersection(forbidden).isEmpty
    }

    public func permits(_ required: IREffect) -> Bool {
        isSuperset(of: required.effectSet)
    }

    public var permitsGlobalsWrite: Bool { violatesForbiddenMask(.sharedGlobalBorrowForbidden) }
    public var hasAnyGlobals: Bool { violatesForbiddenMask(.exclusiveGlobalBorrowForbidden) }

    public var canonicalEffects: [IREffect] {
        var result: [IREffect] = []
        if isSuperset(of: .outside) {
            result.append(.outside)
        } else {
            result.append(contentsOf: canonicalOutsideEffects())
        }
        if isSuperset(of: .concurrency) {
            result.append(.concurrency)
        } else {
            result.append(contentsOf: canonicalConcurrencyEffects())
        }
        if contains(.blocking) { result.append(.blocking) }
        if isSuperset(of: .globals) {
            result.append(.globals)
        } else {
            if contains(.globalsRead) { result.append(.globalsRead) }
            if contains(.globalsWrite) { result.append(.globalsWrite) }
        }
        return result
    }

    private func canonicalOutsideEffects() -> [IREffect] {
        var result: [IREffect] = []
        if isSuperset(of: .io) {
            result.append(.io)
        } else {
            if contains(.ioConsole) { result.append(.ioConsole) }
            if contains(.ioFileSystem) { result.append(.ioFileSystem) }
            if contains(.ioNetwork) { result.append(.ioNetwork) }
        }
        if contains(.environment) { result.append(.environment) }
        if contains(.time) { result.append(.time) }
        if contains(.random) { result.append(.random) }
        return result
    }

    private func canonicalConcurrencyEffects() -> [IREffect] {
        var result: [IREffect] = []
        if isSuperset(of: .channels) {
            result.append(.channels)
        } else {
            if contains(.channelsSend) { result.append(.channelsSend) }
            if contains(.channelsRecv) { result.append(.channelsRecv) }
        }
        if contains(.threads) { result.append(.threads) }
        if isSuperset(of: .sync) {
            result.append(.sync)
        } else {
            if contains(.syncRead) { result.append(.syncRead) }
            if contains(.syncWrite) { result.append(.syncWrite) }
        }
        return result
    }

    public var canonicalString: String {
        if isPure { return "Pure" }
        if isContained { return "Contained" }
        return canonicalEffects.map(\.displayName).joined(separator: ", ")
    }

    public var names: [String] { canonicalEffects.map(\.displayName) }
    public var description: String { canonicalString }

    public var reflectSideEffectVariantNames: [String] {
        if isPure { return ["Pure"] }
        if isContained { return ["Contained"] }
        return canonicalEffects.map(\.reflectVariantName)
    }
}

public struct IRLifetimeSource: Equatable, Hashable, Sendable {
    public let isMutable: Bool
    public let isCopy: Bool
    public let isImmortal: Bool
    public let paramName: String

    public init(isMutable: Bool = false, isCopy: Bool = false, isImmortal: Bool = false, paramName: String) {
        self.isMutable = isMutable
        self.isCopy = isCopy
        self.isImmortal = isImmortal
        self.paramName = paramName
    }

    public static let immortal = IRLifetimeSource(isImmortal: true, paramName: "immortal")

    public var description: String {
        if isImmortal { return "immortal" }
        if isCopy { return "copy \(paramName)" }
        return isMutable ? "mut \(paramName)" : paramName
    }
}

public struct IRAnnotations: Equatable, Hashable, Sendable {
    public let sideEffects: IREffectSet?
    public let rawSideEffectTokens: [IREffect]?
    public let forbiddenSideEffectTokens: [IREffect]?
    public let duplicateTierTokens: [String]
    public let adaptsEffects: Bool
    public let adaptsCount: Int
    public let lifetime: [IRLifetimeSource]?
    public let rawNames: [String]
    public let allowedWarnings: UInt32

    public static let empty = IRAnnotations()

    public init(
        sideEffects: IREffectSet? = nil,
        rawSideEffectTokens: [IREffect]? = nil,
        forbiddenSideEffectTokens: [IREffect]? = nil,
        duplicateTierTokens: [String] = [],
        adaptsEffects: Bool = false,
        adaptsCount: Int = 0,
        lifetime: [IRLifetimeSource]? = nil,
        rawNames: [String] = [],
        allowedWarnings: UInt32 = 0
    ) {
        if let forbiddenSideEffectTokens {
            self.sideEffects = sideEffects ?? IREffectSet.forbidding(IREffectSet(effects: forbiddenSideEffectTokens))
            self.rawSideEffectTokens = nil
            self.forbiddenSideEffectTokens = forbiddenSideEffectTokens
        } else if let rawSideEffectTokens {
            self.sideEffects = sideEffects ?? IREffectSet(effects: rawSideEffectTokens)
            self.rawSideEffectTokens = rawSideEffectTokens
            self.forbiddenSideEffectTokens = nil
        } else {
            self.sideEffects = sideEffects
            self.rawSideEffectTokens = nil
            self.forbiddenSideEffectTokens = nil
        }
        self.duplicateTierTokens = duplicateTierTokens
        self.adaptsEffects = adaptsEffects || adaptsCount > 0
        self.adaptsCount = max(adaptsCount, adaptsEffects ? 1 : 0)
        self.lifetime = lifetime
        self.rawNames = rawNames
        self.allowedWarnings = allowedWarnings
    }

    public var isPure: Bool { sideEffects == .pure }
    public var isEmpty: Bool {
        sideEffects == nil && rawSideEffectTokens == nil && forbiddenSideEffectTokens == nil
            && duplicateTierTokens.isEmpty && !adaptsEffects && adaptsCount == 0
            && lifetime == nil && rawNames.isEmpty && allowedWarnings == 0
    }
    public var isForbidSideEffects: Bool { forbiddenSideEffectTokens != nil }
    public var hasExplicitEffectAnnotation: Bool {
        sideEffects != nil || rawSideEffectTokens != nil || forbiddenSideEffectTokens != nil
    }

    public func effectiveEffects(default defaultSet: IREffectSet = .unannotatedDefault) -> IREffectSet {
        sideEffects ?? defaultSet
    }
}

// MARK: - IR operators and constants

public enum IRUnaryOp: Equatable, Hashable, Sendable, CaseIterable {
    case negate
    case not
    case bitNot
}

public enum IRBinaryOp: Equatable, Hashable, Sendable, CaseIterable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case logicalAnd
    case logicalOr
    case logicalXor
    case bitAnd
    case bitOr
    case bitXor
    case shl
    case shr

    public var symbol: String {
        switch self {
        case .add: return "+"
        case .subtract: return "-"
        case .multiply: return "*"
        case .divide: return "/"
        case .intDivide: return "div"
        case .intModulo: return "mod"
        case .concat: return "++"
        case .equal: return "=="
        case .notEqual: return "!="
        case .lessThan: return "<"
        case .lessThanOrEqual: return "<="
        case .greaterThan: return ">"
        case .greaterThanOrEqual: return ">="
        case .logicalAnd: return "and"
        case .logicalOr: return "or"
        case .logicalXor: return "xor"
        case .bitAnd: return "bitAnd"
        case .bitOr: return "bitOr"
        case .bitXor: return "bitXor"
        case .shl: return "shl"
        case .shr: return "shr"
        }
    }
}

public enum IRConstValue: Equatable, Hashable, Sendable {
    case int(Int64)
    case bool(Bool)
    case string(String)
    case function(String)
}

public indirect enum IRTypeDescriptor: Equatable, Hashable, Sendable {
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
    case selfType
    case custom(String)
    case generic(name: String, args: [IRTypeDescriptor])
    case buffer(IRTypeDescriptor)
    case moveRoot(IRTypeDescriptor)
    case channelHandle(IRTypeDescriptor)
    case pipeControlHandle
    case pendingHandle
    case pointer(IRPointerKind, IRTypeDescriptor)
    case associated(base: IRTypeDescriptor, member: String)
    case tuple([IRTypeDescriptor])
    case function(params: [IRFunctionParamDescriptor], returnType: IRTypeDescriptor, effects: IREffectSet)
    case erasedClosure(params: [IRFunctionParamDescriptor], returnType: IRTypeDescriptor, effects: IREffectSet)
    case invocation(returnType: IRTypeDescriptor, effects: IREffectSet)
    case threadHandle(returnType: IRTypeDescriptor)
    case constant(IRConstValue)
    case reflectDescriptor(IRReflectType)
    case localComposite(IRTypeDescriptor)
    case inferred
}

public struct IRFunctionParamDescriptor: Equatable, Hashable, Sendable {
    public let type: IRTypeDescriptor
    public let isTake: Bool

    public init(type: IRTypeDescriptor, isTake: Bool = false) {
        self.type = type
        self.isTake = isTake
    }
}

// MARK: - Callable signatures and captures

public struct IRCaptureSignature: Equatable, Hashable, Sendable {
    public let index: Int
    public let name: String
    public let type: IRType
    public let isOwnedMove: Bool

    public init(index: Int, name: String, type: IRType, isOwnedMove: Bool = false) {
        self.index = index
        self.name = name
        self.type = type
        self.isOwnedMove = isOwnedMove
    }
}

public struct IRFunctionSignature: Equatable, Hashable, Sendable {
    public let params: [IRType]
    public let paramIsTake: [Bool]
    public let returnType: IRType
    public let effects: IREffectSet
    public let captures: [IRCaptureSignature]

    public init(
        params: [IRType],
        paramIsTake: [Bool]? = nil,
        returnType: IRType,
        effects: IREffectSet = .unannotatedDefault,
        captures: [IRCaptureSignature] = []
    ) {
        self.params = params
        if let paramIsTake, paramIsTake.count == params.count {
            self.paramIsTake = paramIsTake
        } else {
            self.paramIsTake = params.map {
                if case .pointer(.single, _) = $0 { return true }
                return false
            }
        }
        self.returnType = returnType
        self.effects = effects
        self.captures = captures
    }
}

// MARK: - Invocation descriptor (IR-native)

public struct IRInvocationArgDescriptor: Equatable, Hashable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let access: String
    public let isMutable: Bool
    public let isTransferred: Bool

    public init(
        name: String,
        type: IRTypeDescriptor,
        access: String,
        isMutable: Bool,
        isTransferred: Bool
    ) {
        self.name = name
        self.type = type
        self.access = access
        self.isMutable = isMutable
        self.isTransferred = isTransferred
    }
}

public struct IRInvocationDescriptor: Equatable, Hashable, Sendable {
    public let targetCanonicalName: String
    public let targetDisplayName: String
    public let args: [IRInvocationArgDescriptor]
    public let returnType: IRTypeDescriptor
    public let annotations: IRAnnotations
    public let effectiveEffects: IREffectSet
    public let containsLocalAccess: Bool

    public var isPure: Bool { effectiveEffects.isPure }

    public init(
        targetCanonicalName: String,
        targetDisplayName: String,
        args: [IRInvocationArgDescriptor],
        returnType: IRTypeDescriptor,
        annotations: IRAnnotations,
        effectiveEffects: IREffectSet,
        containsLocalAccess: Bool
    ) {
        self.targetCanonicalName = targetCanonicalName
        self.targetDisplayName = targetDisplayName
        self.args = args
        self.returnType = returnType
        self.annotations = annotations
        self.effectiveEffects = effectiveEffects
        self.containsLocalAccess = containsLocalAccess
    }

    public var fingerprint: String {
        let argStr = args.map {
            "\($0.name):\($0.type.mangledName):\($0.access):\($0.isMutable):\($0.isTransferred)"
        }.joined(separator: ",")
        let effStr: String
        if effectiveEffects.isPure {
            effStr = "@Pure"
        } else if effectiveEffects.isContained {
            effStr = "@Contained"
        } else {
            effStr = "@\(effectiveEffects.names.joined(separator: "+"))"
        }
        return "\(targetCanonicalName)(\(argStr))->\(returnType.mangledName)\(effStr)"
    }
}
