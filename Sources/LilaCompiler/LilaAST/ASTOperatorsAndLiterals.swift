// ASTOperatorsAndLiterals.swift
//
// Unary/binary operator AST enums (`LilaUnaryOp`, `LilaBinaryOp`, `LilaOperatorSymbol`),
// numeric literal parsing (`LilaNumericLiteralParser`), and integer bit ops (`LilaIntegerOps`).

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
