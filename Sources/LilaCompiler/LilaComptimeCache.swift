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
        LilaStableHash.sha256Hex(encode(value))
    }

    static func encode(_ value: Any) -> String {
        var visited = Set<ObjectIdentifier>()
        return encodeValue(value, visited: &visited)
    }

    private static func encodeString(_ string: String) -> String {
        "s\(string.utf8.count):\(string)"
    }

    private static func encodeValue(_ value: Any, visited: inout Set<ObjectIdentifier>) -> String {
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
        case .buffer(let elements, let capacity):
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
        case .syncObject, .channelHandle, .pipeControlHandle, .closure, .pointer,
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
        case .buffer(let elements, _):
            return elements.allSatisfy { $0.map(isCacheSafeVMValue) ?? true }
        case .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo, .reflectType,
             .invocationInfo, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .uninitialized:
            return true
        case .syncObject, .channelHandle, .pipeControlHandle, .closure, .pointer,
             .invocation, .threadHandle, .ref, .captureCell:
            return false
        }
    }
}

private struct LilaComptimeEnvSnapshot {
    let scopes: [LilaTypeScope]
    let nextUniqueID: Int
    let instantiatedStructs: [String: CheckedStructDef]
    let instantiatedUnions: [String: CheckedUnionDef]
    let instantiatedObjects: [String: CheckedObjectDef]
    let cachedMonoDecls: [String: LilaStmt]
    let monomorphizedCallSpans: [String: SourceSpan]
    let monomorphizedTypeSpans: [String: SourceSpan]
    let persistedNewtypes: [String: CheckedNewtypeDef]
    let instantiatedFunctions: [String: CheckedFunctionSig]
    let comptimeFunctions: [String: CheckedFunctionSig]
    let specializedInvocationParams: [String: [String: InvocationDescriptor]]
    let specializedCallerEffects: [String: LilaEffectSet]
    let comptimeInvocationLiterals: [String: InvocationDescriptor]
    let stdlibCanonicalNames: Set<String>
    let stdlibSnapshotID: String
    let cachedComptimeDecls: [LilaStmt]
    let objectWhereScopes: [String: LilaTypeScope]

    init(_ env: LilaTypeEnv) {
        self.scopes = env.scopes
        self.nextUniqueID = env.nextUniqueID
        self.instantiatedStructs = env.instantiatedStructs.dictionary
        self.instantiatedUnions = env.instantiatedUnions.dictionary
        self.instantiatedObjects = env.instantiatedObjects.dictionary
        self.cachedMonoDecls = env.cachedMonoDecls.dictionary
        self.monomorphizedCallSpans = env.monomorphizedCallSpans.dictionary
        self.monomorphizedTypeSpans = env.monomorphizedTypeSpans.dictionary
        self.persistedNewtypes = env.persistedNewtypes.dictionary
        self.instantiatedFunctions = env.instantiatedFunctions.dictionary
        self.comptimeFunctions = env.comptimeFunctions.dictionary
        self.specializedInvocationParams = env.specializedInvocationParams.dictionary
        self.specializedCallerEffects = env.specializedCallerEffects.dictionary
        self.comptimeInvocationLiterals = env.comptimeInvocationLiterals.dictionary
        self.stdlibCanonicalNames = env.stdlibCanonicalNames
        self.stdlibSnapshotID = env.stdlibSnapshotID
        self.cachedComptimeDecls = env.cachedComptimeDecls
        self.objectWhereScopes = env.objectWhereScopes.dictionary
    }
}

private struct LilaComptimeProgramSnapshot {
    let buildMode: String
    let loweredFuncDeclsByCanonical: [String: LilaStmt]
    let loweredTypeDeclsByCanonical: [String: LilaStmt]
    let topLevelLetComptimeInfo: [String: LilaTypeChecker.TopLevelLetComptimeInfo]
    let whereLetComptimeDecls: [String: LilaStmt]
    let emittedMonoDeclsByDepth: [Int: [LilaStmt]]

    init(_ program: LilaTypeChecker.ProgramCheckState) {
        self.buildMode = program.buildMode.rawValue
        self.loweredFuncDeclsByCanonical = program.loweredFuncDeclsByCanonical.dictionary
        self.loweredTypeDeclsByCanonical = program.loweredTypeDeclsByCanonical.dictionary
        self.topLevelLetComptimeInfo = program.topLevelLetComptimeInfo.dictionary
        self.whereLetComptimeDecls = program.whereLetComptimeDecls.dictionary
        self.emittedMonoDeclsByDepth = program.emittedMonoDeclsByDepth.dictionary
    }
}

enum LilaComptimeMemoKeys {
    static func passKey(
        statements: [LilaStmt],
        typeEnv: LilaTypeEnv
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        let envHash = LilaComptimeHash.hash(LilaComptimeEnvSnapshot(typeEnv))
        let stmtHash = LilaComptimeHash.hash(statements)
        return "pass|\(envHash)|\(stmtHash)"
    }

    static func selectorKey(
        expr: LilaExpr,
        exprType: LilaType,
        preseededVMValues: [(name: String, type: LilaType, value: VMValue)],
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        var preseededParts: [String] = []
        for (name, type, value) in preseededVMValues {
            guard let canonical = LilaComptimeHash.canonicalVMValue(value) else { return nil }
            preseededParts.append("\(name):\(LilaComptimeHash.hash(type))=\(canonical)")
        }
        preseededParts.sort()
        let envHash = LilaComptimeHash.hash(LilaComptimeEnvSnapshot(ctx.program.env))
        let programHash = LilaComptimeHash.hash(LilaComptimeProgramSnapshot(ctx.program))
        let exprHash = LilaComptimeHash.hash(expr)
        let exprTypeHash = LilaComptimeHash.hash(exprType)
        let descriptors = LilaComptimeHash.hash(ctx.callable.activeComptimeParamDescriptors)
        let callerEffects = ctx.callable.callerEffectsForReflect.rawValue
        return [
            "selector",
            envHash,
            programHash,
            exprHash,
            exprTypeHash,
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
