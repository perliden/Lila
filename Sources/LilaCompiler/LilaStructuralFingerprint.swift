// LilaStructuralFingerprint.swift
//
// Deterministic, reflection-based structural fingerprints used to extend the
// Tier 3 specialization cache to user-defined declarations. Fingerprints cover
// the checked declaration metadata and AST bodies plus transitive nominal/
// typespec/function dependencies, with cache-local memoization on
// ProgramCheckState.

import Foundation

enum LilaStableFingerprint {
    static func update(_ value: Any, into hasher: inout LilaSHA256Hasher) {
        stream(value, into: &hasher)
    }

    static func hash(_ value: Any) -> String {
        var hasher = LilaSHA256Hasher()
        stream(value, into: &hasher)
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

    private static func stream(_ value: Any, into hasher: inout LilaSHA256Hasher) {
        if let v = value as? String {
            hasher.update(byte: 0x73) // 's'
            writeInt(v.utf8.count, into: &hasher)
            hasher.update(byte: 0x3a) // ':'
            hasher.update(v)
            return
        }
        if let v = value as? Bool { hasher.update(v ? "b1" : "b0"); return }
        if let v = value as? Int {
            hasher.update("i"); writeInt(v, into: &hasher); return
        }
        if let v = value as? Int8 {
            hasher.update("i8:"); writeInt(Int(v), into: &hasher); return
        }
        if let v = value as? Int16 {
            hasher.update("i16:"); writeInt(Int(v), into: &hasher); return
        }
        if let v = value as? Int32 {
            hasher.update("i32:"); writeInt(Int(v), into: &hasher); return
        }
        if let v = value as? Int64 {
            hasher.update("i64:"); writeInt(Int(v), into: &hasher); return
        }
        if let v = value as? UInt {
            hasher.update("u"); writeUInt64(UInt64(v), into: &hasher); return
        }
        if let v = value as? UInt8 {
            hasher.update("u8:"); writeUInt64(UInt64(v), into: &hasher); return
        }
        if let v = value as? UInt16 {
            hasher.update("u16:"); writeUInt64(UInt64(v), into: &hasher); return
        }
        if let v = value as? UInt32 {
            hasher.update("u32:"); writeUInt64(UInt64(v), into: &hasher); return
        }
        if let v = value as? UInt64 {
            hasher.update("u64:"); writeUInt64(v, into: &hasher); return
        }
        if let v = value as? Double {
            hasher.update("d"); writeUInt64(v.bitPattern, into: &hasher); return
        }
        if let v = value as? Float {
            hasher.update("f"); writeUInt64(UInt64(v.bitPattern), into: &hasher); return
        }
        if let v = value as? Character {
            hasher.update("c"); hasher.update(String(v)); return
        }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional?:
            if let child = mirror.children.first {
                hasher.update("O(")
                stream(child.value, into: &hasher)
                hasher.update(")")
            } else {
                hasher.update("N")
            }
        case .enum?:
            if let child = mirror.children.first {
                let caseName = child.label ?? "?"
                if mirror.children.count == 1 {
                    hasher.update("E:")
                    hasher.update(caseName)
                    hasher.update("(")
                    stream(child.value, into: &hasher)
                    hasher.update(")")
                } else {
                    hasher.update("E:")
                    hasher.update(caseName)
                    hasher.update("{")
                    var first = true
                    for part in mirror.children {
                        if !first { hasher.update(";") }
                        first = false
                        hasher.update(part.label ?? "?")
                        hasher.update(":")
                        stream(part.value, into: &hasher)
                    }
                    hasher.update("}")
                }
            } else {
                hasher.update("E:")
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
                stream(child.value, into: &hasher)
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
                stream(child.value, into: &hasher)
            }
            hasher.update("}")
        case .collection?:
            hasher.update("A[")
            var first = true
            for child in mirror.children {
                if !first { hasher.update(",") }
                first = false
                stream(child.value, into: &hasher)
            }
            hasher.update("]")
        case .set?:
            let parts = mirror.children.map { encode($0.value) }.sorted()
            hasher.update("Set{")
            hasher.update(parts.joined(separator: ","))
            hasher.update("}")
        case .dictionary?:
            let parts = mirror.children.map { encode($0.value) }.sorted()
            hasher.update("Dict{")
            hasher.update(parts.joined(separator: ","))
            hasher.update("}")
        case .class?:
            hasher.update("Class:")
            hasher.update(String(describing: mirror.subjectType))
        default:
            hasher.update("V:")
            hasher.update(String(reflecting: value))
        }
    }

    static func encode(_ value: Any) -> String {
        if let v = value as? String { return "s\(v.utf8.count):\(v)" }
        if let v = value as? Bool { return v ? "b1" : "b0" }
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
        if let v = value as? Character { return "c\(v)" }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional?:
            if let child = mirror.children.first {
                return "O(\(encode(child.value)))"
            }
            return "N"
        case .enum?:
            if let child = mirror.children.first {
                let caseName = child.label ?? "?"
                if mirror.children.count == 1 {
                    return "E:\(caseName)(\(encode(child.value)))"
                }
                let parts = mirror.children.map { "\($0.label ?? "?"):\(encode($0.value))" }
                return "E:\(caseName){\(parts.joined(separator: ";"))}"
            }
            return "E:\(String(describing: value))"
        case .struct?:
            let parts = mirror.children.map { "\($0.label ?? ""):\(encode($0.value))" }
            return "S(\(mirror.subjectType)){\(parts.joined(separator: ";"))}"
        case .tuple?:
            let parts = mirror.children.map { "\($0.label ?? ""):\(encode($0.value))" }
            return "T{\(parts.joined(separator: ";"))}"
        case .collection?:
            let parts = mirror.children.map { encode($0.value) }
            return "A[\(parts.joined(separator: ","))]"
        case .set?:
            let parts = mirror.children.map { encode($0.value) }.sorted()
            return "Set{\(parts.joined(separator: ","))}"
        case .dictionary?:
            let parts = mirror.children.map { encode($0.value) }.sorted()
            return "Dict{\(parts.joined(separator: ","))}"
        case .class?:
            return "Class:\(mirror.subjectType)"
        default:
            return "V:\(String(reflecting: value))"
        }
    }
}

private struct LilaStructuralRefs {
    var candidateNames = Set<String>()
    var typespecNames = Set<String>()
}

private func collectTypespecExprReferences(
    _ expr: LilaTypespecExpr,
    ignoring: Set<String>,
    into refs: inout LilaStructuralRefs
) {
    switch expr {
    case .named(let name, let typeArgs):
        if !ignoring.contains(name) {
            refs.typespecNames.insert(name)
        }
        for arg in typeArgs {
            collectTypeReferences(arg, ignoring: ignoring, into: &refs)
        }
    case .behavioral(let members):
        collectStructuralReferences(in: members, ignoring: ignoring, into: &refs)
    case .callable(_, _, let params, let returnType):
        for p in params {
            collectTypeReferences(p.type, ignoring: ignoring, into: &refs)
        }
        collectTypeReferences(returnType, ignoring: ignoring, into: &refs)
    case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
        collectTypespecExprReferences(lhs, ignoring: ignoring, into: &refs)
        collectTypespecExprReferences(rhs, ignoring: ignoring, into: &refs)
    }
}

private func collectTypeReferences(
    _ type: LilaType,
    ignoring: Set<String>,
    into refs: inout LilaStructuralRefs
) {
    switch type {
    case .custom(let name):
        if !ignoring.contains(name) {
            refs.candidateNames.insert(name)
        }
    case .generic(let name, let args):
        if !ignoring.contains(name) {
            refs.candidateNames.insert(name)
        }
        for arg in args {
            collectTypeReferences(arg, ignoring: ignoring, into: &refs)
        }
    case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem), .localComposite(let elem):
        collectTypeReferences(elem, ignoring: ignoring, into: &refs)
    case .associated(let base, _):
        collectTypeReferences(base, ignoring: ignoring, into: &refs)
    case .tuple(let elements):
        for element in elements {
            collectTypeReferences(element, ignoring: ignoring, into: &refs)
        }
    case .function(let params, let returnType, _),
         .erasedClosure(let params, let returnType, _):
        for param in params {
            collectTypeReferences(param.type, ignoring: ignoring, into: &refs)
        }
        collectTypeReferences(returnType, ignoring: ignoring, into: &refs)
    case .invocation(let returnType, _), .threadHandle(let returnType):
        collectTypeReferences(returnType, ignoring: ignoring, into: &refs)
    case .constant(let value):
        if case .function(let name) = value, !ignoring.contains(name) {
            refs.candidateNames.insert(name)
        }
    case .int8, .int16, .int32, .int64,
         .uint8, .uint16, .uint32, .uint64,
         .float32, .float64, .string, .bool, .void,
         .selfType, .pipeControlHandle, .pendingHandle, .reflectDescriptor, .inferred:
        break
    }
}

private func collectStructuralReferences(
    in value: Any,
    ignoring: Set<String>,
    into refs: inout LilaStructuralRefs
) {
    if let type = value as? LilaType {
        collectTypeReferences(type, ignoring: ignoring, into: &refs)
        return
    }
    if let ref = value as? LilaTypespecRef {
        if !ignoring.contains(ref.name) {
            refs.typespecNames.insert(ref.name)
        }
        for arg in ref.typeArgs {
            collectTypeReferences(arg, ignoring: ignoring, into: &refs)
        }
        return
    }
    if let expr = value as? LilaTypespecExpr {
        collectTypespecExprReferences(expr, ignoring: ignoring, into: &refs)
        return
    }
    if let stmt = value as? LilaStmt {
        var names = Set<String>()
        LilaModuleSystem.collectCanonicalRefs(in: stmt, into: &names)
        refs.candidateNames.formUnion(names)
        return
    }
    if let expr = value as? LilaExpr {
        var names = Set<String>()
        LilaModuleSystem.collectCanonicalRefs(in: .expr(expr), into: &names)
        refs.candidateNames.formUnion(names)
        return
    }
    if value is String || value is Bool || value is Int || value is Int8 || value is Int16
        || value is Int32 || value is Int64 || value is UInt || value is UInt8
        || value is UInt16 || value is UInt32 || value is UInt64
        || value is Double || value is Float || value is Character {
        return
    }
    let mirror = Mirror(reflecting: value)
    switch mirror.displayStyle {
    case .optional?, .enum?, .struct?, .tuple?, .collection?, .set?, .dictionary?:
        for child in mirror.children {
            collectStructuralReferences(in: child.value, ignoring: ignoring, into: &refs)
        }
    default:
        break
    }
}

extension LilaCacheKeys {
    static func structuralTypeKey(
        _ type: LilaType,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        switch type {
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
        case .pipeControlHandle: return "pipeCtl"
        case .pendingHandle: return "pending"
        case .selfType, .associated, .inferred:
            return nil
        case .reflectDescriptor(let r):
            return "reflect:\(r.descriptionName)"
        case .custom(let name):
            guard let defKey = structuralNominalDefKey(name, ctx: ctx) else { return nil }
            return "c:\(name):\(defKey)"
        case .generic(let name, let args):
            var argKeys: [String] = []
            for arg in args {
                guard let key = structuralTypeKey(arg, ctx: ctx) else { return nil }
                argKeys.append(key)
            }
            guard let defKey = structuralNominalDefKey(name, ctx: ctx) else { return nil }
            return "g:\(name)<\(argKeys.joined(separator: ","))>:\(defKey)"
        case .buffer(let elem):
            guard let elemKey = structuralTypeKey(elem, ctx: ctx) else { return nil }
            return "buf:\(elemKey)"
        case .moveRoot(let elem):
            guard let elemKey = structuralTypeKey(elem, ctx: ctx) else { return nil }
            return "mroot:\(elemKey)"
        case .channelHandle(let elem):
            guard let elemKey = structuralTypeKey(elem, ctx: ctx) else { return nil }
            return "ch:\(elemKey)"
        case .pointer(let kind, let pointee):
            guard let pointeeKey = structuralTypeKey(pointee, ctx: ctx) else { return nil }
            return "ptr:\(LilaStableFingerprint.hash(kind)):\(pointeeKey)"
        case .localComposite(let inner):
            guard let innerKey = structuralTypeKey(inner, ctx: ctx) else { return nil }
            return "local:\(innerKey)"
        case .tuple(let elements):
            var keys: [String] = []
            for element in elements {
                guard let key = structuralTypeKey(element, ctx: ctx) else { return nil }
                keys.append(key)
            }
            return "tuple<\(keys.joined(separator: ","))>"
        case .function(let params, let returnType, let effects):
            var keys: [String] = []
            for param in params {
                guard let key = structuralTypeKey(param.type, ctx: ctx) else { return nil }
                keys.append(param.isTake ? "take \(key)" : key)
            }
            guard let retKey = structuralTypeKey(returnType, ctx: ctx) else { return nil }
            return "fn(\(keys.joined(separator: ",")))->\(retKey):\(effects.rawValue)"
        case .erasedClosure(let params, let returnType, let effects):
            var keys: [String] = []
            for param in params {
                guard let key = structuralTypeKey(param.type, ctx: ctx) else { return nil }
                keys.append(param.isTake ? "take \(key)" : key)
            }
            guard let retKey = structuralTypeKey(returnType, ctx: ctx) else { return nil }
            return "ecls(\(keys.joined(separator: ",")))->\(retKey):\(effects.rawValue)"
        case .invocation(let returnType, let effects):
            guard let retKey = structuralTypeKey(returnType, ctx: ctx) else { return nil }
            return "inv->\(retKey):\(effects.rawValue)"
        case .threadHandle(let returnType):
            guard let retKey = structuralTypeKey(returnType, ctx: ctx) else { return nil }
            return "thread->\(retKey)"
        case .constant(let value):
            switch value {
            case .int, .bool, .string:
                return "k:\(LilaStableFingerprint.hash(value))"
            case .function(let name):
                guard let fnKey = structuralFunctionDependencyKey(name, ctx: ctx) else { return nil }
                return "kfn:\(name):\(fnKey)"
            }
        }
    }

    static func structuralNominalDefKey(
        _ name: String,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        let env = ctx.program.env
        if env.stdlibCanonicalNames.contains(name)
            || LilaType.builtInTypeNames.contains(name)
            || LilaType.builtInTypespecNames.contains(name) {
            return "fixed"
        }
        let memoKey = "nominal:\(name)"
        if let cached = ctx.program.structuralFingerprintMemo[memoKey] {
            return cached
        }
        if ctx.program.structuralFingerprintVisiting.contains(memoKey) {
            return nil
        }
        let def: Any
        let ignoredParams: Set<String>
        if let structDef = env.lookupStruct(name) {
            def = structDef
            ignoredParams = Set(structDef.typeParams.map(\.name))
        } else if let unionDef = env.lookupUnion(name) {
            if unionDef.isBuiltIn { return "fixed" }
            def = unionDef
            ignoredParams = Set(unionDef.typeParams.map(\.name))
        } else if let objectDef = env.lookupObject(name) {
            def = objectDef
            ignoredParams = Set(objectDef.typeParams.map(\.name))
        } else if let newtypeDef = env.lookupNewtype(name) {
            def = newtypeDef
            ignoredParams = []
        } else {
            return nil
        }
        ctx.program.structuralFingerprintVisiting.insert(memoKey)
        defer { ctx.program.structuralFingerprintVisiting.remove(memoKey) }
        let base = LilaStableFingerprint.hash(def)
        var refs = LilaStructuralRefs()
        collectStructuralReferences(in: def, ignoring: ignoredParams, into: &refs)
        refs.candidateNames.remove(name)
        guard let deps = structuralDependencyKey(refs, ctx: ctx, ignoringFunction: nil) else {
            return nil
        }
        let key = LilaStableFingerprint.hash("nominal:\(name):\(base):\(deps)")
        ctx.program.structuralFingerprintMemo[memoKey] = key
        return key
    }

    static func structuralTypespecDefKey(
        _ name: String,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        let env = ctx.program.env
        if LilaType.builtInTypespecNames.contains(name) || env.stdlibCanonicalNames.contains(name) {
            return "fixed"
        }
        let memoKey = "typespec:\(name)"
        if let cached = ctx.program.structuralFingerprintMemo[memoKey] {
            return cached
        }
        if ctx.program.structuralFingerprintVisiting.contains(memoKey) {
            return nil
        }
        guard let def = env.lookupTypespec(name) else { return nil }
        ctx.program.structuralFingerprintVisiting.insert(memoKey)
        defer { ctx.program.structuralFingerprintVisiting.remove(memoKey) }
        let base = LilaStableFingerprint.hash(def)
        var refs = LilaStructuralRefs()
        collectStructuralReferences(in: def, ignoring: Set(def.typeParams.map(\.name)), into: &refs)
        refs.typespecNames.remove(name)
        guard let deps = structuralDependencyKey(refs, ctx: ctx, ignoringFunction: nil) else {
            return nil
        }
        let key = LilaStableFingerprint.hash("typespec:\(name):\(base):\(deps)")
        ctx.program.structuralFingerprintMemo[memoKey] = key
        return key
    }

    static func structuralFunctionDefKey(
        _ sig: CheckedFunctionSig,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        let env = ctx.program.env
        if env.stdlibCanonicalNames.contains(sig.canonicalName) {
            return "fixed"
        }
        let memoKey = "function:\(sig.canonicalName)"
        if let cached = ctx.program.structuralFingerprintMemo[memoKey] {
            return cached
        }
        if ctx.program.structuralFingerprintVisiting.contains(memoKey) {
            return nil
        }
        ctx.program.structuralFingerprintVisiting.insert(memoKey)
        defer { ctx.program.structuralFingerprintVisiting.remove(memoKey) }
        let base = LilaStableFingerprint.hash(sig)
        var refs = LilaStructuralRefs()
        collectStructuralReferences(in: sig, ignoring: Set(sig.typeParams.map(\.name)), into: &refs)
        guard let deps = structuralDependencyKey(refs, ctx: ctx, ignoringFunction: sig.canonicalName) else {
            return nil
        }
        let key = LilaStableFingerprint.hash("function:\(sig.canonicalName):\(base):\(deps)")
        ctx.program.structuralFingerprintMemo[memoKey] = key
        return key
    }

    static func structuralFunctionDependencyKey(
        _ name: String,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        let env = ctx.program.env
        if env.stdlibCanonicalNames.contains(name) {
            return "fixed"
        }
        if let sig = env.lookupFunctionOrAlias(name) {
            return structuralFunctionDefKey(sig, ctx: ctx)
        }
        if let sig = env.instantiatedFunctions[name] {
            if sig.isComptime, let body = sig.comptimeBody, !body.isEmpty {
                return LilaStableFingerprint.hash("fn:\(name):\(LilaStableFingerprint.hash(sig))")
            }
            if let rawBody = sig.rawBody, !rawBody.isEmpty {
                return structuralFunctionDefKey(sig, ctx: ctx)
            }
        }
        if let sig = env.comptimeFunctions[name] {
            return structuralFunctionDefKey(sig, ctx: ctx)
        }
        return nil
    }

    private static func structuralDependencyKey(
        _ refs: LilaStructuralRefs,
        ctx: LilaTypeChecker.CheckContext,
        ignoringFunction: String?
    ) -> String? {
        let env = ctx.program.env
        var dependencyParts: [String] = []
        for name in refs.typespecNames.sorted() {
            if name == ignoringFunction { continue }
            guard let key = structuralTypespecDefKey(name, ctx: ctx) else { return nil }
            dependencyParts.append("ts:\(name):\(key)")
        }
        for name in refs.candidateNames.sorted() {
            if name == ignoringFunction { continue }
            if LilaType.builtInTypeNames.contains(name) || LilaType.builtInTypespecNames.contains(name) {
                continue
            }
            if env.stdlibCanonicalNames.contains(name) {
                continue
            }
            if env.lookupFunctionOrAlias(name) != nil || env.instantiatedFunctions[name] != nil
                || env.comptimeFunctions[name] != nil {
                guard let key = structuralFunctionDependencyKey(name, ctx: ctx) else { return nil }
                dependencyParts.append("fn:\(name):\(key)")
                continue
            }
            if env.lookupStruct(name) != nil || env.lookupUnion(name) != nil
                || env.lookupObject(name) != nil || env.lookupNewtype(name) != nil {
                guard let key = structuralNominalDefKey(name, ctx: ctx) else { return nil }
                dependencyParts.append("nom:\(name):\(key)")
                continue
            }
            if env.lookupTypespec(name) != nil {
                guard let key = structuralTypespecDefKey(name, ctx: ctx) else { return nil }
                dependencyParts.append("ts:\(name):\(key)")
                continue
            }
            // Unknown names are local variables/parameters or unrecognized
            // synthetic names; they cannot contribute a structural dependency.
        }
        return dependencyParts.sorted().joined(separator: "|")
    }
}
