// ASTTypesAndEffects.swift
//
// Core LILA type representations (`LilaType`, `LilaConstValue`), pointer/borrow
// kinds, reflection descriptors, effects, annotations, and strictness levels.

/// Canonical module and symbol names for built-in standard library primitives.
public enum LilaStdlibNames {
    public static let root = "std"
    public static let prelude = "std.prelude"
    public static let array = "std.collections.Array"
    public static let fixedArray = "std.collections.FixedArray"
    public static let slice = "std.collections.Slice"
    public static let mutSlice = "std.collections.MutSlice"
    public static let contiguous = "std.collections.Contiguous"
    public static let mutContiguous = "std.collections.MutContiguous"
    public static let iterator = "std.collections.Iterator"
    public static let iterFn = "std.collections.iter"
    public static let iterMutFn = "std.collections.iterMut"
    public static let range = "std.ranges.Range"
    public static let closedRange = "std.ranges.ClosedRange"
    public static let stringSlice = "std.string.StringSlice"
    public static let threadsPrefix = "std.threads."
    public static let threadsLaunch = "std.threads.launch"
    public static let threadsJoin = "std.threads.join"
    public static let assertPanic = "std.assert.panic"
}

/// Built-in compile-time side-effect categories in hierarchical order.
public enum LilaEffect: String, Equatable, Hashable, Sendable, CaseIterable {
    case outside = "Outside"
    case io = "IO"
    case ioConsole = "IO.Console"
    case ioFileSystem = "IO.FileSystem"
    case ioNetwork = "IO.Network"
    case environment = "Environment"
    case time = "Time"
    case random = "Random"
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
        case .blocking: return .blocking
        case .globals: return .globals
        case .globalsRead: return .globalsRead
        case .globalsWrite: return .globalsWrite
        }
    }
}

/// Bitmask set of permitted side-effect categories with hierarchical subset checks
/// and canonical formatting.
public struct LilaEffectSet: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let ioConsole    = LilaEffectSet(rawValue: 1 << 0)
    public static let ioFileSystem = LilaEffectSet(rawValue: 1 << 1)
    public static let ioNetwork    = LilaEffectSet(rawValue: 1 << 2)
    public static let environment  = LilaEffectSet(rawValue: 1 << 3)
    public static let time         = LilaEffectSet(rawValue: 1 << 4)
    public static let random       = LilaEffectSet(rawValue: 1 << 5)
    public static let globalsRead  = LilaEffectSet(rawValue: 1 << 6)
    public static let globalsWrite = LilaEffectSet(rawValue: 1 << 7)
    public static let blocking     = LilaEffectSet(rawValue: 1 << 8)

    public static let none: LilaEffectSet    = []
    public static let io: LilaEffectSet      = [.ioConsole, .ioFileSystem, .ioNetwork]
    public static let outside: LilaEffectSet = [.io, .environment, .time, .random, .blocking]
    public static let globals: LilaEffectSet = [.globalsRead, .globalsWrite]
    public static let all: LilaEffectSet     = [.outside, .globals]

    // Shared built-in forbidden-effect masks defining LILA's unified ceiling model.
    public static let unannotatedForbidden: LilaEffectSet = .globals
    public static let pureReadConditionForbidden: LilaEffectSet = .globalsWrite
    public static let sharedGlobalBorrowForbidden: LilaEffectSet = .globalsWrite
    public static let exclusiveGlobalBorrowForbidden: LilaEffectSet = .globals
    public static let synchronizedObjectForbidden: LilaEffectSet = [.globals, .blocking]

    public static func forbidding(_ forbidden: LilaEffectSet) -> LilaEffectSet {
        all.subtracting(forbidden)
    }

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
        self = mask
    }

    public func permits(_ required: LilaEffect) -> Bool {
        isSuperset(of: required.effectSet)
    }

    public var permitsGlobalsWrite: Bool { violatesForbiddenMask(.pureReadConditionForbidden) }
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
        if contains(.blocking) { result.append(.blocking) }
        return result
    }

    public var canonicalString: String {
        isEmpty ? "none" : canonicalEffects.map(\.displayName).joined(separator: ", ")
    }

    public var names: [String] {
        canonicalEffects.map(\.displayName)
    }

    public var description: String { canonicalString }

    public func reflectSideEffectVariantNames(isPure: Bool) -> [String] {
        if isPure { return ["Pure"] }
        if isEmpty { return ["NoneEffect"] }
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

/// Explicit effect and purity contract on a behavioral typespec requirement.
/// An unannotated requirement has a `nil` constraint (effect-agnostic).
public struct LilaEffectConstraint: Equatable, Hashable, Sendable {
    public let effects: LilaEffectSet
    public let isPure: Bool

    public init(effects: LilaEffectSet, isPure: Bool) {
        self.effects = isPure ? .none : effects
        self.isPure = isPure
    }

    public func intersecting(_ other: LilaEffectConstraint) -> LilaEffectConstraint {
        let pure = isPure || other.isPure
        return LilaEffectConstraint(
            effects: pure ? .none : effects.intersection(other.effects),
            isPure: pure
        )
    }

    public func unioning(_ other: LilaEffectConstraint) -> LilaEffectConstraint {
        let pure = isPure && other.isPure
        return LilaEffectConstraint(
            effects: pure ? .none : effects.union(other.effects),
            isPure: pure
        )
    }
}

/// Annotations attached to a function, object, member, or function type.
public struct LilaAnnotations: Equatable, Hashable, Sendable {
    public let sideEffects: LilaEffectSet?
    public let rawSideEffectTokens: [LilaEffect]?
    public let forbiddenSideEffectTokens: [LilaEffect]?
    public let isPure: Bool
    public let lifetime: [LilaLifetimeSource]?
    public let rawNames: [String]

    public static let empty = LilaAnnotations()

    public init(
        sideEffects: LilaEffectSet? = nil,
        rawSideEffectTokens: [LilaEffect]? = nil,
        forbiddenSideEffectTokens: [LilaEffect]? = nil,
        isPure: Bool = false,
        lifetime: [LilaLifetimeSource]? = nil,
        rawNames: [String] = []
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
        self.isPure = isPure
        self.lifetime = lifetime
        self.rawNames = rawNames
    }

    public var isEmpty: Bool {
        sideEffects == nil
            && rawSideEffectTokens == nil
            && forbiddenSideEffectTokens == nil
            && !isPure
            && lifetime == nil
            && rawNames.isEmpty
    }

    public var isForbidSideEffects: Bool {
        forbiddenSideEffectTokens != nil
    }

    public var hasExplicitEffectAnnotation: Bool {
        isPure || sideEffects != nil || rawSideEffectTokens != nil || forbiddenSideEffectTokens != nil
    }

    public var typespecEffectConstraint: LilaEffectConstraint? {
        guard hasExplicitEffectAnnotation else { return nil }
        return LilaEffectConstraint(effects: effectiveEffects(default: .none), isPure: isPure)
    }

    public var declaredOutsideUmbrella: Bool {
        rawSideEffectTokens?.contains(.outside) == true
    }

    public func effectiveEffects(default defaultSet: LilaEffectSet = .outside) -> LilaEffectSet {
        if isPure { return .none }
        return sideEffects ?? defaultSet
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
    case pointer(LilaPointerKind, LilaType)
    case associated(base: LilaType, member: String)
    /// First-class function type: `(P1, P2) -> R` with declared effect permissions and purity.
    case function(params: [LilaType], returnType: LilaType, effects: LilaEffectSet, isPure: Bool)
    /// Deferred invocation type: `[@pure | @sideEffects(...)] Invocation<R>`.
    case invocation(returnType: LilaType, effects: LilaEffectSet, isPure: Bool)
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

    public static func function(params: [LilaType], returnType: LilaType) -> LilaType {
        .function(params: params, returnType: returnType, effects: .outside, isPure: false)
    }

    public static func invocation(returnType: LilaType) -> LilaType {
        .invocation(returnType: returnType, effects: .outside, isPure: false)
    }

    public func anyChild(_ predicate: (LilaType) throws -> Bool) rethrows -> Bool {
        switch self {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred:
            return false
        case .pointer(_, let inner), .localComposite(let inner), .buffer(let inner):
            return try predicate(inner)
        case .generic(_, let args):
            return try args.contains(where: predicate)
        case .function(let params, let returnType, _, _):
            return try params.contains(where: predicate) || predicate(returnType)
        case .invocation(let returnType, _, _), .threadHandle(let returnType):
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
             .selfType, .custom, .constant, .reflectDescriptor, .inferred:
            break
        case .pointer(_, let inner), .localComposite(let inner), .buffer(let inner):
            try body(inner)
        case .generic(_, let args):
            for arg in args { try body(arg) }
        case .function(let params, let returnType, _, _):
            for param in params { try body(param) }
            try body(returnType)
        case .invocation(let returnType, _, _), .threadHandle(let returnType):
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
             .selfType, .custom, .constant, .reflectDescriptor, .inferred:
            return self
        case .pointer(let kind, let pointee):
            return .pointer(kind, try transform(pointee))
        case .localComposite(let inner):
            return .localComposite(try transform(inner))
        case .buffer(let elem):
            return .buffer(try transform(elem))
        case .generic(let name, let args):
            return .generic(name: name, args: try args.map(transform))
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map(transform),
                returnType: try transform(returnType),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(returnType: try transform(returnType), effects: effects, isPure: isPure)
        case .threadHandle(let returnType):
            return .threadHandle(returnType: try transform(returnType))
        case .associated(let base, let member):
            return .associated(base: try transform(base), member: member)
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
        "Invocation", "LiThreadHandle", "ReflectType", "ReflectPointerAccess", "ReflectSideEffect",
        "Result", "Optional",
    ]

    /// Built-in sealed numeric and value-capability typespec names that cannot be redefined.
    public static let builtInTypespecNames: Set<String> = [
        "SignedInt", "UnsignedInt", "Integer", "FloatingPoint", "Number",
        "Equatable", "Comparable", "Hashable",
        "NoDeinit", "Frozen",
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
        case .custom(let name): return name
        case .generic(let name, let args):
            return "\(name)<\(args.map(\.descriptionName).joined(separator: ", "))>"
        case .buffer(let elem):
            return "__Buffer<\(elem.descriptionName)>"
        case .pointer(let kind, let pointee):
            if kind.isLocal, case .pointer = pointee {
                return "\(kind.modifierDescription) (\(pointee.descriptionName))"
            }
            return "\(kind.modifierDescription) \(pointee.descriptionName)"
        case .associated(let base, let member):
            return "\(base.descriptionName).\(member)"
        case .function(let params, let returnType, let effects, let isPure):
            let sig = "(\(params.map(\.descriptionName).joined(separator: ", "))) -> \(returnType.descriptionName)"
            return Self.formatEffectPrefix(isPure: isPure, effects: effects, base: sig)
        case .invocation(let returnType, let effects, let isPure):
            let base = "Invocation<\(returnType.descriptionName)>"
            return Self.formatEffectPrefix(isPure: isPure, effects: effects, base: base)
        case .threadHandle(let returnType):
            return "LiThreadHandle<\(returnType.descriptionName)>"
        case .constant(let value):
            switch value {
            case .int(let v): return String(v)
            case .bool(let b): return b ? "true" : "false"
            case .string(let s): return "\"\(s)\""
            case .function(let name): return name
            }
        case .reflectDescriptor(let r):
            return r.descriptionName
        case .localComposite(let inner):
            return "local \(inner.descriptionName)"
        case .inferred:
            return "<inferred>"
        }
    }

    private static func formatEffectPrefix(isPure: Bool, effects: LilaEffectSet, base: String) -> String {
        if isPure {
            return "@pure \(base)"
        }
        if effects == .outside {
            return base
        }
        return "@sideEffects(\(effects.canonicalString)) \(base)"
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
}

