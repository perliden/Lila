// ASTTypesAndEffects.swift
//
// Core LILA type representations (`LilaType`, `LilaConstValue`), pointer/borrow
// kinds, reflection descriptors, effects, annotations, and strictness levels.

import Foundation

/// Canonical module and symbol names for built-in standard library primitives.
public enum LilaStdlibNames {
    public static let root = "std"
    public static let prelude = "std.prelude"
    public static let array = "std.collections.Array"
    public static let fixedArray = "std.collections.FixedArray"
    public static let slice = "std.collections.Slice"
    public static let mutSlice = "std.collections.MutSlice"
    public static let moveSlice = "std.collections.MoveSlice"
    public static let takeMove = "std.collections.takeMove"
    public static let consumeEachView = "std.collections.consumeEachView"
    public static let contiguous = "std.collections.Contiguous"
    public static let mutContiguous = "std.collections.MutContiguous"
    public static let iterator = "std.collections.Iterator"
    public static let iterFn = "std.collections.iter"
    public static let iterMutFn = "std.collections.iterMut"
    public static let range = "std.ranges.Range"
    public static let closedRange = "std.ranges.ClosedRange"
    public static let stringSlice = "std.string.StringSlice"
    public static let formattable = "std.string.Formattable"
    public static let stringBuilder = "std.string.StringBuilder"
    public static let formatFormattable = "std.string.__formatFormattable"
    public static let formatFormattableBorrow = "std.string.__formatFormattableBorrow"
    public static let formatStructural = "std.string.__formatStructural"
    public static let formatStructuralBorrow = "std.string.__formatStructuralBorrow"
    public static let fmtDebugQuoted = "std.string.__fmtDebugQuoted"
    public static let fmtDebugQuotedBorrow = "std.string.__fmtDebugQuotedBorrow"
    public static let formatRuntimeRoots: [String] = [
        formattable,
        stringBuilder,
        formatFormattable,
        formatFormattableBorrow,
        formatStructural,
        formatStructuralBorrow,
        fmtDebugQuoted,
        fmtDebugQuotedBorrow,
        "std.string.__fmtDebugQuoteString",
    ]
    public static let fsError = "std.fs.FsError"
    public static let threadsPrefix = "std.threads."
    public static let threadsLaunch = "std.threads.launch"
    public static let threadsJoin = "std.threads.join"
    public static let assertPanic = "std.assert.panic"
    public static let channelsPrefix = "std.channels."
    public static let channelsSendResult = "std.channels.SendResult"
    public static let channelsTrySendResult = "std.channels.TrySendResult"
    public static let channelsRecvResult = "std.channels.RecvResult"
    public static let channelsTryRecvResult = "std.channels.TryRecvResult"
    public static let channelsResultUnionNames: Set<String> = [
        channelsSendResult, channelsTrySendResult, channelsRecvResult, channelsTryRecvResult,
    ]
    public static let oneShotSender = "std.channels.oneshot.OneShotSender"
    public static let oneShotReceiver = "std.channels.oneshot.OneShotReceiver"
    public static let oneShotRecv = "std.channels.oneshot.recv"
    public static let channelSender = "std.channels.channel.Sender"
    public static let channelReceiver = "std.channels.channel.Receiver"
    public static let channelCloseReceiver = "std.channels.channel.closeReceiver"
    public static let mpscSender = "std.channels.mpsc.MpscSender"
    public static let mpscReceiver = "std.channels.mpsc.MpscReceiver"
    public static let mpscCloseReceiver = "std.channels.mpsc.closeReceiver"
    public static let mpmcSender = "std.channels.mpmc.MpmcSender"
    public static let mpmcReceiver = "std.channels.mpmc.MpmcReceiver"
    public static let mpmcSplitReceiver = "std.channels.mpmc.splitReceiver"
    public static let mpmcCloseReceiver = "std.channels.mpmc.closeReceiver"
    public static let channelReceiverTypeNames: Set<String> = [
        oneShotReceiver, channelReceiver, mpscReceiver, mpmcReceiver,
    ]
    public static let channelReceiverTeardownFunctions: Set<String> = [
        channelCloseReceiver, mpscCloseReceiver, mpmcCloseReceiver, mpmcSplitReceiver,
    ]
    public static let parallelPipePrefix = "std.parallel.pipe."
    public static let pipeType = "std.parallel.pipe.Pipe"
    public static let pipeControlType = "std.parallel.pipe.PipeControl"
    public static let pipeCombinatorFunctions: Set<String> = [
        parallelPipePrefix + "from",
        parallelPipePrefix + "fromReceiver",
        parallelPipePrefix + "stage",
        parallelPipePrefix + "filterMap",
        parallelPipePrefix + "flatMap",
        parallelPipePrefix + "rebatch",
        parallelPipePrefix + "stageIO",
        parallelPipePrefix + "collect",
        parallelPipePrefix + "takeN",
        parallelPipePrefix + "forEach",
        parallelPipePrefix + "toReceiver",
    ]
    public static let parallelModule = "std.parallel"
    public static let parallelPrefix = "std.parallel."
    public static let pendingType = "std.parallel.Pending"
    public static let parallelOffload = "std.parallel.offload"
    public static let parallelJoin2 = "std.parallel.join2"
    public static let parallelJoin3 = "std.parallel.join3"
    public static let parallelJoin4 = "std.parallel.join4"
    public static let parallelInvocationTakeComptimeFunctions: Set<String> = [
        parallelOffload,
        parallelJoin2,
        parallelJoin3,
        parallelJoin4,
    ]

    public static let deque = "std.collections.Deque"
    public static let set = "std.collections.Set"
    public static let map = "std.collections.Map"

    public static func isDirectStdParallelSymbol(_ name: String) -> Bool {
        name.hasPrefix(parallelPrefix) && !name.hasPrefix(parallelPipePrefix)
    }
}

/// Built-in compile-time ambient side-effect categories in hierarchical order.
public enum LilaEffect: String, Equatable, Hashable, Sendable, CaseIterable {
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

    public init?(sourceName: String) {
        self.init(rawValue: sourceName)
    }

    public init?(reflectVariantName: String) {
        // `reflectVariantName` is the single source of truth; a new case's exhaustive
        // switch there forces its reflection name to be defined before this resolves it.
        guard let effect = Self.allCases.first(where: { $0.reflectVariantName == reflectVariantName }) else {
            return nil
        }
        self = effect
    }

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

    public var effectSet: LilaEffectSet {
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

/// Bitmask set of permitted side-effect categories with hierarchical subset checks
/// and canonical formatting.
///
/// Bit 0 (`localMutation`) is internal so that:
/// - `Pure` is `0` (`[]`),
/// - `Contained` is `{localMutation}` (`1 << 0`),
/// - every ambient effect set includes `localMutation`,
/// collapsing purity and effect subtyping into a single `actual.isSubset(of: allowed)` check.
/// Domain masks (`io`, `outside`, `channels`, `sync`, `concurrency`, `blocking`, `globals`,
/// `allAmbient`) exclude `localMutation` so forbidden-mask checks operate purely on ambient bits.
public struct LilaEffectSet: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let localMutation = LilaEffectSet(rawValue: 1 << 0)
    public static let ioConsole     = LilaEffectSet(rawValue: 1 << 1)
    public static let ioFileSystem  = LilaEffectSet(rawValue: 1 << 2)
    public static let ioNetwork     = LilaEffectSet(rawValue: 1 << 3)
    public static let environment   = LilaEffectSet(rawValue: 1 << 4)
    public static let time          = LilaEffectSet(rawValue: 1 << 5)
    public static let random        = LilaEffectSet(rawValue: 1 << 6)
    public static let channelsSend  = LilaEffectSet(rawValue: 1 << 7)
    public static let channelsRecv  = LilaEffectSet(rawValue: 1 << 8)
    public static let threads       = LilaEffectSet(rawValue: 1 << 9)
    public static let syncRead      = LilaEffectSet(rawValue: 1 << 10)
    public static let syncWrite     = LilaEffectSet(rawValue: 1 << 11)
    public static let blocking      = LilaEffectSet(rawValue: 1 << 12)
    public static let globalsRead   = LilaEffectSet(rawValue: 1 << 13)
    public static let globalsWrite  = LilaEffectSet(rawValue: 1 << 14)

    public static let pure: LilaEffectSet        = []
    public static let contained: LilaEffectSet   = [.localMutation]

    public static let io: LilaEffectSet          = [.ioConsole, .ioFileSystem, .ioNetwork]
    public static let outside: LilaEffectSet     = [.io, .environment, .time, .random]
    public static let channels: LilaEffectSet    = [.channelsSend, .channelsRecv]
    public static let sync: LilaEffectSet        = [.syncRead, .syncWrite]
    public static let concurrency: LilaEffectSet = [.channels, .threads, .sync]
    public static let globals: LilaEffectSet     = [.globalsRead, .globalsWrite]
    public static let allAmbient: LilaEffectSet  = [.outside, .concurrency, .blocking, .globals]
    public static let all: LilaEffectSet         = [.localMutation, .allAmbient]

    // Shared built-in forbidden-effect masks and defaults defining LILA's unified ceiling model.
    public static let unannotatedForbidden: LilaEffectSet = .globals
    public static let unannotatedDefault: LilaEffectSet = forbidding(.unannotatedForbidden)
    public static let pureReadConditionForbidden: LilaEffectSet = [.globalsWrite, .sync]
    public static let sharedGlobalBorrowForbidden: LilaEffectSet = .globalsWrite
    public static let exclusiveGlobalBorrowForbidden: LilaEffectSet = .globals
    public static let synchronizedObjectForbidden: LilaEffectSet = [.globals, .blocking, .threads, .sync]
    public static let synchronizedObjectCeiling: LilaEffectSet = forbidding(.synchronizedObjectForbidden)

    public static func forbidding(_ forbidden: LilaEffectSet) -> LilaEffectSet {
        all.subtracting(forbidden.ambientOnly)
    }

    public static func normalizedAmbient(_ mask: LilaEffectSet) -> LilaEffectSet {
        mask.ambientOnly.isEmpty ? mask : mask.union(.localMutation)
    }

    public var isPure: Bool { self == .pure }
    public var isContained: Bool { self == .contained }
    public var ambientOnly: LilaEffectSet { subtracting(.localMutation) }
    public var hasAmbientEffects: Bool { !ambientOnly.isEmpty }

    public func violatesForbiddenMask(_ forbidden: LilaEffectSet) -> Bool {
        !intersection(forbidden).isEmpty
    }

    public func satisfiesForbiddenMask(_ forbidden: LilaEffectSet) -> Bool {
        !violatesForbiddenMask(forbidden)
    }

    public init(effects: some Sequence<LilaEffect>) {
        var mask: LilaEffectSet = []
        for eff in effects {
            mask.formUnion(eff.effectSet)
        }
        self = Self.normalizedAmbient(mask)
    }

    public func permits(_ required: LilaEffect) -> Bool {
        isSuperset(of: required.effectSet)
    }

    public var permitsGlobalsWrite: Bool { violatesForbiddenMask(.sharedGlobalBorrowForbidden) }
    public var hasAnyGlobals: Bool { violatesForbiddenMask(.exclusiveGlobalBorrowForbidden) }

    public func isStrictSubset(of other: LilaEffectSet) -> Bool {
        isSubset(of: other) && self != other
    }

    public var canonicalEffects: [LilaEffect] {
        var result: [LilaEffect] = []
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
        if contains(.blocking) {
            result.append(.blocking)
        }
        if isSuperset(of: .globals) {
            result.append(.globals)
        } else {
            if contains(.globalsRead) { result.append(.globalsRead) }
            if contains(.globalsWrite) { result.append(.globalsWrite) }
        }
        return result
    }

    /// Canonical non-umbrella `Outside` members, collapsing a complete `IO` umbrella.
    private func canonicalOutsideEffects() -> [LilaEffect] {
        var result: [LilaEffect] = []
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

    /// Canonical non-umbrella `Concurrency` members, collapsing `Channels` and `Sync`.
    private func canonicalConcurrencyEffects() -> [LilaEffect] {
        var result: [LilaEffect] = []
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

    public var names: [String] {
        canonicalEffects.map(\.displayName)
    }

    public var description: String { canonicalString }

    public var reflectSideEffectVariantNames: [String] {
        if isPure { return ["Pure"] }
        if isContained { return ["Contained"] }
        return canonicalEffects.map(\.reflectVariantName)
    }
}

/// A declaration-local `@lifetime(...)` source entry (`param`, `mut param`, `copy param`, or `immortal`).
public struct LilaLifetimeSource: Equatable, Hashable, Sendable {
    public let isMutable: Bool
    public let isCopy: Bool
    public let isImmortal: Bool
    public let paramName: String

    public init(
        isMutable: Bool = false,
        isCopy: Bool = false,
        isImmortal: Bool = false,
        paramName: String
    ) {
        self.isMutable = isMutable
        self.isCopy = isCopy
        self.isImmortal = isImmortal
        self.paramName = paramName
    }

    public static let immortal = LilaLifetimeSource(isImmortal: true, paramName: "immortal")

    public var description: String {
        if isImmortal { return "immortal" }
        if isCopy { return "copy \(paramName)" }
        return isMutable ? "mut \(paramName)" : paramName
    }
}

/// Explicit effect contract on a behavioral typespec requirement.
/// An unannotated requirement has a `nil` constraint (effect-agnostic).
public struct LilaEffectConstraint: Equatable, Hashable, Sendable {
    public let effects: LilaEffectSet

    public var isPure: Bool { effects.isPure }

    public init(effects: LilaEffectSet) {
        self.effects = effects
    }

    public func intersecting(_ other: LilaEffectConstraint) -> LilaEffectConstraint {
        LilaEffectConstraint(effects: effects.intersection(other.effects))
    }

    public func unioning(_ other: LilaEffectConstraint) -> LilaEffectConstraint {
        LilaEffectConstraint(effects: effects.union(other.effects))
    }
}

/// Canonical warning-level diagnostic IDs accepted by `@allow(...)`.
/// Case order is deterministic and used for diagnostic listings.
public enum LilaWarningID: String, CaseIterable, Equatable, Hashable, Sendable {
    // Always-warning IDs (suppressible in all applicable modes, including `laborious`)
    case trappingNumericConversion
    case broadEffects
    case nestedNonCapturingFunction
    case redundantEffects
    case debugPrintInRelease
    case whereShadowing

    // Escalating IDs (suppressible when Warning in `easy`/`moderate`; NOT when Error in `laborious`)
    case unusedLocal
    case unusedParameter
    case discardedResult
    case unusedOpen
    case unnecessaryMutability
    case missingDocumentation
    case implicitNewtypeConversion
    case missingEffects

    public static let allValidIDs: [String] = allCases.map(\.rawValue)

    public enum ParseResult: Equatable, Sendable {
        case warning(LilaWarningID)
        case errorOnly(String)
        case renamed(String, to: String)
        case unknown(String)
    }

    public static func parseAllowID(_ raw: String) -> ParseResult {
        switch raw {
        case "missingSideEffects":
            return .renamed(raw, to: "missingEffects")
        case "broadSideEffects":
            return .renamed(raw, to: "broadEffects")
        case "redundantSideEffects":
            return .renamed(raw, to: "redundantEffects")
        default:
            break
        }
        if raw == "tryForbidden" || raw == "unexaminedResult" {
            return .errorOnly(raw)
        }
        if let id = LilaWarningID(rawValue: raw) {
            return .warning(id)
        }
        return .unknown(raw)
    }

    fileprivate var bitMask: UInt32 {
        switch self {
        case .trappingNumericConversion: return 1 << 0
        case .broadEffects: return 1 << 1
        case .nestedNonCapturingFunction: return 1 << 2
        case .redundantEffects: return 1 << 3
        case .debugPrintInRelease: return 1 << 4
        case .whereShadowing: return 1 << 5
        case .unusedLocal: return 1 << 6
        case .unusedParameter: return 1 << 7
        case .discardedResult: return 1 << 8
        case .unusedOpen: return 1 << 9
        case .unnecessaryMutability: return 1 << 10
        case .missingDocumentation: return 1 << 11
        case .implicitNewtypeConversion: return 1 << 12
        case .missingEffects: return 1 << 13
        }
    }
}

/// Compact deterministic bitset of `@allow(...)` warning IDs.
public struct LilaAllowedWarnings: Equatable, Hashable, Sendable {
    public var rawValue: UInt32

    public static let empty = LilaAllowedWarnings(rawValue: 0)

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public init(_ ids: [LilaWarningID]) {
        var bits: UInt32 = 0
        for id in ids {
            bits |= id.bitMask
        }
        self.rawValue = bits
    }

    public var isEmpty: Bool {
        rawValue == 0
    }

    public func contains(_ id: LilaWarningID) -> Bool {
        (rawValue & id.bitMask) != 0
    }

    public func inserting(_ id: LilaWarningID) -> LilaAllowedWarnings {
        LilaAllowedWarnings(rawValue: rawValue | id.bitMask)
    }

    public mutating func insert(_ id: LilaWarningID) {
        rawValue |= id.bitMask
    }

    public func union(_ other: LilaAllowedWarnings) -> LilaAllowedWarnings {
        LilaAllowedWarnings(rawValue: rawValue | other.rawValue)
    }

    public mutating func formUnion(_ other: LilaAllowedWarnings) {
        rawValue |= other.rawValue
    }

    public var sortedIDs: [LilaWarningID] {
        LilaWarningID.allCases.filter { contains($0) }
    }
}

/// Annotations attached to a function, object, member, or function type.
public struct LilaAnnotations: Equatable, Hashable, Sendable {
    public let sideEffects: LilaEffectSet?
    public let rawSideEffectTokens: [LilaEffect]?
    public let forbiddenSideEffectTokens: [LilaEffect]?
    public let duplicateTierTokens: [String]
    /// `@effects(<Base>, Adapts)` modifier. `sideEffects` always stores the explicit base set.
    public let adaptsEffects: Bool
    /// Number of `Adapts` tokens seen (used for duplicate warning diagnostics).
    public let adaptsCount: Int
    public let lifetime: [LilaLifetimeSource]?
    public let rawNames: [String]
    /// Compile-time `@allow(...)` warning suppressions. Excluded from `rawNames`
    /// so `reflect.annotations` / `reflect.hasAnnotation` never expose `"allow"`.
    public let allowedWarnings: LilaAllowedWarnings

    public static let empty = LilaAnnotations()

    public init(
        sideEffects: LilaEffectSet? = nil,
        rawSideEffectTokens: [LilaEffect]? = nil,
        forbiddenSideEffectTokens: [LilaEffect]? = nil,
        duplicateTierTokens: [String] = [],
        adaptsEffects: Bool = false,
        adaptsCount: Int = 0,
        lifetime: [LilaLifetimeSource]? = nil,
        rawNames: [String] = [],
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        // Keep the canonical mask and parser-only ordered tokens paired: a synthetic
        // annotation carrying only raw tokens still declares explicit effects.
        if let forbiddenSideEffectTokens {
            self.sideEffects = sideEffects ?? LilaEffectSet.forbidding(LilaEffectSet(effects: forbiddenSideEffectTokens))
            self.rawSideEffectTokens = nil
            self.forbiddenSideEffectTokens = forbiddenSideEffectTokens
        } else if let rawSideEffectTokens {
            self.sideEffects = sideEffects ?? LilaEffectSet(effects: rawSideEffectTokens)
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

    public var isPure: Bool {
        sideEffects == .pure
    }

    public var hasNonAllowAnnotations: Bool {
        sideEffects != nil
            || rawSideEffectTokens != nil
            || forbiddenSideEffectTokens != nil
            || !duplicateTierTokens.isEmpty
            || adaptsEffects
            || adaptsCount > 0
            || lifetime != nil
            || !rawNames.isEmpty
    }

    public var isEmpty: Bool {
        !hasNonAllowAnnotations && allowedWarnings.isEmpty
    }

    public func mergingAllowedWarnings(_ extra: LilaAllowedWarnings) -> LilaAnnotations {
        guard !extra.isEmpty else { return self }
        return LilaAnnotations(
            sideEffects: sideEffects,
            rawSideEffectTokens: rawSideEffectTokens,
            forbiddenSideEffectTokens: forbiddenSideEffectTokens,
            duplicateTierTokens: duplicateTierTokens,
            adaptsEffects: adaptsEffects,
            adaptsCount: adaptsCount,
            lifetime: lifetime,
            rawNames: rawNames,
            allowedWarnings: allowedWarnings.union(extra)
        )
    }

    public var isForbidSideEffects: Bool {
        forbiddenSideEffectTokens != nil
    }

    public var hasExplicitEffectAnnotation: Bool {
        sideEffects != nil || rawSideEffectTokens != nil || forbiddenSideEffectTokens != nil
    }

    /// Canonical spelling for the `@effects(...)` argument list.
    public var canonicalSideEffectsArgument: String? {
        guard let sideEffects else { return nil }
        return adaptsEffects ? "\(sideEffects.canonicalString), Adapts" : sideEffects.canonicalString
    }

    public var typespecEffectConstraint: LilaEffectConstraint? {
        guard hasExplicitEffectAnnotation else { return nil }
        return LilaEffectConstraint(effects: effectiveEffects(default: .contained))
    }

    public var declaredOutsideUmbrella: Bool {
        rawSideEffectTokens?.contains(.outside) == true
    }

    public var declaredConcurrencyUmbrella: Bool {
        rawSideEffectTokens?.contains(.concurrency) == true
    }

    public func effectiveEffects(default defaultSet: LilaEffectSet = .unannotatedDefault) -> LilaEffectSet {
        sideEffects ?? defaultSet
    }
}

/// Compile-time strictness profile governing diagnostic severities and explicitness checks.
public enum LilaStrictnessLevel: String, Equatable, Hashable, Sendable, CaseIterable, Comparable {
    case easy
    case moderate
    case laborious

    public static func < (lhs: LilaStrictnessLevel, rhs: LilaStrictnessLevel) -> Bool {
        switch (lhs, rhs) {
        case (.easy, .moderate), (.easy, .laborious), (.moderate, .laborious):
            return true
        case (.easy, .easy), (.moderate, .moderate), (.laborious, .laborious),
             (.moderate, .easy), (.laborious, .easy), (.laborious, .moderate):
            return false
        }
    }
}

/// Compilation build mode controlling debug-only helpers such as `Debug.println(...)`.
public enum LilaBuildMode: String, Equatable, Hashable, Sendable, CaseIterable {
    case debug
    case release
}

/// Returns `true` when an attached documentation comment contains at least one non-whitespace character.
public func isNonEmptyLilaDocComment(_ doc: String?) -> Bool {
    guard let doc else { return false }
    return doc.contains(where: { !$0.isWhitespace })
}

/// Compile-time-only descriptor types returned by `reflect.*`.
public enum LilaReflectType: Equatable, Hashable, Sendable {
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

/// Semantic borrow kind shared by temporary `view T` / `mut T` borrows today and
/// future extensions.
enum LilaBorrowKind: Equatable, Hashable, Sendable {
    /// Non-owning read-only borrow (multiple simultaneous readers permitted).
    case shared
    /// Non-owning exclusive mutable borrow (single active writer).
    case exclusive
}

/// Access multiplicity, mutability, and lifetime category of a LILA pointer type.
public enum LilaPointerKind: Equatable, Hashable, Sendable {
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

    /// Maps temporary `view` / `mut` borrow kinds onto the unified borrow model (`nil` for heap pointers).
    var borrowKind: LilaBorrowKind? {
        switch self {
        case .local(false): return .shared
        case .local(true): return .exclusive
        case .single, .multiple, .sync: return nil
        }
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

public indirect enum LilaType: Equatable, Hashable, Sendable {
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
    case generic(name: String, args: [LilaType])
    case buffer(LilaType)
    /// Stdlib-private shared, thread-safe move-root buffer handle carrying `T` metadata.
    case moveRoot(LilaType)
    /// Stdlib-private opaque channel endpoint handle carrying the monomorphized element type metadata.
    case channelHandle(LilaType)
    /// Stdlib-private opaque pipeline cancellation/trap control handle.
    case pipeControlHandle
    /// Stdlib-private opaque `std.parallel.Pending<R>` task handle.
    case pendingHandle
    case pointer(LilaPointerKind, LilaType)
    case associated(base: LilaType, member: String)
    /// Positional tuple type `(T1, T2, ...)` (arity ≥ 2).
    case tuple([LilaType])
    /// First-class plain non-capturing function pointer type: `(P1, P2) -> R` with declared effect permissions.
    case function(params: [LilaFunctionParam], returnType: LilaType, effects: LilaEffectSet)
    /// Explicitly type-erased closure pointee type used inside `single const ptr (P...) -> R` and `view (P...) -> R`.
    case erasedClosure(params: [LilaFunctionParam], returnType: LilaType, effects: LilaEffectSet)
    /// Deferred invocation type: `[@effects(...)] Invocation<R>`.
    case invocation(returnType: LilaType, effects: LilaEffectSet)
    /// Launched thread handle type: `LiThreadHandle<R>`.
    case threadHandle(returnType: LilaType)
    /// Compile-time (non-type) generic argument, e.g. the `16` in `Array<Int, 16>`
    /// or the `ascending` in `sort<Int, ascending>`. Participates in type identity.
    case constant(LilaConstValue)
    /// Compile-time-only reflection descriptor type (never valid at runtime).
    case reflectDescriptor(LilaReflectType)
    /// Explicit `local <CompositeType>` type annotation (`local Slice<T>`, `local StringSlice`).
    case localComposite(LilaType)
    /// Placeholder type for an omitted parameter or return type inside a `where` module (resolved by type inference).
    case inferred

    public static func function(params: [LilaFunctionParam], returnType: LilaType) -> LilaType {
        .function(params: params, returnType: returnType, effects: .unannotatedDefault)
    }

    public static func function(paramTypes: [LilaType], returnType: LilaType, effects: LilaEffectSet = .unannotatedDefault) -> LilaType {
        .function(params: paramTypes.map { LilaFunctionParam(type: $0) }, returnType: returnType, effects: effects)
    }

    public static func invocation(returnType: LilaType) -> LilaType {
        .invocation(returnType: returnType, effects: .unannotatedDefault)
    }

    public func anyChild(_ predicate: (LilaType) throws -> Bool) rethrows -> Bool {
        switch self {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return false
        case .pointer(_, let inner), .localComposite(let inner), .buffer(let inner), .moveRoot(let inner), .channelHandle(let inner):
            return try predicate(inner)
        case .generic(_, let args):
            return try args.contains(where: predicate)
        case .tuple(let elements):
            return try elements.contains(where: predicate)
        case .function(let params, let returnType, _), .erasedClosure(let params, let returnType, _):
            return try params.contains(where: { try predicate($0.type) }) || predicate(returnType)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return try predicate(returnType)
        case .associated(let base, _):
            return try predicate(base)
        }
    }

    public func forEachChild(_ body: (LilaType) throws -> Void) rethrows {
        switch self {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            break
        case .pointer(_, let inner), .localComposite(let inner), .buffer(let inner), .moveRoot(let inner), .channelHandle(let inner):
            try body(inner)
        case .generic(_, let args):
            for arg in args { try body(arg) }
        case .tuple(let elements):
            for element in elements { try body(element) }
        case .function(let params, let returnType, _), .erasedClosure(let params, let returnType, _):
            for param in params { try body(param.type) }
            try body(returnType)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            try body(returnType)
        case .associated(let base, _):
            try body(base)
        }
    }

    public func mapChildren(_ transform: (LilaType) throws -> LilaType) rethrows -> LilaType {
        switch self {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return self
        case .pointer(let kind, let pointee):
            return .pointer(kind, try transform(pointee))
        case .localComposite(let inner):
            return .localComposite(try transform(inner))
        case .buffer(let elem):
            return .buffer(try transform(elem))
        case .moveRoot(let elem):
            return .moveRoot(try transform(elem))
        case .channelHandle(let elem):
            return .channelHandle(try transform(elem))
        case .generic(let name, let args):
            return .generic(name: name, args: try args.map(transform))
        case .tuple(let elements):
            return .tuple(try elements.map(transform))
        case .function(let params, let returnType, let effects):
            return .function(
                params: try params.map { LilaFunctionParam(type: try transform($0.type), isTake: $0.isTake) },
                returnType: try transform(returnType),
                effects: effects
            )
        case .erasedClosure(let params, let returnType, let effects):
            return .erasedClosure(
                params: try params.map { LilaFunctionParam(type: try transform($0.type), isTake: $0.isTake) },
                returnType: try transform(returnType),
                effects: effects
            )
        case .invocation(let returnType, let effects):
            return .invocation(returnType: try transform(returnType), effects: effects)
        case .threadHandle(let returnType):
            return .threadHandle(returnType: try transform(returnType))
        case .associated(let base, let member):
            return .associated(base: try transform(base), member: member)
        }
    }
}

/// Parameter descriptor inside a first-class function type `(take? T, ...) -> R`.
/// Concrete `single (const | mut) ptr` parameters must be written with `take`;
/// bare single-pointer parameters are rejected by pointer validation.
public struct LilaFunctionParam: Equatable, Hashable, Sendable {
    public let type: LilaType
    public let isTake: Bool

    public init(type: LilaType, isTake: Bool = false) {
        self.type = type
        self.isTake = isTake
    }

    public var descriptionName: String {
        isTake ? "take \(type.descriptionName)" : type.descriptionName
    }

    public var mangledName: String {
        isTake ? "take:\(type.mangledName)" : type.mangledName
    }
}

/// Receiver tier of a `Callable*` typespec bound or synthesized unboxed callable.
public enum CallableTier: String, Equatable, Hashable, Sendable, Codable {
    case call
    case mut
    case once

    /// Subsumption rank: a concrete callable of rank `r` satisfies a bound of rank `q` iff `r <= q`.
    public var rank: Int {
        switch self {
        case .call: return 0
        case .mut: return 1
        case .once: return 2
        }
    }

    public var displayName: String {
        switch self {
        case .call: return "Callable"
        case .mut: return "CallableMut"
        case .once: return "CallableOnce"
        }
    }
}

/// A compile-time value usable as a non-type generic argument.
public enum LilaConstValue: Equatable, Hashable, Sendable {
    case int(Int64)
    case bool(Bool)
    case string(String)
    /// A named, non-generic function, identified by its canonical name.
    case function(String)
}

extension LilaType {
    /// Built-in primitive and alias type names that cannot be redefined.
    public static let builtInTypeNames: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64",
        "UInt8", "UInt16", "UInt32", "UInt64",
        "Float", "Float32", "Float64",
        "String", "Bool", "Void", "Self",
        "Invocation", "LiThreadHandle", "ReflectType", "ReflectPointerAccess", "ReflectParamAccess", "ReflectSideEffect",
        "Result", "Optional",
    ]

    /// Built-in sealed numeric and value-capability typespec names that cannot be redefined.
    public static let builtInTypespecNames: Set<String> = [
        "SignedInt", "UnsignedInt", "Integer", "FloatingPoint", "Number",
        "Equatable", "Comparable", "Hashable",
        "Escapable", "Copyable", "NoDeinit", "Frozen",
        "Callable", "CallableMut", "CallableOnce",
    ]

    /// Maps a type name as written in source to its AST representation.
    /// `Int` is an alias for `Int64` and `Float` is an alias for `Float64`.
    public init(name: String) {
        switch name {
        case "Int8": self = .int8
        case "Int16": self = .int16
        case "Int32": self = .int32
        case "Int64", "Int": self = .int64
        case "UInt8": self = .uint8
        case "UInt16": self = .uint16
        case "UInt32": self = .uint32
        case "UInt64": self = .uint64
        case "Float32": self = .float32
        case "Float64", "Float": self = .float64
        case "String": self = .string
        case "Bool": self = .bool
        case "Void": self = .void
        case "Self": self = .selfType
        case "ReflectType": self = .reflectDescriptor(.typeInfo)
        default: self = .custom(name)
        }
    }

    /// Canonical user-friendly name of the type for error messages and documentation.
    public var descriptionName: String {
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
        case .selfType: return "Self"
        case .custom(let name):
            return Self.displayName(forStoredTypeName: name)
        case .generic(let name, let args):
            return "\(Self.displayName(forStoredTypeName: name))<\(args.map(\.descriptionName).joined(separator: ", "))>"
        case .buffer(let elem):
            return "Array<\(elem.descriptionName)>"
        case .moveRoot(let elem):
            return "MoveRoot<\(elem.descriptionName)>"
        case .channelHandle(let elem):
            return "ChannelHandle<\(elem.descriptionName)>"
        case .pipeControlHandle:
            return "__PipeControlHandle"
        case .pendingHandle:
            return "__PendingHandle"
        case .pointer(let kind, let pointee):
            if kind.isLocal, case .pointer = pointee {
                return "\(kind.modifierDescription) (\(pointee.descriptionName))"
            }
            return "\(kind.modifierDescription) \(pointee.descriptionName)"
        case .associated(let base, let member):
            return "\(base.descriptionName).\(member)"
        case .tuple(let elements):
            return "(\(elements.map(\.descriptionName).joined(separator: ", ")))"
        case .function(let params, let returnType, let effects),
             .erasedClosure(let params, let returnType, let effects):
            let sig = "(\(params.map(\.descriptionName).joined(separator: ", "))) -> \(returnType.descriptionName)"
            return Self.formatEffectPrefix(effects: effects, base: sig)
        case .invocation(let returnType, let effects):
            let base = "Invocation<\(returnType.descriptionName)>"
            return Self.formatEffectPrefix(effects: effects, base: base)
        case .threadHandle(let returnType):
            return "LiThreadHandle<\(returnType.descriptionName)>"
        case .constant(let value):
            switch value {
            case .int(let v): return String(v)
            case .bool(let b): return b ? "true" : "false"
            case .string(let s): return "\"\(s)\""
            case .function(let name): return Self.displayName(forStoredTypeName: name)
            }
        case .reflectDescriptor(let r):
            return r.descriptionName
        case .localComposite(let inner):
            return "local \(inner.descriptionName)"
        case .inferred:
            return "<inferred>"
        }
    }

    /// Renders a type name stored in a `LilaType` value in canonical user-facing form.
    /// Runtime erasure and monomorphization sometimes store mangled nominal names in
    /// `.custom`; decode them here so diagnostics never expose `__mono`, `__Tuple`,
    /// `__Buffer$`, or internal pointer tag spellings.
    static func displayName(forStoredTypeName raw: String) -> String {
        guard let decoded = decodeStoredTypeName(raw) else { return raw }
        return decoded
    }

    private static func decodeStoredTypeName(_ raw: String) -> String? {
        if raw.hasPrefix("__Tuple<") {
            guard let (args, rest) = splitAngleList(raw, prefix: "__Tuple<"), rest.isEmpty else { return nil }
            return "(\(args.map(displayName(forStoredTypeName:)).joined(separator: ", ")))"
        }
        if raw.hasPrefix("__Buffer$") {
            let inner = String(raw.dropFirst("__Buffer$".count))
            return "Array<\(displayName(forStoredTypeName: inner))>"
        }
        if raw.hasPrefix("__MoveRoot$") {
            let inner = String(raw.dropFirst("__MoveRoot$".count))
            return "MoveRoot<\(displayName(forStoredTypeName: inner))>"
        }
        if raw.hasPrefix("__ChannelHandle$") {
            let inner = String(raw.dropFirst("__ChannelHandle$".count))
            return "ChannelHandle<\(displayName(forStoredTypeName: inner))>"
        }
        if raw.hasPrefix("Local<") {
            guard let (args, rest) = splitAngleList(raw, prefix: "Local<"), rest.isEmpty, args.count == 1 else { return nil }
            return "local \(displayName(forStoredTypeName: args[0]))"
        }
        let pointerTags: [(String, String)] = [
            ("SingleConstPtr<", "single const ptr "),
            ("SingleMutPtr<", "single mut ptr "),
            ("MultipleConstPtr<", "multiple const ptr "),
            ("MultipleMutPtr<", "link "),
            ("SyncConstPtr<", "sync const ptr "),
            ("SyncMutPtr<", "sync mut ptr "),
            ("View<", "view "),
            ("Mut<", "mut "),
        ]
        for (prefix, label) in pointerTags where raw.hasPrefix(prefix) {
            guard let (args, rest) = splitAngleList(raw, prefix: prefix), rest.isEmpty, args.count == 1 else { return nil }
            return "\(label)\(displayName(forStoredTypeName: args[0]))"
        }
        if let marker = raw.range(of: "__mono<") {
            guard let (args, rest) = splitAngleList(String(raw[marker.lowerBound...]), prefix: "__mono<") else { return nil }
            let base = displayName(forStoredTypeName: String(raw[..<marker.lowerBound]))
            let decoded = args.isEmpty
                ? "\(base)<>"
                : "\(base)<\(args.map(displayName(forStoredTypeName:)).joined(separator: ", "))>"
            return decoded + rest
        }
        return nil
    }

    private static func splitAngleList(_ raw: String, prefix: String) -> (args: [String], rest: String)? {
        guard raw.hasPrefix(prefix) else { return nil }
        let start = raw.index(raw.startIndex, offsetBy: prefix.count)
        var depth = 1
        var currentStart = start
        var args: [String] = []
        var idx = start
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch == "<" {
                depth += 1
            } else if ch == ">" {
                depth -= 1
                if depth == 0 {
                    args.append(String(raw[currentStart..<idx]))
                    let rest = String(raw[raw.index(after: idx)...])
                    return args.count == 1 && args[0].isEmpty ? ([] as [String], rest) : (args, rest)
                }
            } else if ch == "," && depth == 1 {
                args.append(String(raw[currentStart..<idx]))
                currentStart = raw.index(after: idx)
            }
            idx = raw.index(after: idx)
        }
        return nil
    }

    static func formatEffectPrefix(effects: LilaEffectSet, base: String) -> String {
        if effects == .unannotatedDefault {
            return base
        }
        return "@effects(\(effects.canonicalString)) \(base)"
    }

    public var isSignedInteger: Bool {
        switch self {
        case .int8, .int16, .int32, .int64: return true
        default: return false
        }
    }

    public var isUnsignedInteger: Bool {
        switch self {
        case .uint8, .uint16, .uint32, .uint64: return true
        default: return false
        }
    }

    public var isInteger: Bool {
        isSignedInteger || isUnsignedInteger
    }

    public var isFloat: Bool {
        switch self {
        case .float32, .float64: return true
        default: return false
        }
    }

    public var isNumeric: Bool {
        isInteger || isFloat
    }

    public var isBuiltInValueType: Bool {
        switch self {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64,
             .string, .bool:
            return true
        default:
            return false
        }
    }

    public var isPointer: Bool {
        if case .pointer = self { return true }
        return false
    }

    public var pointerKind: LilaPointerKind? {
        if case .pointer(let kind, _) = self { return kind }
        return nil
    }

    public var pointeeType: LilaType? {
        if case .pointer(_, let pointee) = self { return pointee }
        return nil
    }

    public var functionSignature: (params: [LilaFunctionParam], returnType: LilaType, effects: LilaEffectSet)? {
        switch self {
        case .function(let params, let returnType, let effects),
             .erasedClosure(let params, let returnType, let effects):
            return (params, returnType, effects)
        default:
            return nil
        }
    }

    public var isErasedClosurePointer: Bool {
        guard case .pointer(let kind, .erasedClosure) = self else { return false }
        return kind == .single(isMutable: false) || kind == .local(isMutable: false)
    }

    /// Canonical mangled nominal key used by type checking, symbol tables, and IR layouts.
    /// Kept on `LilaType` itself so IR layout resolution never depends on `LilaTypeChecker`.
    public var mangledName: String {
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
        case .selfType: return "Self"
        case .custom(let name): return name
        case .pipeControlHandle: return "__PipeControlHandle"
        case .pendingHandle: return "__PendingHandle"
        case .reflectDescriptor(let r): return r.descriptionName
        case .inferred: return "<inferred>"
        default:
            break
        }
        if let cached = LilaMangledNameCache.shared.lookup(self) { return cached }
        let value = computeMangledName
        LilaMangledNameCache.shared.store(value, for: self)
        return value
    }

    private var computeMangledName: String {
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
        case .selfType: return "Self"
        case .custom(let name): return name
        case .generic(let name, let args):
            return "\(name)__mono<\(args.map(\.mangledName).joined(separator: ","))>"
        case .tuple(let elements):
            return "__Tuple<\(elements.map(\.mangledName).joined(separator: ","))>"
        case .buffer(let elem):
            return "__Buffer$\(elem.mangledName)"
        case .moveRoot(let elem):
            return "__MoveRoot$\(elem.mangledName)"
        case .channelHandle(let elem):
            return "__ChannelHandle$\(elem.mangledName)"
        case .pipeControlHandle:
            return "__PipeControlHandle"
        case .pendingHandle:
            return "__PendingHandle"
        case .pointer(let kind, let pointee):
            let kindTag: String
            switch kind {
            case .single(false): kindTag = "SingleConstPtr"
            case .single(true): kindTag = "SingleMutPtr"
            case .multiple(false): kindTag = "MultipleConstPtr"
            case .multiple(true): kindTag = "MultipleMutPtr"
            case .sync(false): kindTag = "SyncConstPtr"
            case .sync(true): kindTag = "SyncMutPtr"
            case .local(false): kindTag = "View"
            case .local(true): kindTag = "Mut"
            }
            return "\(kindTag)<\(pointee.mangledName)>"
        case .constant(let value):
            switch value {
            case .int(let v): return String(v)
            case .bool(let b): return b ? "true" : "false"
            case .string(let s):
                let hexDigits: [Character] = Array("0123456789abcdef")
                let hex = s.utf8.map { byte in
                    let hi = (byte >> 4) & 0xF
                    let lo = byte & 0xF
                    return String([hexDigits[Int(hi)], hexDigits[Int(lo)]])
                }.joined()
                return "str:\(s.utf8.count):\(hex)"
            case .function(let name): return "fn:\(name)"
            }
        case .associated(let base, let member):
            return "\(base.mangledName).\(member)"
        case .function(let params, let returnType, let effects):
            return "Fn<(\(params.map(\.mangledName).joined(separator: ","))),\(returnType.mangledName)\(Self.mangledEffectTag(effects)))>"
        case .erasedClosure(let params, let returnType, let effects):
            return "ErasedClosure<(\(params.map(\.mangledName).joined(separator: ","))),\(returnType.mangledName)\(Self.mangledEffectTag(effects)))>"
        case .invocation(let returnType, let effects):
            return "Invocation<\(returnType.mangledName)\(Self.mangledEffectTag(effects))>"
        case .threadHandle(let returnType):
            return "LiThreadHandle<\(returnType.mangledName)>"
        case .reflectDescriptor(let r):
            return r.descriptionName
        case .localComposite(let inner):
            return "Local<\(inner.mangledName)>"
        case .inferred:
            return "<inferred>"
        }
    }

    private static func mangledEffectTag(_ effects: LilaEffectSet) -> String {
        if effects.isPure { return "@Pure" }
        if effects.isContained { return "@Contained" }
        return "@\(effects.names.joined(separator: "+"))"
    }
}

/// Bounded process-wide memo for composite mangled type names. Safe as
/// `@unchecked Sendable`: `lock` guards the dictionary and entries are strings.
private final class LilaMangledNameCache: @unchecked Sendable {
    static let shared = LilaMangledNameCache()
    private let lock = NSLock()
    private var entries: [LilaType: String] = [:]

    func lookup(_ type: LilaType) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return entries[type]
    }

    func store(_ name: String, for type: LilaType) {
        lock.lock()
        if entries.count >= 8192 {
            entries.removeAll(keepingCapacity: true)
        }
        entries[type] = name
        lock.unlock()
    }
}

