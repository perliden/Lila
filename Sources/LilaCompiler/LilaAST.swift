// LilaAST.swift
//
// AST for the LILA language.
//
// Architecture invariant: nothing in this file knows about braces, indentation,
// newlines, semicolons or any other surface syntax. A block is simply `[LilaStmt]`,
// so the block syntax can change from `{ ... }` to indentation without touching the AST.

/// Built-in compile-time side-effect categories in hierarchical order.
public enum LilaStdlibNames {
    public static let root = "std"
    public static let prelude = "std.prelude"
    public static let array = "std.collections.Array"
    public static let fixedArray = "std.collections.FixedArray"
    public static let slice = "std.collections.Slice"
    public static let mutSlice = "std.collections.MutSlice"
    public static let contiguous = "std.collections.Contiguous"
    public static let mutContiguous = "std.collections.MutContiguous"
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
        default:
            return false
        }
    }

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
            if isPure {
                return "@pure \(sig)"
            }
            if !effects.isEmpty {
                return "@sideEffects(\(effects.description)) \(sig)"
            }
            return sig
        case .invocation(let returnType, let effects, let isPure):
            let base = "Invocation<\(returnType.descriptionName)>"
            if isPure {
                return "@pure \(base)"
            }
            if !effects.isEmpty {
                return "@sideEffects(\(effects.description)) \(base)"
            }
            return base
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

public enum LilaUnaryOp: Equatable, Sendable {
    case negate
    case not
    case bitNot
}

public enum LilaBinaryOp: Equatable, Sendable {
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

public enum LilaOperatorSymbol: String, Equatable, Hashable, Sendable {
    case add = "+"
    case subtract = "-"
    case multiply = "*"
    case divide = "/"
    case intDivide = "div"
    case intModulo = "mod"
    case concat = "++"
    case equal = "=="
    case notEqual = "!="
    case lessThan = "<"
    case lessThanOrEqual = "<="
    case greaterThan = ">"
    case greaterThanOrEqual = ">="
    case not = "not"
    case bitAnd = "bitAnd"
    case bitOr = "bitOr"
    case bitXor = "bitXor"
    case bitNot = "bitNot"
    case shl = "shl"
    case shr = "shr"

    public var allowsUnary: Bool {
        self == .subtract || self == .not || self == .bitNot
    }

    public var allowsBinary: Bool {
        self != .not && self != .bitNot
    }

    public var mangledName: String {
        switch self {
        case .add: return "add"
        case .subtract: return "sub"
        case .multiply: return "mul"
        case .divide: return "div"
        case .intDivide: return "idiv"
        case .intModulo: return "mod"
        case .concat: return "concat"
        case .equal: return "eq"
        case .notEqual: return "neq"
        case .lessThan: return "lt"
        case .lessThanOrEqual: return "lte"
        case .greaterThan: return "gt"
        case .greaterThanOrEqual: return "gte"
        case .not: return "not"
        case .bitAnd: return "bitand"
        case .bitOr: return "bitor"
        case .bitXor: return "bitxor"
        case .bitNot: return "bitnot"
        case .shl: return "shl"
        case .shr: return "shr"
        }
    }

    public var binaryOp: LilaBinaryOp? {
        switch self {
        case .add: return .add
        case .subtract: return .subtract
        case .multiply: return .multiply
        case .divide: return .divide
        case .intDivide: return .intDivide
        case .intModulo: return .intModulo
        case .concat: return .concat
        case .equal: return .equal
        case .notEqual: return .notEqual
        case .lessThan: return .lessThan
        case .lessThanOrEqual: return .lessThanOrEqual
        case .greaterThan: return .greaterThan
        case .greaterThanOrEqual: return .greaterThanOrEqual
        case .bitAnd: return .bitAnd
        case .bitOr: return .bitOr
        case .bitXor: return .bitXor
        case .shl: return .shl
        case .shr: return .shr
        case .not, .bitNot: return nil
        }
    }

    public var unaryOp: LilaUnaryOp? {
        switch self {
        case .subtract: return .negate
        case .not: return .not
        case .bitNot: return .bitNot
        default: return nil
        }
    }

    public init(binaryOp: LilaBinaryOp) {
        switch binaryOp {
        case .add: self = .add
        case .subtract: self = .subtract
        case .multiply: self = .multiply
        case .divide: self = .divide
        case .intDivide: self = .intDivide
        case .intModulo: self = .intModulo
        case .concat: self = .concat
        case .equal: self = .equal
        case .notEqual: self = .notEqual
        case .lessThan: self = .lessThan
        case .lessThanOrEqual: self = .lessThanOrEqual
        case .greaterThan: self = .greaterThan
        case .greaterThanOrEqual: self = .greaterThanOrEqual
        case .bitAnd: self = .bitAnd
        case .bitOr: self = .bitOr
        case .bitXor: self = .bitXor
        case .shl: self = .shl
        case .shr: self = .shr
        case .logicalAnd, .logicalOr, .logicalXor:
            fatalError("logical operators cannot be overloaded as typespec operators")
        }
    }

    public init(unaryOp: LilaUnaryOp) {
        switch unaryOp {
        case .negate: self = .subtract
        case .not: self = .not
        case .bitNot: self = .bitNot
        }
    }
}

/// Shared parsing helpers for decimal, binary (`0b`), octal (`0o`), hexadecimal (`0x`), and underscore-separated numeric literals.
public enum LilaNumericLiteralParser {
    private static func splitSignAndRadix(_ raw: String) -> (isNeg: Bool, radix: Int, digits: String)? {
        let cleaned = raw.filter { $0 != "_" }
        guard !cleaned.isEmpty else { return nil }
        var body = Substring(cleaned)
        var isNeg = false
        if body.first == "-" {
            isNeg = true
            body = body.dropFirst()
        }
        guard !body.isEmpty else { return nil }
        if body.hasPrefix("0b") || body.hasPrefix("0B") {
            let digits = String(body.dropFirst(2))
            guard !digits.isEmpty else { return nil }
            return (isNeg, 2, digits)
        }
        if body.hasPrefix("0o") || body.hasPrefix("0O") {
            let digits = String(body.dropFirst(2))
            guard !digits.isEmpty else { return nil }
            return (isNeg, 8, digits)
        }
        if body.hasPrefix("0x") || body.hasPrefix("0X") {
            let digits = String(body.dropFirst(2))
            guard !digits.isEmpty else { return nil }
            return (isNeg, 16, digits)
        }
        return (isNeg, 10, String(body))
    }

    public static func parseSigned<T: FixedWidthInteger & SignedInteger>(_ raw: String, as type: T.Type) -> T? {
        guard let (isNeg, radix, digits) = splitSignAndRadix(raw) else { return nil }
        return T((isNeg ? "-" : "") + digits, radix: radix)
    }

    public static func parseUnsigned<T: FixedWidthInteger & UnsignedInteger>(_ raw: String, as type: T.Type) -> T? {
        guard let (isNeg, radix, digits) = splitSignAndRadix(raw), !isNeg else { return nil }
        return T(digits, radix: radix)
    }

    public static func parseDouble(_ raw: String) -> Double? {
        let cleaned = raw.filter { $0 != "_" }
        guard !cleaned.isEmpty else { return nil }
        return Double(cleaned)
    }

    public static func parseFloat(_ raw: String) -> Float? {
        let cleaned = raw.filter { $0 != "_" }
        guard !cleaned.isEmpty else { return nil }
        return Float(cleaned)
    }
}

/// Shared fixed-width integer bitwise and shift helpers ensuring uniform logical shift semantics across all evaluators.
public enum LilaIntegerOps {
    public static func validateShiftAmount<T: FixedWidthInteger>(_ amount: T) -> Int? {
        if amount < 0 || amount >= T(T.bitWidth) {
            return nil
        }
        return Int(amount)
    }

    public static func logicalLeftShift<T: FixedWidthInteger>(_ lhs: T, by shift: Int) -> T {
        if let v = lhs as? Int8 { return Int8(bitPattern: UInt8(bitPattern: v) &<< shift) as! T }
        if let v = lhs as? Int16 { return Int16(bitPattern: UInt16(bitPattern: v) &<< shift) as! T }
        if let v = lhs as? Int32 { return Int32(bitPattern: UInt32(bitPattern: v) &<< shift) as! T }
        if let v = lhs as? Int64 { return Int64(bitPattern: UInt64(bitPattern: v) &<< shift) as! T }
        return lhs &<< shift
    }

    public static func logicalRightShift<T: FixedWidthInteger>(_ lhs: T, by shift: Int) -> T {
        if let v = lhs as? Int8 { return Int8(bitPattern: UInt8(bitPattern: v) &>> shift) as! T }
        if let v = lhs as? Int16 { return Int16(bitPattern: UInt16(bitPattern: v) &>> shift) as! T }
        if let v = lhs as? Int32 { return Int32(bitPattern: UInt32(bitPattern: v) &>> shift) as! T }
        if let v = lhs as? Int64 { return Int64(bitPattern: UInt64(bitPattern: v) &>> shift) as! T }
        return lhs &>> shift
    }
}

/// Explicit call-site access marker (`mut` or `take`).
public enum LilaArgMarker: Equatable, Hashable, Sendable {
    case none
    case mut
    case take
}

public struct LilaCallArg: Equatable, Sendable {
    public let label: String?
    public let marker: LilaArgMarker
    public let expr: LilaExpr

    public init(label: String? = nil, marker: LilaArgMarker = .none, expr: LilaExpr) {
        self.label = label
        self.marker = marker
        self.expr = expr
    }
}

public struct LilaParam: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType
    public let isTake: Bool
    public let isComptime: Bool
    public let isMutable: Bool

    public init(
        name: String,
        type: LilaType,
        isTake: Bool = false,
        isComptime: Bool = false,
        isMutable: Bool = false
    ) {
        self.name = name
        self.type = type
        self.isTake = isTake
        self.isComptime = isComptime
        self.isMutable = isMutable
    }
}

public struct LilaMovedArgInfo: Equatable, Hashable, Sendable {
    public let index: Int
    public let varName: String

    public init(index: Int, varName: String) {
        self.index = index
        self.varName = varName
    }
}

public struct LilaStructField: Equatable, Sendable {
    public let name: String
    public let type: LilaType

    public init(name: String, type: LilaType) {
        self.name = name
        self.type = type
    }
}

public struct LilaUnionVariant: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]

    public init(name: String, fields: [LilaStructField] = []) {
        self.name = name
        self.fields = fields
    }
}

public indirect enum LilaPattern: Equatable, Sendable {
    case wildcard
    case identifier(String)
    case binding(String)
    case intLiteral(Int64)
    case boolLiteral(Bool)
    case stringLiteral(String)
    case variant(typeName: String?, name: String, subpatterns: [LilaPattern])
}

public struct LilaMatchArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LilaExpr?
    public let body: [LilaStmt]
    public let visibleModuleNames: Set<String>
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LilaExpr? = nil,
        body: [LilaStmt],
        visibleModuleNames: Set<String> = [],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.body = body
        self.visibleModuleNames = visibleModuleNames
        self.borrowedBindings = borrowedBindings
    }

    public static func == (lhs: LilaMatchArm, rhs: LilaMatchArm) -> Bool {
        lhs.pattern == rhs.pattern && lhs.guardExpr == rhs.guardExpr && lhs.body == rhs.body
    }
}

public struct LilaMatchExprArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LilaExpr?
    public let statements: [LilaStmt]
    public let valueExpr: LilaExpr?
    public let visibleModuleNames: Set<String>
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LilaExpr? = nil,
        statements: [LilaStmt] = [],
        valueExpr: LilaExpr?,
        visibleModuleNames: Set<String> = [],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.statements = statements
        self.valueExpr = valueExpr
        self.visibleModuleNames = visibleModuleNames
        self.borrowedBindings = borrowedBindings
    }

    public static func == (lhs: LilaMatchExprArm, rhs: LilaMatchExprArm) -> Bool {
        lhs.pattern == rhs.pattern
            && lhs.guardExpr == rhs.guardExpr
            && lhs.statements == rhs.statements
            && lhs.valueExpr == rhs.valueExpr
    }
}

public enum LilaVisibility: Equatable, Sendable {
    case `public`
    case `private`
    case `fileprivate`
    case isolated

    public var displayName: String {
        switch self {
        case .public: return "public"
        case .private: return "private"
        case .fileprivate: return "fileprivate"
        case .isolated: return "isolated"
        }
    }
}

public struct LilaObjectField: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let isMutable: Bool
    public let name: String
    public let type: LilaType
    public let defaultValue: LilaExpr?
    public let docComment: String?

    public init(
        visibility: LilaVisibility = .isolated,
        isMutable: Bool,
        name: String,
        type: LilaType,
        defaultValue: LilaExpr? = nil,
        docComment: String? = nil
    ) {
        self.visibility = visibility
        self.isMutable = isMutable
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
        self.docComment = docComment
    }
}

public struct LilaObjectInit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let params: [LilaParam]
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .public,
        params: [LilaParam],
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.params = params
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaObjectDeinit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]

    public init(
        annotations: LilaAnnotations = .empty,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) {
        self.annotations = annotations
        self.body = body
        self.whereDecls = whereDecls
    }
}

public struct LilaObjectMethod: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let isMutating: Bool
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        isMutating: Bool = false,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.isMutating = isMutating
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaTypespecRef: Equatable, Hashable, Sendable {
    public let name: String
    public let typeArgs: [LilaType]

    public init(name: String, typeArgs: [LilaType] = []) {
        self.name = name
        self.typeArgs = typeArgs
    }

    public var descriptionName: String {
        if typeArgs.isEmpty { return name }
        return "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
    }
}

public enum LilaTypespecMember: Equatable, Hashable, Sendable {
    case method(annotations: LilaAnnotations, isMutating: Bool, name: String, params: [LilaParam], returnType: LilaType)
    case field(isMutable: Bool, name: String, type: LilaType)
    case operatorReq(annotations: LilaAnnotations, op: LilaOperatorSymbol, params: [LilaParam], returnType: LilaType)
    case associatedType(name: String, constraint: LilaTypespecExpr?)

    public static func method(
        isMutating: Bool,
        name: String,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .method(annotations: .empty, isMutating: isMutating, name: name, params: params, returnType: returnType)
    }

    public static func operatorReq(
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .operatorReq(annotations: .empty, op: op, params: params, returnType: returnType)
    }
}

public indirect enum LilaTypespecExpr: Equatable, Hashable, Sendable {
    case named(name: String, typeArgs: [LilaType])
    case behavioral(members: [LilaTypespecMember])
    case intersection(LilaTypespecExpr, LilaTypespecExpr)
    case union(LilaTypespecExpr, LilaTypespecExpr)

    public var descriptionName: String {
        switch self {
        case .named(let name, let typeArgs):
            if typeArgs.isEmpty { return name }
            return "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
        case .behavioral:
            return "object { ... }"
        case .intersection(let lhs, let rhs):
            return "\(lhs.descriptionName) & \(rhs.descriptionName)"
        case .union(let lhs, let rhs):
            return "\(lhs.descriptionName) | \(rhs.descriptionName)"
        }
    }
}

/// Category of a generic parameter. Kept as an enum so further categories can be added later.
public enum LilaGenericParamKind: Equatable, Hashable, Sendable {
    /// An ordinary type parameter (`T`, `T: Number`).
    case type
    /// A compile-time value parameter with its declared type (`comptime capacity: Int`).
    case comptimeValue(LilaType)
    /// A compile-time function parameter with its declared function type
    /// (`comptime compare: (T, T) -> Bool`).
    case comptimeFunction(LilaType)
}

public struct LilaTypeParam: Equatable, Hashable, Sendable {
    public let name: String
    public let constraint: LilaTypespecExpr?
    public let kind: LilaGenericParamKind

    public init(name: String, constraint: LilaTypespecExpr? = nil, kind: LilaGenericParamKind = .type) {
        self.name = name
        self.constraint = constraint
        self.kind = kind
    }

    /// Creates a compile-time parameter, classifying it as a function or value parameter by its type.
    public static func comptime(name: String, type: LilaType) -> LilaTypeParam {
        if case .function = type {
            return LilaTypeParam(name: name, kind: .comptimeFunction(type))
        }
        return LilaTypeParam(name: name, kind: .comptimeValue(type))
    }

    public var isComptime: Bool { kind != .type }

    /// Declared type of a compile-time parameter (`nil` for type parameters).
    public var comptimeType: LilaType? {
        switch kind {
        case .type: return nil
        case .comptimeValue(let t), .comptimeFunction(let t): return t
        }
    }
}

public struct LilaAssociatedTypeBinding: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType

    public init(name: String, type: LilaType) {
        self.name = name
        self.type = type
    }
}

public struct LilaOperatorDecl: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let op: LilaOperatorSymbol
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.op = op
        self.params = params
        self.returnType = returnType
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaFieldInit: Equatable, Sendable {
    public let name: String
    public let expr: LilaExpr

    public init(name: String, expr: LilaExpr) {
        self.name = name
        self.expr = expr
    }
}

/// An entry in a closure's explicit capture list `[x, takes p, alias := path]`.
public enum LilaCaptureSpec: Equatable, Sendable {
    case copyPath([String])
    case moveVar(String)
    case aliasPath(alias: String, path: [String])
}

/// A type-checked, lowered capture slot bound when constructing a closure at runtime.
public struct LilaLoweredCapture: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let initExpr: LilaExpr
    public let isOwnedMove: Bool

    public init(name: String, type: LilaType, initExpr: LilaExpr, isOwnedMove: Bool) {
        self.name = name
        self.type = type
        self.initExpr = initExpr
        self.isOwnedMove = isOwnedMove
    }
}

public indirect enum LilaExpr: Equatable, Sendable {
    case intLiteral(String)
    case floatLiteral(String)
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
    case numericConvert(target: LilaType, expr: LilaExpr)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaUnaryOp, expr: LilaExpr)
    case binary(op: LilaBinaryOp, lhs: LilaExpr, rhs: LilaExpr)
    case call(name: String, args: [LilaCallArg])
    case genericCall(name: String, typeArgs: [LilaType], args: [LilaCallArg])
    case memberAccess(target: LilaExpr, member: String)
    case methodCall(target: LilaExpr, method: String, args: [LilaCallArg])
    /// Call of a function-valued expression, e.g. `getOperation()(1, 2)` or `handler.callback(1)`.
    case callValue(callee: LilaExpr, args: [LilaCallArg])
    /// Lowered reference to a named function by canonical name (produced by the type checker).
    case functionRef(String)
    /// Explicitly qualified generic union variant syntax, e.g. `Result<Int, String>.Ok(42)` or `List<Int>.Empty`.
    case qualifiedVariant(typeName: String, typeArgs: [LilaType], variant: String, args: [LilaCallArg]?)
    /// Module-resolved candidate unions for an unqualified variant expression/call.
    case variantCandidates(unionNames: [String], variant: String, args: [LilaCallArg]?)
    /// Lowered union value construction (produced by the type checker).
    case constructUnion(typeName: String, variant: String, args: [LilaCallArg])
    /// Array literal `[e1, e2, ...]`.
    case arrayLiteral([LilaExpr])
    /// Array literal `[e1, e2, ...]` parsed where `Collections.Array` was not opened in scope (valid only with an explicit expected array type).
    case unopenedArrayLiteral([LilaExpr])
    /// Subscript access `target[index]`.
    case subscriptAccess(target: LilaExpr, index: LilaExpr)
    /// Range expression `start..end` or `start..<end`.
    case rangeExpr(start: LilaExpr, end: LilaExpr, isInclusive: Bool)
    /// Bracket range slice expression `target[start..]`, `target[..<end]`, `target[..end]`, `target[..]`.
    case rangeSlice(target: LilaExpr, start: LilaExpr?, end: LilaExpr?, isInclusive: Bool)
    /// Lowered runtime/compiler intrinsic call (e.g. `__bufAlloc`, `__bufGet`, `__bufSet`, `__bufClear`, `__trap`).
    case intrinsicCall(name: String, typeArgs: [LilaType], args: [LilaExpr])
    /// Lowered contiguous buffer literal (used for array literals and folded comptime collections).
    case constructBuffer(elements: [LilaExpr], capacity: Int)
    /// Lowered direct object construction bypassing `init` visibility (used for array literals and comptime folding).
    case constructObjectDirect(typeName: String, fields: [LilaFieldInit])
    /// `comptime <expr>` — evaluated during compilation and replaced by a constant literal.
    case comptimeExpr(LilaExpr)
    /// `compileError(msg)` — aborts compilation with a user diagnostic message during comptime evaluation.
    case compileError(LilaExpr)
    /// `reflect.<method>(arg0, ...)` — compile-time reflection query.
    case reflectCall(method: String, targetType: LilaType?, args: [LilaExpr])
    /// Explicit ownership transfer prefix `take expr` (outside calls, or lowered from `return singlePtr`).
    case take(LilaExpr)
    /// Explicit mutable local borrow prefix `mut expr` on the RHS of a `let m: mut T := mut x` binding.
    case mutBorrow(LilaExpr)
    /// Lowered heap allocation of a newly constructed value into a persistent pointer.
    case allocPointer(kind: LilaPointerKind, value: LilaExpr)
    /// Lowered pointer conversion (freeze `single -> multiple`, or drop `mut` on `single`),
    /// re-tagging the runtime pointer kind on the same heap box without running cleanup.
    case convertPointer(kind: LilaPointerKind, expr: LilaExpr)
    /// `invocation f(args...)` — parsed deferred invocation expression.
    case invocation(LilaExpr)
    /// Lowered invocation creation: evaluates `args` left-to-right before committing `movedVars`.
    case createInvocation(functionName: String, args: [LilaExpr], movedVars: [LilaMovedArgInfo])
    /// Prefix error-propagation expression `try expr` (type checker sets `targetResultType` to enclosing mangled `Result` name).
    case tryExpr(LilaExpr, targetResultType: String?)
    /// Inline closure expression `[@pure] fn [captures...] (params) [-> Ret] { ... } | = expr`.
    case closureExpr(
        annotations: LilaAnnotations,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt]
    )
    /// Type-checked, lowered closure expression produced by `LilaTypeChecker`.
    case loweredClosure(
        name: String,
        annotations: LilaAnnotations,
        captures: [LilaLoweredCapture],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    )
    /// Lowered `Optional<T>.take()` destructive swap with `None`.
    case optionalTake(target: LilaExpr, unionType: LilaType)
    /// `match subject { Pattern [if guard] => expr | { ... } ... }` expression.
    case matchExpr(subject: LilaExpr, arms: [LilaMatchExprArm])
}

/// A named LILA source file passed to the compiler or interpreter.
public struct LilaSourceFile: Equatable, Sendable {
    public let name: String
    public let source: String
    public let filePath: String?

    public init(name: String, source: String, filePath: String? = nil) {
        self.name = name
        self.source = source
        self.filePath = filePath
    }
}

/// A parsed LILA source file.
public struct LilaParsedFile: Equatable, Sendable {
    public let name: String
    public let statements: [LilaStmt]
    public let filePath: String?

    public init(name: String, statements: [LilaStmt], filePath: String? = nil) {
        self.name = name
        self.statements = statements
        self.filePath = filePath
    }
}

public struct LilaOpenItem: Equatable, Sendable {
    public let name: String
    public let alias: String?

    public init(name: String, alias: String? = nil) {
        self.name = name
        self.alias = alias
    }
}

public enum LilaOpenKind: Equatable, Sendable {
    case all
    case moduleAlias(String)
    case selective([LilaOpenItem])
}

public enum LilaForEachMode: Equatable, Hashable, Sendable {
    case value
    case localBorrow
    case localMutBorrow
}

public indirect enum LilaStmt: Equatable, Sendable {
    case strictnessDirective(LilaStrictnessLevel)
    case documented(doc: String, stmt: LilaStmt)
    case moduleHeader(visibility: LilaVisibility?, path: [String])
    case moduleDecl(visibility: LilaVisibility, path: [String], body: [LilaStmt], strictness: LilaStrictnessLevel?)
    case openDecl(isPublic: Bool, path: [String], kind: LilaOpenKind)
    case letDecl(visibility: LilaVisibility, name: String, type: LilaType?, value: LilaExpr)
    case varDecl(name: String, type: LilaType?, value: LilaExpr)
    case assignment(name: String, value: LilaExpr)
    case memberAssignment(target: LilaExpr, member: String, value: LilaExpr)
    case subscriptAssignment(target: LilaExpr, index: LilaExpr, value: LilaExpr)
    case ifElse(cond: LilaExpr, thenBranch: [LilaStmt], elseBranch: [LilaStmt]?)
    case whileLoop(cond: LilaExpr, body: [LilaStmt])
    case forLoop(varName: String, start: LilaExpr, end: LilaExpr, body: [LilaStmt])
    case forRangeLoop(varName: String, start: LilaExpr, end: LilaExpr, isInclusive: Bool, body: [LilaStmt])
    case forEachLoop(varName: String, mode: LilaForEachMode = .value, collection: LilaExpr, body: [LilaStmt])
    case breakStmt
    case continueStmt
    case funcDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt]
    )
    case returnStmt(LilaExpr?)
    case block([LilaStmt])
    case structDecl(
        visibility: LilaVisibility,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?
    )
    case unionDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl]
    )
    case matchStmt(subject: LilaExpr, arms: [LilaMatchArm])
    case objectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt]
    )
    case newtypeDecl(
        visibility: LilaVisibility,
        name: String,
        underlyingType: LilaType,
        conformances: [LilaTypespecRef]
    )
    case aliasDecl(visibility: LilaVisibility, name: String, target: String)
    case aliasTypeDecl(visibility: LilaVisibility, name: String, targetType: LilaType)
    /// `alias PairOf<T> = Pair<T, T>` — an alias with type and/or compile-time parameters.
    case genericAliasDecl(visibility: LilaVisibility, name: String, typeParams: [LilaTypeParam], targetType: LilaType)
    case typespecDecl(
        visibility: LilaVisibility,
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?
    )
    case comptimeBlock([LilaStmt])
    /// Named closure declaration inside a function body or statement-level `where`.
    case closureDecl(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt]
    )
    /// Expression-bearing statement with an attached statement-level `where` clause.
    case stmtWithWhere(stmt: LilaStmt, whereDecls: [LilaStmt])
    case expr(LilaExpr)
}

extension LilaStmt {
    public static func moduleDecl(visibility: LilaVisibility, path: [String], body: [LilaStmt]) -> LilaStmt {
        .moduleDecl(visibility: visibility, path: path, body: body, strictness: nil)
    }

    public var unwrappingDoc: (doc: String?, stmt: LilaStmt) {
        if case .documented(let doc, let inner) = self {
            return (doc, inner)
        }
        return (nil, self)
    }

    public static func letDecl(name: String, type: LilaType?, value: LilaExpr) -> LilaStmt {
        .letDecl(visibility: .private, name: name, type: type, value: value)
    }

    public static func funcDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    ) -> LilaStmt {
        .funcDecl(
            visibility: visibility,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            body: body,
            whereDecls: []
        )
    }

    public static func funcDecl(
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .funcDecl(
            visibility: .private,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            body: body,
            whereDecls: whereDecls
        )
    }

    public static func funcDecl(
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            body: body,
            whereDecls: whereDecls
        )
    }

    public static func funcDecl(
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    ) -> LilaStmt {
        .funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: name,
            typeParams: [],
            params: params,
            returnType: returnType,
            body: body,
            whereDecls: []
        )
    }

    public static func structDecl(
        visibility: LilaVisibility,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil
    ) -> LilaStmt {
        .structDecl(visibility: visibility, isLocal: false, name: name, typeParams: typeParams, conformances: conformances, fields: fields, deinitBody: deinitBody)
    }

    public static func structDecl(
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil
    ) -> LilaStmt {
        .structDecl(visibility: .private, isLocal: false, name: name, typeParams: typeParams, conformances: conformances, fields: fields, deinitBody: deinitBody)
    }

    public static func structDecl(
        name: String,
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil
    ) -> LilaStmt {
        .structDecl(visibility: .private, isLocal: false, name: name, typeParams: [], conformances: [], fields: fields, deinitBody: deinitBody)
    }

    public static func objectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .objectDecl(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: false,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }

    public static func objectDecl(
        annotations: LilaAnnotations,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .objectDecl(
            visibility: .private,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: false,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }

    public static func objectDecl(
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .objectDecl(
            visibility: .private,
            annotations: .empty,
            isSynchronized: false,
            isIsolated: false,
            isLocal: false,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }

    public static func objectDecl(
        name: String,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod]
    ) -> LilaStmt {
        .objectDecl(
            visibility: .private,
            annotations: .empty,
            isSynchronized: false,
            isIsolated: false,
            isLocal: false,
            name: name,
            typeParams: [],
            conformances: [],
            associatedTypes: [],
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: [],
            whereDecls: []
        )
    }

    public static func newtypeDecl(
        name: String,
        underlyingType: LilaType,
        conformances: [LilaTypespecRef]
    ) -> LilaStmt {
        .newtypeDecl(visibility: .private, name: name, underlyingType: underlyingType, conformances: conformances)
    }

    public static func newtypeDecl(
        name: String,
        underlyingType: LilaType
    ) -> LilaStmt {
        .newtypeDecl(visibility: .private, name: name, underlyingType: underlyingType, conformances: [])
    }

    public static func unionDecl(
        visibility: LilaVisibility,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant]
    ) -> LilaStmt {
        .unionDecl(
            visibility: visibility,
            annotations: .empty,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants,
            associatedTypes: [],
            methods: [],
            operators: []
        )
    }

    public static func unionDecl(
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant]
    ) -> LilaStmt {
        .unionDecl(visibility: .private, name: name, typeParams: typeParams, conformances: conformances, variants: variants)
    }

    public static func unionDecl(
        name: String,
        variants: [LilaUnionVariant]
    ) -> LilaStmt {
        .unionDecl(visibility: .private, name: name, typeParams: [], conformances: [], variants: variants)
    }

    public static func aliasDecl(name: String, target: String) -> LilaStmt {
        .aliasDecl(visibility: .private, name: name, target: target)
    }

    public static func aliasTypeDecl(name: String, targetType: LilaType) -> LilaStmt {
        .aliasTypeDecl(visibility: .private, name: name, targetType: targetType)
    }

    public static func genericAliasDecl(name: String, typeParams: [LilaTypeParam], targetType: LilaType) -> LilaStmt {
        .genericAliasDecl(visibility: .private, name: name, typeParams: typeParams, targetType: targetType)
    }

    public static func typespecDecl(
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?
    ) -> LilaStmt {
        .typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: typeParams, permittedTypes: permittedTypes, body: body)
    }
}

public enum LilaSelfMode: Equatable, Sendable {
    case readOnly
    case mutating
    case initializing
    case deinitializing
}
