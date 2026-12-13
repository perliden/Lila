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
    public static let sliceIter = "std.collections.SliceIter"
    public static let mutSliceIter = "std.collections.MutSliceIter"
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
    case io = "IO"
    case ioConsole = "IO.Console"
    case ioFileSystem = "IO.FileSystem"
    case ioNetwork = "IO.Network"
    case environment = "Environment"
    case time = "Time"
    case random = "Random"
    case state = "State"
    case stateRead = "State.Read"
    case stateWrite = "State.Write"

    public init?(sourceName: String) {
        self.init(rawValue: sourceName)
    }

    public var displayName: String { rawValue }
}

/// Set of permitted side-effect categories with hierarchical subset checks.
public struct LilaEffectSet: Equatable, Hashable, Sendable {
    public let effects: Set<LilaEffect>

    public static let none = LilaEffectSet(effects: [])
    public static let all = LilaEffectSet(effects: [.io, .environment, .time, .random, .state])

    public init(effects: Set<LilaEffect> = []) {
        self.effects = effects
    }

    public var isEmpty: Bool { effects.isEmpty }

    public func permits(_ required: LilaEffect) -> Bool {
        if effects.contains(required) { return true }
        switch required {
        case .ioConsole, .ioFileSystem, .ioNetwork:
            return effects.contains(.io)
        case .stateRead, .stateWrite:
            return effects.contains(.state)
        case .state:
            return effects.contains(.stateRead) && effects.contains(.stateWrite)
        case .io, .environment, .time, .random:
            return false
        }
    }

    public var permitsStateRead: Bool { permits(.stateRead) }
    public var permitsStateWrite: Bool { permits(.stateWrite) }
    public var hasAnyState: Bool { permits(.stateRead) || permits(.stateWrite) }

    public func isSubset(of allowed: LilaEffectSet) -> Bool {
        effects.allSatisfy { allowed.permits($0) }
    }

    public func union(_ other: LilaEffectSet) -> LilaEffectSet {
        LilaEffectSet(effects: effects.union(other.effects))
    }

    public var names: [String] {
        effects.map(\.rawValue).sorted()
    }

    public var description: String {
        effects.isEmpty ? "none" : names.joined(separator: ", ")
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

/// Annotations attached to a function, object, member, or function type.
public struct LilaAnnotations: Equatable, Hashable, Sendable {
    public let sideEffects: LilaEffectSet?
    public let isPure: Bool
    public let lifetime: [LilaLifetimeSource]?
    public let rawNames: [String]

    public static let empty = LilaAnnotations()

    public init(
        sideEffects: LilaEffectSet? = nil,
        isPure: Bool = false,
        lifetime: [LilaLifetimeSource]? = nil,
        rawNames: [String] = []
    ) {
        self.sideEffects = sideEffects
        self.isPure = isPure
        self.lifetime = lifetime
        self.rawNames = rawNames
    }

    public var isEmpty: Bool {
        sideEffects == nil && !isPure && lifetime == nil && rawNames.isEmpty
    }

    public func effectiveEffects(default defaultSet: LilaEffectSet = .none) -> LilaEffectSet {
        if isPure { return .none }
        return sideEffects ?? defaultSet
    }
}

/// Compile-time strictness profile governing diagnostic severities and explicitness checks.
public enum LilaStrictnessLevel: String, Equatable, Hashable, Sendable, CaseIterable, Comparable {
    case easy
    case moderate
    case laborious

    public var rank: Int {
        switch self {
        case .easy: return 0
        case .moderate: return 1
        case .laborious: return 2
        }
    }

    public static func < (lhs: LilaStrictnessLevel, rhs: LilaStrictnessLevel) -> Bool {
        lhs.rank < rhs.rank
    }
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

/// Access multiplicity, mutability, and lifetime category of a LILA pointer type.
/// Semantic borrow kind shared by temporary `view T` / `mut T` borrows today and
/// future extensions.
public enum LilaBorrowKind: Equatable, Hashable, Sendable {
    /// Non-owning read-only borrow (multiple simultaneous readers permitted).
    case shared
    /// Non-owning exclusive mutable borrow (single active writer).
    case exclusive
}

public enum LilaPointerKind: Equatable, Hashable, Sendable {
    case single(isMutable: Bool)
    case multiple(isMutable: Bool)
    case sync(isMutable: Bool)
    case local(isMutable: Bool)
    case isolated

    public var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    public var isSync: Bool {
        if case .sync = self { return true }
        return false
    }

    public var isIsolated: Bool {
        if case .isolated = self { return true }
        return false
    }

    /// Maps temporary `view` / `mut` borrow kinds onto the unified borrow model (`nil` for heap/isolated pointers).
    public var borrowKind: LilaBorrowKind? {
        switch self {
        case .local(false): return .shared
        case .local(true): return .exclusive
        case .single, .multiple, .sync, .isolated: return nil
        }
    }

    public var isPersistent: Bool { !isLocal && !isIsolated }

    public var isSingle: Bool {
        if case .single = self { return true }
        return false
    }

    public var isMultiple: Bool {
        if case .multiple = self { return true }
        return false
    }

    public var isMutable: Bool {
        switch self {
        case .single(let m), .multiple(let m), .sync(let m), .local(let m): return m
        case .isolated: return false
        }
    }

    public var modifierDescription: String {
        switch self {
        case .single(false): return "single const ptr"
        case .single(true): return "single mut ptr"
        case .multiple(false): return "multiple const ptr"
        case .multiple(true): return "multiple mut ptr"
        case .sync(false): return "sync const ptr"
        case .sync(true): return "sync mut ptr"
        case .local(false): return "view"
        case .local(true): return "mut"
        case .isolated: return "isolated ptr"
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
        .function(params: params, returnType: returnType, effects: .none, isPure: false)
    }

    public static func invocation(returnType: LilaType) -> LilaType {
        .invocation(returnType: returnType, effects: .none, isPure: false)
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
        "Invocation", "LiThreadHandle", "ReflectType", "ReflectPointerAccess",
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
        if !effects.isEmpty {
            return "@sideEffects(\(effects.description)) \(base)"
        }
        return base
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

