// LilaComptimeCache.swift
//
// Structural fingerprinting and result types for memoizing pure compile-time
// evaluations (`LilaVMComptimeEvaluator.evaluatePass` and
// `ComptimeElaborator.evaluateSelectorExpr`).

import Foundation

struct LilaCachedComptimeSelectorResult: Sendable {
    let value: VMValue
    let module: BytecodeModule
}

/// Deterministic content encoder for compile-time memoization keys. Unlike the
/// checker's structural fingerprint helper, classes (such as deferred comptime
/// payloads) are traversed by their stored fields rather than collapsed to a
/// type name.
enum LilaComptimeHash {
    static func hash(_ value: Any) -> String {
        var hasher = LilaSHA256Hasher()
        var visited = Set<ObjectIdentifier>()
        streamValue(value, visited: &visited, into: &hasher)
        return hasher.finalizeHex()
    }

    private static func writeInt(_ value: Int, into hasher: inout LilaSHA256Hasher) {
        var digits: [UInt8] = []
        var n = value
        if n == 0 {
            hasher.update(byte: 0x30)
            return
        }
        if n < 0 {
            hasher.update(byte: 0x2d)
            if n == Int.min {
                hasher.update("-9223372036854775808")
                return
            }
            n = -n
        }
        while n > 0 {
            digits.append(UInt8(0x30 + (n % 10)))
            n /= 10
        }
        for digit in digits.reversed() {
            hasher.update(byte: digit)
        }
    }

    private static func writeUInt64(_ value: UInt64, into hasher: inout LilaSHA256Hasher) {
        var digits: [UInt8] = []
        var n = value
        if n == 0 {
            hasher.update(byte: 0x30)
            return
        }
        while n > 0 {
            digits.append(UInt8(0x30 + (n % 10)))
            n /= 10
        }
        for digit in digits.reversed() {
            hasher.update(byte: digit)
        }
    }

    private static func streamString(_ string: String, into hasher: inout LilaSHA256Hasher) {
        hasher.update(byte: 0x73) // 's'
        writeInt(string.utf8.count, into: &hasher)
        hasher.update(byte: 0x3a)
        hasher.update(string)
    }

    private static func streamValue(
        _ value: Any,
        visited: inout Set<ObjectIdentifier>,
        into hasher: inout LilaSHA256Hasher
    ) {
        if let stable = value as? LilaComptimeStableHashableValue {
            hasher.update(stable.lilaComptimeStableHashString)
            return
        }
        if let v = value as? String { streamString(v, into: &hasher); return }
        if let v = value as? Bool { hasher.update(v ? "b1" : "b0"); return }
        if let v = value as? Character {
            hasher.update("c")
            streamString(String(v), into: &hasher)
            return
        }
        if let v = value as? Int { hasher.update("i"); writeInt(v, into: &hasher); return }
        if let v = value as? Int8 { hasher.update("i8:"); writeInt(Int(v), into: &hasher); return }
        if let v = value as? Int16 { hasher.update("i16:"); writeInt(Int(v), into: &hasher); return }
        if let v = value as? Int32 { hasher.update("i32:"); writeInt(Int(v), into: &hasher); return }
        if let v = value as? Int64 { hasher.update("i64:"); writeInt(Int(v), into: &hasher); return }
        if let v = value as? UInt { hasher.update("u"); writeUInt64(UInt64(v), into: &hasher); return }
        if let v = value as? UInt8 { hasher.update("u8:"); writeUInt64(UInt64(v), into: &hasher); return }
        if let v = value as? UInt16 { hasher.update("u16:"); writeUInt64(UInt64(v), into: &hasher); return }
        if let v = value as? UInt32 { hasher.update("u32:"); writeUInt64(UInt64(v), into: &hasher); return }
        if let v = value as? UInt64 { hasher.update("u64:"); writeUInt64(v, into: &hasher); return }
        if let v = value as? Double {
            hasher.update("d"); writeUInt64(v.bitPattern, into: &hasher); return
        }
        if let v = value as? Float {
            hasher.update("f"); writeUInt64(UInt64(v.bitPattern), into: &hasher); return
        }
        if let v = value as? LilaEffectSet {
            hasher.update("eff"); writeInt(Int(v.rawValue), into: &hasher); return
        }
        if let v = value as? LilaCompileError {
            hasher.update("err")
            streamString(String(describing: v), into: &hasher)
            return
        }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional?:
            if let child = mirror.children.first {
                hasher.update("O(")
                streamValue(child.value, visited: &visited, into: &hasher)
                hasher.update(")")
            } else {
                hasher.update("N")
            }
        case .enum?:
            let typeName = String(reflecting: mirror.subjectType)
            if let child = mirror.children.first {
                let caseName = child.label ?? "?"
                if mirror.children.count == 1 {
                    hasher.update("E:")
                    hasher.update(typeName)
                    hasher.update(".")
                    hasher.update(caseName)
                    hasher.update("(")
                    streamValue(child.value, visited: &visited, into: &hasher)
                    hasher.update(")")
                } else {
                    hasher.update("E:")
                    hasher.update(typeName)
                    hasher.update(".")
                    hasher.update(caseName)
                    hasher.update("{")
                    var first = true
                    for part in mirror.children {
                        if !first { hasher.update(";") }
                        first = false
                        hasher.update(part.label ?? "?")
                        hasher.update(":")
                        streamValue(part.value, visited: &visited, into: &hasher)
                    }
                    hasher.update("}")
                }
            } else {
                hasher.update("E:")
                hasher.update(typeName)
                hasher.update(".")
                hasher.update(String(describing: value))
            }
        case .struct?:
            hasher.update("S(")
            hasher.update(String(describing: mirror.subjectType))
            hasher.update("){")
            var first = true
            for child in mirror.children {
                if !first { hasher.update(";") }
                first = false
                hasher.update(child.label ?? "")
                hasher.update(":")
                streamValue(child.value, visited: &visited, into: &hasher)
            }
            hasher.update("}")
        case .tuple?:
            hasher.update("T{")
            var first = true
            for child in mirror.children {
                if !first { hasher.update(";") }
                first = false
                hasher.update(child.label ?? "")
                hasher.update(":")
                streamValue(child.value, visited: &visited, into: &hasher)
            }
            hasher.update("}")
        case .collection?:
            hasher.update("A[")
            var first = true
            for child in mirror.children {
                if !first { hasher.update(",") }
                first = false
                streamValue(child.value, visited: &visited, into: &hasher)
            }
            hasher.update("]")
        case .set?:
            let parts = mirror.children.map {
                encode($0.value)
            }.sorted()
            hasher.update("Set{")
            hasher.update(parts.joined(separator: ","))
            hasher.update("}")
        case .dictionary?:
            let parts = mirror.children.map {
                encode($0.value)
            }.sorted()
            hasher.update("D{")
            hasher.update(parts.joined(separator: ","))
            hasher.update("}")
        case .class?:
            let id = ObjectIdentifier(value as AnyObject)
            if visited.contains(id) {
                hasher.update("Cycle")
                return
            }
            visited.insert(id)
            defer { visited.remove(id) }
            hasher.update("C(")
            hasher.update(String(describing: mirror.subjectType))
            hasher.update("){")
            var first = true
            for child in mirror.children {
                if !first { hasher.update(";") }
                first = false
                hasher.update(child.label ?? "")
                hasher.update(":")
                streamValue(child.value, visited: &visited, into: &hasher)
            }
            hasher.update("}")
        default:
            hasher.update("V:")
            streamString(String(reflecting: value), into: &hasher)
        }
    }

    static func encode(_ value: Any) -> String {
        var visited = Set<ObjectIdentifier>()
        return encodeValue(value, visited: &visited)
    }

    private static func encodeString(_ string: String) -> String {
        "s\(string.utf8.count):\(string)"
    }

    private static func encodeValue(_ value: Any, visited: inout Set<ObjectIdentifier>) -> String {
        if let stable = value as? LilaComptimeStableHashableValue {
            return stable.lilaComptimeStableHashString
        }
        if let v = value as? String { return encodeString(v) }
        if let v = value as? Bool { return v ? "b1" : "b0" }
        if let v = value as? Character { return "c\(encodeString(String(v)))" }
        if let v = value as? Int { return "i\(v)" }
        if let v = value as? Int8 { return "i8:\(v)" }
        if let v = value as? Int16 { return "i16:\(v)" }
        if let v = value as? Int32 { return "i32:\(v)" }
        if let v = value as? Int64 { return "i64:\(v)" }
        if let v = value as? UInt { return "u\(v)" }
        if let v = value as? UInt8 { return "u8:\(v)" }
        if let v = value as? UInt16 { return "u16:\(v)" }
        if let v = value as? UInt32 { return "u32:\(v)" }
        if let v = value as? UInt64 { return "u64:\(v)" }
        if let v = value as? Double { return "d\(v.bitPattern)" }
        if let v = value as? Float { return "f\(v.bitPattern)" }
        if let v = value as? LilaEffectSet { return "eff\(v.rawValue)" }
        if let v = value as? LilaCompileError { return "err\(encodeString(String(describing: v)))" }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional?:
            if let child = mirror.children.first {
                return "O(\(encodeValue(child.value, visited: &visited)))"
            }
            return "N"
        case .enum?:
            let typeName = String(reflecting: mirror.subjectType)
            if let child = mirror.children.first {
                let caseName = child.label ?? "?"
                if mirror.children.count == 1 {
                    return "E:\(typeName).\(caseName)(\(encodeValue(child.value, visited: &visited)))"
                }
                let parts = mirror.children.map {
                    "\($0.label ?? "?"):\(encodeValue($0.value, visited: &visited))"
                }
                return "E:\(typeName).\(caseName){\(parts.joined(separator: ";"))}"
            }
            return "E:\(typeName).\(String(describing: value))"
        case .struct?:
            let parts = mirror.children.map {
                "\($0.label ?? ""):\(encodeValue($0.value, visited: &visited))"
            }
            return "S(\(mirror.subjectType)){\(parts.joined(separator: ";"))}"
        case .tuple?:
            let parts = mirror.children.map {
                "\($0.label ?? ""):\(encodeValue($0.value, visited: &visited))"
            }
            return "T{\(parts.joined(separator: ";"))}"
        case .collection?:
            let parts = mirror.children.map { encodeValue($0.value, visited: &visited) }
            return "A[\(parts.joined(separator: ","))]"
        case .set?:
            let parts = mirror.children.map { encodeValue($0.value, visited: &visited) }.sorted()
            return "Set{\(parts.joined(separator: ","))}"
        case .dictionary?:
            let parts = mirror.children.map { encodeValue($0.value, visited: &visited) }.sorted()
            return "D{\(parts.joined(separator: ","))}"
        case .class?:
            let id = ObjectIdentifier(value as AnyObject)
            if visited.contains(id) { return "Cycle" }
            visited.insert(id)
            defer { visited.remove(id) }
            let parts = mirror.children.map {
                "\($0.label ?? ""):\(encodeValue($0.value, visited: &visited))"
            }
            return "C(\(mirror.subjectType)){\(parts.joined(separator: ";"))}"
        default:
            return "V:\(encodeString(String(reflecting: value)))"
        }
    }

    /// Canonical encoding for VM values that are safe to reuse across
    /// compilations (no task-confined boxes, pointers, closures, or refs).
    static func canonicalVMValue(_ value: VMValue) -> String? {
        switch value {
        case .int8(let v): return "i8:\(v)"
        case .int16(let v): return "i16:\(v)"
        case .int32(let v): return "i32:\(v)"
        case .int64(let v): return "i64:\(v)"
        case .uint8(let v): return "u8:\(v)"
        case .uint16(let v): return "u16:\(v)"
        case .uint32(let v): return "u32:\(v)"
        case .uint64(let v): return "u64:\(v)"
        case .float32(let v): return "f:\(v.bitPattern)"
        case .float64(let v): return "d:\(v.bitPattern)"
        case .string(let s): return "s:\(encodeString(s))"
        case .bool(let v): return v ? "b1" : "b0"
        case .void: return "void"
        case .uninitialized: return "uninit"
        case .structVal(let typeID, let fields):
            let parts = canonicalFields(fields)
            return "struct\(typeID)[\(parts)]"
        case .objectVal(let typeID, let fields, let region):
            guard region == nil else { return nil }
            let parts = canonicalFields(fields)
            return "object\(typeID)[\(parts)]"
        case .unionVal(let typeID, let variantIndex, let fields):
            let parts = canonicalFields(fields)
            return "union\(typeID)#\(variantIndex)[\(parts)]"
        case .buffer(let elements, let capacity, _):
            var parts: [String] = []
            for element in elements {
                if let element {
                    guard let encoded = canonicalVMValue(element) else { return nil }
                    parts.append(encoded)
                } else {
                    parts.append("nil")
                }
            }
            return "buffer\(capacity)[\(parts.joined(separator: ","))]"
        case .reflectFieldInfo(let info): return "rfi:\(encode(info))"
        case .reflectVariantInfo(let info): return "rvi:\(encode(info))"
        case .reflectParamInfo(let info): return "rpi:\(encode(info))"
        case .reflectType(let type): return "rt:\(encode(type))"
        case .invocationInfo(let desc): return "ii:\(encode(desc))"
        case .methodReference(let key): return "mr:\(key)"
        case .syncObject, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .closure, .pointer,
             .invocation, .threadHandle, .ref, .captureCell:
            return nil
        }
    }

    private static func canonicalFields(_ fields: [VMValue]) -> String {
        var parts: [String] = []
        for field in fields {
            guard let encoded = canonicalVMValue(field) else { return "?" }
            parts.append(encoded)
        }
        return parts.joined(separator: ",")
    }

    static func isCacheSafeVMValue(_ value: VMValue) -> Bool {
        switch value {
        case .structVal(_, let fields), .unionVal(_, _, let fields):
            return fields.allSatisfy(isCacheSafeVMValue)
        case .objectVal(_, let fields, let region):
            return region == nil && fields.allSatisfy(isCacheSafeVMValue)
        case .buffer(let elements, _, _):
            return elements.allSatisfy { $0.map(isCacheSafeVMValue) ?? true }
        case .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo, .reflectType,
             .invocationInfo, .methodReference, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .uninitialized:
            return true
        case .syncObject, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .closure, .pointer,
             .invocation, .threadHandle, .ref, .captureCell:
            return false
        }
    }
}

enum LilaComptimeMemoKeys {
    static func passKey(identity: String) -> String {
        "pass|\(identity)"
    }

    static func declarationKey(
        stmt: LilaStmt,
        typeEnv: LilaTypeEnv,
        configurationIdentity: String,
        isolation: LilaVMComptimeEvaluator.LilaComptimeStdlibDeclarationIsolation
    ) -> String? {
        guard isolation.isStdlibIsolated(stmt) else { return nil }
        // Stdlib-isolated declarations depend only on the frozen stdlib
        // snapshot, build configuration, and specialization context. Their
        // canonical declaration name includes any monomorphization/where
        // suffix, so hashing the full AST again on every compile is redundant.
        guard let name = syntaxDeclarationName(in: stmt) else { return nil }
        var parts = [
            "comptimeDecl",
            "v3",
            configurationIdentity,
            name,
        ]
        if let invocationParams = typeEnv.specializedInvocationParams[name] {
            parts.append("ip=\(LilaComptimeHash.hash(invocationParams))")
        }
        if let callerEffects = typeEnv.specializedCallerEffects[name] {
            parts.append("ce=\(callerEffects.rawValue)")
        }
        return parts.joined(separator: "|")
    }

    static func selectorKey(
        identity: String,
        expr: LilaExpr,
        exprType: LilaType,
        preseededVMValues: [(name: String, type: LilaType, value: VMValue)],
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        var preseededParts: [String] = []
        for (name, type, value) in preseededVMValues {
            guard let canonical = LilaComptimeHash.canonicalVMValue(value) else { return nil }
            preseededParts.append("\(name):\(type.mangledName)=\(canonical)")
        }
        preseededParts.sort()
        let exprHash = LilaComptimeHash.hash(expr)
        let descriptors = LilaComptimeHash.hash(ctx.callable.activeComptimeParamDescriptors)
        let callerEffects = ctx.callable.callerEffectsForReflect.rawValue
        return [
            "selector",
            "v2",
            identity,
            exprHash,
            exprType.mangledName,
            preseededParts.joined(separator: "&"),
            "\(callerEffects)",
            descriptors,
        ].joined(separator: "|")
    }
}

/// Fast structural scan for statements containing a compile-time expression or
/// block whose evaluation would invoke the comptime VM.
struct LilaComptimeEvaluationScanner: LilaASTVisitor {
    var found = false

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        if found { return false }
        if case .comptimeBlock = stmt {
            found = true
            return false
        }
        return true
    }

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        if found { return false }
        if case .comptimeExpr = expr {
            found = true
            return false
        }
        return true
    }

    static func containsEvaluation(in statements: [LilaStmt]) -> Bool {
        var scanner = LilaComptimeEvaluationScanner()
        // Invariant: the scanner never throws.
        try! scanner.walk(statements)
        return scanner.found
    }
}
