// LilaReflectTypeQueries.swift
//
// Shared pure type-shape/capability semantics for `reflect.<method>(T)`.
// Both the AST-level fast selector evaluator (`ComptimeElaborator`) and the
// comptime VM host (`ComptimeVMHost.evaluateReflect`) call these helpers so
// the two evaluators cannot drift on which query returns which value.

import Foundation

struct LilaReflectStructShape: Sendable {
    let callableKind: UnboxedCallableKind?
}

struct LilaReflectObjectShape: Sendable {
    let isSynchronized: Bool
    let isIsolated: Bool
}

enum LilaReflectTypeQuerySource: Sendable {
    case env(LilaTypeEnv)
    case metadata(ReflectMetadataTable)

    var nominalSource: LilaTypeChecker.NominalLookupSource {
        switch self {
        case .env(let env):
            return .env(env)
        case .metadata(let table):
            return .reflect(table)
        }
    }

    func structShape(named name: String) -> LilaReflectStructShape? {
        switch self {
        case .env(let env):
            guard let st = env.lookupStruct(name) else { return nil }
            return LilaReflectStructShape(callableKind: st.callableInfo?.kind)
        case .metadata(let table):
            guard let st = table.lookupStruct(name) else { return nil }
            return LilaReflectStructShape(callableKind: st.callableInfo?.kind)
        }
    }

    func objectShape(named name: String) -> LilaReflectObjectShape? {
        switch self {
        case .env(let env):
            guard let obj = env.lookupObject(name) else { return nil }
            return LilaReflectObjectShape(
                isSynchronized: obj.isSynchronized,
                isIsolated: obj.isIsolated
            )
        case .metadata(let table):
            guard let obj = table.lookupObject(name) else { return nil }
            return LilaReflectObjectShape(
                isSynchronized: obj.isSynchronized,
                isIsolated: obj.isIsolated
            )
        }
    }

    func unionExists(named name: String) -> Bool {
        switch self {
        case .env(let env):
            return env.lookupUnion(name) != nil
        case .metadata(let table):
            return table.lookupUnion(name) != nil
        }
    }

    func newtypeExists(named name: String) -> Bool {
        switch self {
        case .env(let env):
            return env.lookupNewtype(name) != nil
        case .metadata(let table):
            return table.lookupNewtype(name) != nil
        }
    }

    func typeAlias(named name: String) -> LilaType? {
        switch self {
        case .env(let env):
            return env.lookupTypeAlias(name)
        case .metadata(let table):
            return table.lookupTypeAlias(name)
        }
    }

    /// Mirrors `ComptimeVMHost.lookupMetadata`: direct custom lookup, or
    /// mangled-specialization lookup with a fallback to the generic base name.
    func structShape(for type: LilaType) -> LilaReflectStructShape? {
        switch type {
        case .custom(let name):
            return structShape(named: name)
        case .generic(let base, _):
            return structShape(named: LilaTypeChecker.mangleType(type)) ?? structShape(named: base)
        default:
            return nil
        }
    }

    func objectShape(for type: LilaType) -> LilaReflectObjectShape? {
        switch type {
        case .custom(let name):
            return objectShape(named: name)
        case .generic(let base, _):
            return objectShape(named: LilaTypeChecker.mangleType(type)) ?? objectShape(named: base)
        default:
            return nil
        }
    }

    func unionExists(for type: LilaType) -> Bool {
        switch type {
        case .custom(let name):
            return unionExists(named: name)
        case .generic(let base, _):
            return unionExists(named: LilaTypeChecker.mangleType(type)) || unionExists(named: base)
        default:
            return false
        }
    }
}

enum LilaReflectPointerAccessVariant: String, Sendable {
    case single = "Single"
    case multiple = "Multiple"
    case sync = "Sync"
    case isolated = "Isolated"
    case local = "Local"
    case notAPointer = "NotAPointer"

    static func classify(_ type: LilaType) -> LilaReflectPointerAccessVariant {
        guard case .pointer(let kind, _) = type else { return .notAPointer }
        switch kind {
        case .single: return .single
        case .multiple(isMutable: false): return .multiple
        case .multiple(isMutable: true): return .isolated
        case .sync: return .sync
        case .local: return .local
        }
    }
}

enum LilaReflectTypeQuery {
    private static func unwrapLocalComposite(_ type: LilaType) -> LilaType {
        if case .localComposite(let inner) = type { return inner }
        return type
    }

    /// Methods whose result depends only on the type and nominal/scope tables
    /// for both the env and metadata sources.
    static func handlesTargeted(_ method: String) -> Bool {
        switch method {
        case "typeOf", "name", "kind", "isTuple", "tupleArity",
             "isStruct", "isUnboxedCallable", "isObject", "isSynchronized", "isIsolated",
             "isEscapable", "isLocal", "isCopyable", "hasDeinit", "isNoDeinit", "isFrozen",
             "isUnion", "isNewtype", "isFunction", "isPointer", "isInvocation",
             "isThreadHandle", "isPending", "isMoveSlice", "isVoid", "isConcrete", "pointee",
             "isPointerMutable":
            return true
        default:
            return false
        }
    }

    /// Returns nil for unknown methods and for queries whose argument type is
    /// invalid for the requested method (the caller then produces the normal
    /// diagnostic through the VM path).
    static func evaluateTargeted(
        method: String,
        type: LilaType,
        source: LilaReflectTypeQuerySource
    ) -> VMValue? {
        switch method {
        case "typeOf":
            return .reflectType(type)
        case "name":
            return .string(type.descriptionName)
        case "kind":
            return .string(kind(type, source: source))
        case "isTuple":
            let t = unwrapLocalComposite(type)
            if case .tuple = t { return .bool(true) }
            return .bool(false)
        case "tupleArity":
            let t = unwrapLocalComposite(type)
            guard case .tuple(let elements) = t else { return nil }
            return .int64(Int64(elements.count))
        case "isStruct":
            guard let shape = source.structShape(for: type) else { return .bool(false) }
            return .bool(shape.callableKind == nil)
        case "isUnboxedCallable":
            return .bool(source.structShape(for: type)?.callableKind != nil)
        case "isObject":
            return .bool(source.objectShape(for: type) != nil)
        case "isSynchronized":
            return .bool(source.objectShape(for: type)?.isSynchronized == true)
        case "isIsolated":
            return .bool(source.objectShape(for: type)?.isIsolated == true)
        case "isEscapable":
            return .bool(LilaTypeChecker.satisfiesEscapable(type, source: source.nominalSource))
        case "isLocal":
            return .bool(LilaTypeChecker.containsLocalType(type, source: source.nominalSource))
        case "isCopyable":
            return .bool(LilaTypeChecker.satisfiesCopyable(type, source: source.nominalSource))
        case "hasDeinit":
            return .bool(!LilaTypeChecker.satisfiesNoDeinit(type, source: source.nominalSource))
        case "isNoDeinit":
            return .bool(LilaTypeChecker.satisfiesNoDeinit(type, source: source.nominalSource))
        case "isFrozen":
            return .bool(LilaTypeChecker.isFrozenType(type, source: source.nominalSource))
        case "isUnion":
            return .bool(source.unionExists(for: type))
        case "isNewtype":
            guard case .custom(let name) = type else { return .bool(false) }
            return .bool(source.newtypeExists(named: name))
        case "isFunction":
            if case .function = type { return .bool(true) }
            return .bool(false)
        case "isPointer":
            if case .pointer(.single(isMutable: false), .invocation) = type { return .bool(false) }
            if case .pointer = type { return .bool(true) }
            return .bool(false)
        case "isInvocation":
            if case .pointer(.single(isMutable: false), .invocation) = type { return .bool(true) }
            if case .invocation = type { return .bool(true) }
            return .bool(false)
        case "isThreadHandle":
            if case .threadHandle = type { return .bool(true) }
            return .bool(false)
        case "isMoveSlice":
            switch type {
            case .generic(let name, _):
                return .bool(name == LilaStdlibNames.moveSlice)
            case .custom(let name):
                return .bool(IRLayoutSpecialClassifier.matchesGenericName(name, base: LilaStdlibNames.moveSlice))
            default:
                return .bool(false)
            }
        case "isPending":
            var t = type
            var visited = Set<LilaType>()
            while visited.insert(t).inserted {
                if case .custom(let name) = t, let aliased = source.typeAlias(named: name) {
                    t = aliased
                    continue
                }
                if case .localComposite(let inner) = t {
                    t = inner
                    continue
                }
                break
            }
            switch t {
            case .pendingHandle:
                return .bool(true)
            case .generic(let name, _):
                return .bool(name == LilaStdlibNames.pendingType)
            case .custom(let name):
                return .bool(
                    name == LilaStdlibNames.pendingType
                        || name.hasPrefix("\(LilaStdlibNames.pendingType)__mono<")
                )
            default:
                return .bool(false)
            }
        case "isVoid":
            return .bool(type == .void)
        case "isConcrete":
            return .bool(isConcrete(type, source: source))
        case "pointee":
            guard case .pointer(_, let pointee) = type else { return nil }
            return .reflectType(pointee)
        case "isPointerMutable":
            guard case .pointer(let kind, _) = type else { return nil }
            return .bool(kind.isMutable)
        default:
            return nil
        }
    }

    static func evaluateTargetedThrowing(
        method: String,
        type: LilaType,
        source: LilaReflectTypeQuerySource
    ) throws -> VMValue {
        if let value = evaluateTargeted(method: method, type: type, source: source) {
            return value
        }
        switch method {
        case "tupleArity":
            let t = unwrapLocalComposite(type)
            throw LilaCompileError.comptimeError(
                "reflect.tupleArity requires a tuple type, found '\(t.descriptionName)'"
            )
        case "pointee":
            throw LilaCompileError.comptimeError(
                "reflect.pointee requires a pointer type, found '\(type.descriptionName)'"
            )
        case "isPointerMutable":
            throw LilaCompileError.comptimeError(
                "reflect.isPointerMutable requires a pointer type, found '\(type.descriptionName)'"
            )
        default:
            throw LilaCompileError.comptimeError(
                "internal error: unhandled pure reflect query '\(method)'"
            )
        }
    }

    private static func kind(_ rawType: LilaType, source: LilaReflectTypeQuerySource) -> String {
        let t = unwrapLocalComposite(rawType)
        if case .custom(let name) = t {
            if source.newtypeExists(named: name) { return "newtype" }
            if let shape = source.structShape(named: name) {
                if let callableKind = shape.callableKind {
                    switch callableKind {
                    case .closure: return "closure"
                    case .functionItem: return "functionItem"
                    }
                }
                return "struct"
            }
            if source.objectShape(named: name) != nil { return "object" }
            if source.unionExists(named: name) { return "union" }
        }
        if case .generic(let base, _) = t {
            if source.structShape(named: base) != nil { return "struct" }
            if source.objectShape(named: base) != nil { return "object" }
            if source.unionExists(named: base) { return "union" }
        }
        if case .function = t { return "function" }
        if case .erasedClosure = t { return "erasedClosure" }
        if case .pointer(.single(isMutable: false), .invocation) = t { return "invocation" }
        if case .pointer = t { return "pointer" }
        if case .invocation = t { return "invocation" }
        if case .threadHandle = t { return "threadHandle" }
        if case .pendingHandle = t { return "pendingHandle" }
        if case .void = t { return "void" }
        if case .tuple = t { return "tuple" }
        return "primitive"
    }

    private static func isConcrete(_ type: LilaType, source: LilaReflectTypeQuerySource) -> Bool {
        switch type {
        case .selfType, .associated:
            return false
        case .custom(let name):
            return source.structShape(named: name) != nil
                || source.objectShape(named: name) != nil
                || source.unionExists(named: name)
                || source.newtypeExists(named: name)
        case .generic(_, let args):
            return args.allSatisfy { arg in
                if case .constant = arg { return true }
                return isConcrete(arg, source: source)
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return true
        case .tuple(let elements):
            return elements.allSatisfy { isConcrete($0, source: source) }
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem), .localComposite(let elem):
            return isConcrete(elem, source: source)
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            return params.allSatisfy { isConcrete($0.type, source: source) }
                && isConcrete(returnType, source: source)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return isConcrete(returnType, source: source)
        }
    }
}
