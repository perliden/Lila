// LilaPointerChecker.swift
//
// Static pointer, access-mode, lifetime/escape, move-tracking, conversion-matrix,
// and call-site exclusivity checking for LILA.

import Foundation

/// Stable diagnostic codes for pointer, access, and lifetime checks (LP001–LP016).
public enum LilaPointerDiagnosticCode: String, Equatable, Hashable, Sendable {
    case LP001 = "LP001" // use after takes
    case LP002 = "LP002" // cannot copy single access
    case LP003 = "LP003" // write through read-only access
    case LP004 = "LP004" // mutable access from read-only source
    case LP005 = "LP005" // local access escapes
    case LP006 = "LP006" // local mutable multiple access not permitted
    case LP007 = "LP007" // conflicting access
    case LP008 = "LP008" // local type not allowed here
    case LP009 = "LP009" // conversion not permitted
    case LP010 = "LP010" // takes on unsupported operand
    case LP011 = "LP011" // non-copyable value copied
    case LP012 = "LP012" // invalid parameter modifier
    case LP013 = "LP013" // resource type behind multiple ptr
    case LP014 = "LP014" // pointer from non-fresh value
    case LP015 = "LP015" // call-site marker mismatch
    case LP016 = "LP016" // weakening conversion
}

extension LilaTypeChecker {
    public struct VarKey: Equatable, Hashable, Sendable {
        public let scopeDepth: Int
        public let name: String

        public init(scopeDepth: Int, name: String) {
            self.scopeDepth = scopeDepth
            self.name = name
        }
    }

    public struct AccessPath: Equatable, Hashable, Sendable {
        public let rootScopeDepth: Int
        public let rootName: String
        public let fields: [String]

        public init(rootScopeDepth: Int, rootName: String, fields: [String] = []) {
            self.rootScopeDepth = rootScopeDepth
            self.rootName = rootName
            self.fields = fields
        }

        public func appending(_ field: String) -> AccessPath {
            AccessPath(rootScopeDepth: rootScopeDepth, rootName: rootName, fields: fields + [field])
        }

        public func overlaps(_ other: AccessPath) -> Bool {
            guard rootScopeDepth == other.rootScopeDepth && rootName == other.rootName else {
                return false
            }
            let prefixCount = min(fields.count, other.fields.count)
            return fields.prefix(prefixCount) == other.fields.prefix(prefixCount)
        }
    }

    public enum BorrowLockMode: Equatable, Hashable, Sendable {
        case read
        case exclusive
    }

    public struct ProvenanceRoot: Equatable, Hashable, Sendable {
        public let path: AccessPath
        public let mode: BorrowLockMode

        public init(path: AccessPath, mode: BorrowLockMode) {
            self.path = path
            self.mode = mode
        }
    }

    public struct ActiveBorrowLock: Equatable, Hashable, Sendable {
        public let ownerScopeDepth: Int
        public let ownerVarName: String
        public let ownerPath: AccessPath?
        public let roots: [ProvenanceRoot]

        public init(ownerScopeDepth: Int, ownerVarName: String, ownerPath: AccessPath? = nil, roots: [ProvenanceRoot]) {
            self.ownerScopeDepth = ownerScopeDepth
            self.ownerVarName = ownerVarName
            self.ownerPath = ownerPath
            self.roots = roots
        }
    }

    static let tempRootDepth = Int.max

    enum PointerTypePosition {
        case variable(name: String)
        case field(owner: String, name: String)
        case localField(owner: String, name: String)
        case param(callable: String, name: String)
        case returnType(callable: String)
        case returnTypeWithLifetime(callable: String)
        case localPointerPointee(context: String)
        case other(context: String)
    }

    enum PointerSourceKind {
        case ordinaryVar
        case ordinaryLet
        case temporary
        case singlePtr
        case singleMutPtr
        case multiplePtr
        case multipleMutPtr
        case localPtr
        case localMutPtr
        case localMultiplePtr
        case isolatedPtr
        case isolatedMutPtr
    }

    /// Unified semantic borrow/ownership capability for parameters and receivers.
    /// Aligns today's `local [mut|multiple] ptr` modes with Option B automatic read-only
    /// borrows so `local ptr` can later be replaced by explicit `borrow` / `mut borrow`
    /// (and tied return borrows) without redesigning exclusivity, escape, or ownership rules.
    enum BorrowCapability: Equatable, Hashable, Sendable {
        /// Small scalar or handle copied directly by value (no live borrow).
        case valueCopy
        /// Temporary, non-owning read-only borrow (Option B aggregates/strings, `local ptr`, `local multiple ptr`).
        case sharedBorrow(isExplicitLocal: Bool)
        /// Temporary, non-owning exclusive mutable borrow (`local mut ptr`, `mutating self`, future `mut borrow`).
        case exclusiveBorrow
        /// Persistent ownership transfer (`takes single [mut] ptr`, future `takes` values/closures).
        case ownedTransfer(isMutable: Bool)
        /// Persistent shared handle (`multiple [mut] ptr`).
        case persistentShared(isMutable: Bool)
        /// Region-confined internal pointer handle (`isolated ptr`).
        case isolatedHandle

        var isBorrow: Bool {
            switch self {
            case .sharedBorrow, .exclusiveBorrow: return true
            default: return false
            }
        }

        var isSharedBorrow: Bool {
            if case .sharedBorrow = self { return true }
            return false
        }

        var isExclusive: Bool {
            switch self {
            case .exclusiveBorrow, .ownedTransfer, .persistentShared(isMutable: true):
                return true
            default:
                return false
            }
        }

        var isNonEscapingLocal: Bool {
            switch self {
            case .sharedBorrow(isExplicitLocal: true), .exclusiveBorrow:
                return true
            default:
                return false
            }
        }

        var isMutableAccess: Bool {
            switch self {
            case .exclusiveBorrow, .ownedTransfer(isMutable: true), .persistentShared(isMutable: true):
                return true
            default:
                return false
            }
        }

        var transfersOwnershipToCallee: Bool {
            if case .ownedTransfer = self { return true }
            return false
        }
    }

    struct CallAccessRecord {
        let capability: BorrowCapability
        let path: AccessPath?
        let provenance: [ProvenanceRoot]
        let isExclusive: Bool
        let isTemp: Bool
        let takesVar: VarKey?
    }

    enum ParamAccessMode {
        case localPtr
        case localMutPtr
        case localMultiplePtr
        case localMutableView
        case multiplePtr
        case multipleMutPtr
        case takesSinglePtr
        case takesSingleMutPtr
        case isolatedPtr
        case borrowed
        case byValue

        var borrowCapability: BorrowCapability {
            switch self {
            case .localPtr, .localMultiplePtr: return .sharedBorrow(isExplicitLocal: true)
            case .localMutPtr, .localMutableView: return .exclusiveBorrow
            case .multiplePtr: return .persistentShared(isMutable: false)
            case .multipleMutPtr: return .persistentShared(isMutable: true)
            case .takesSinglePtr: return .ownedTransfer(isMutable: false)
            case .takesSingleMutPtr: return .ownedTransfer(isMutable: true)
            case .isolatedPtr: return .isolatedHandle
            case .borrowed: return .sharedBorrow(isExplicitLocal: false)
            case .byValue: return .valueCopy
            }
        }

        var expectedMarker: LilaArgMarker {
            switch self {
            case .localMutPtr, .multipleMutPtr: return .mut
            case .takesSinglePtr, .takesSingleMutPtr: return .takes
            default: return .none
            }
        }

        var isExclusive: Bool { borrowCapability.isExclusive }

        var isLocal: Bool { borrowCapability.isNonEscapingLocal }

        var baseType: (LilaType) -> LilaType {
            switch self {
            case .localPtr: return { .pointer(.local(isMultiple: false, isMutable: false), $0) }
            case .localMutPtr: return { .pointer(.local(isMultiple: false, isMutable: true), $0) }
            case .localMultiplePtr: return { .pointer(.local(isMultiple: true, isMutable: false), $0) }
            case .multiplePtr: return { .pointer(.multiple(isMutable: false), $0) }
            case .multipleMutPtr: return { .pointer(.multiple(isMutable: true), $0) }
            case .takesSinglePtr: return { .pointer(.single(isMutable: false), $0) }
            case .takesSingleMutPtr: return { .pointer(.single(isMutable: true), $0) }
            case .isolatedPtr: return { .pointer(.isolated, $0) }
            case .localMutableView, .borrowed, .byValue: return { $0 }
            }
        }
    }

    // MARK: - Pointer Type Validation & Resource Boundaries

    static func isLocalCompositeType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var current = type
        var visited = Set<String>()
        while true {
            switch current {
            case .localComposite(let inner):
                current = inner
            case .custom(let name):
                guard visited.insert(name).inserted else { return false }
                if let aliasT = env.lookupTypeAlias(name) {
                    current = aliasT
                    continue
                }
                if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                    return obj.isLocal
                }
                if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                    return st.isLocal
                }
                return false
            case .generic(let baseName, _):
                let mangled = mangleType(current)
                if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                    return obj.isLocal
                }
                if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                    return st.isLocal
                }
                return false
            default:
                return false
            }
        }
    }

    static func containsLocalType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsLocalType(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsLocalType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .pointer(let kind, let pointee):
            if kind.isLocal { return true }
            return containsLocalType(pointee, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .localComposite:
            return true
        case .buffer(let elem):
            return containsLocalType(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsLocalType(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsLocalType(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isLocal { return true }
                return obj.fields.contains { containsLocalType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                if st.isLocal { return true }
                return st.fields.contains { containsLocalType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.contains { v in
                    v.fields.contains { containsLocalType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
                }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                if obj.isLocal { return true }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                if obj.fields.contains(where: {
                    containsLocalType(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }) {
                    return true
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                if st.isLocal { return true }
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                if st.fields.contains(where: {
                    containsLocalType(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }) {
                    return true
                }
            }
            if let u = env.instantiatedUnions[mangled] ?? env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                if u.variants.contains(where: { v in
                    v.fields.contains {
                        containsLocalType(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                    }
                }) {
                    return true
                }
            }
            return args.contains { containsLocalType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
        default:
            return false
        }
    }

    static func containsLocalMutPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsLocalMutPtr(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsLocalMutPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .pointer(let kind, _):
            return kind.isLocal && kind.isMutable
        case .localComposite(let inner):
            return containsLocalMutPtr(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .buffer(let elem):
            return containsLocalMutPtr(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsLocalMutPtr(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsLocalMutPtr(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.fields.contains { containsLocalMutPtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains { containsLocalMutPtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains {
                    containsLocalMutPtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains {
                    containsLocalMutPtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            return false
        default:
            return false
        }
    }

    static func isIsolatedObjectType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var current = type
        var visited = Set<String>()
        while case .custom(let name) = current {
            guard visited.insert(name).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                current = aliasT
                continue
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.isIsolated
            }
            return false
        }
        if case .generic(let baseName, _) = current {
            let mangled = mangleType(current)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                return obj.isIsolated
            }
        }
        return false
    }

    static func containsIsolatedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsIsolatedObject(type, env: env, visited: &visited)
    }

    private static func containsIsolatedObject(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .custom(let name):
            guard visited.insert(type).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsIsolatedObject(aliasT, env: env, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsIsolatedObject(nt.baseRuntimeType, env: env, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isIsolated { return true }
                return obj.fields.contains { containsIsolatedObject($0.type, env: env, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains { containsIsolatedObject($0.type, env: env, visited: &visited) }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.contains { v in
                    v.fields.contains { containsIsolatedObject($0.type, env: env, visited: &visited) }
                }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                if obj.isIsolated { return true }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains {
                    containsIsolatedObject(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, visited: &visited)
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains {
                    containsIsolatedObject(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, visited: &visited)
                }
            }
            if let u = env.instantiatedUnions[mangled] ?? env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return u.variants.contains { v in
                    v.fields.contains {
                        containsIsolatedObject(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, visited: &visited)
                    }
                }
            }
            return args.contains { containsIsolatedObject($0, env: env, visited: &visited) }
        case .buffer(let elem):
            return containsIsolatedObject(elem, env: env, visited: &visited)
        case .pointer(_, let pointee):
            return containsIsolatedObject(pointee, env: env, visited: &visited)
        default:
            return false
        }
    }

    /// Returns a description if `type` contains or reaches an `isolated ptr` outside an `isolated object` boundary.
    /// Stops at `isolated object` itself because an `isolated object` encapsulates its own internal pointers.
    static func containsIsolatedPtr(_ type: LilaType, ctx: CheckContext) -> String? {
        var visited = Set<LilaType>()
        return containsIsolatedPtr(type, ctx: ctx, visited: &visited)
    }

    private static func containsIsolatedPtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .pointer(let kind, let inner):
            if kind == .isolated {
                return type.descriptionName
            }
            return containsIsolatedPtr(inner, ctx: ctx, visited: &visited)
        case .buffer(let elem):
            return containsIsolatedPtr(elem, ctx: ctx, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsIsolatedPtr(ret, ctx: ctx, visited: &visited)
        case .function(let params, let ret, _, _):
            for p in params {
                if let hit = containsIsolatedPtr(p, ctx: ctx, visited: &visited) { return hit }
            }
            return containsIsolatedPtr(ret, ctx: ctx, visited: &visited)
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil { return nil }
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return containsIsolatedPtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return containsIsolatedPtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                for f in st.fields {
                    if let hit = containsIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return hit }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isIsolated { return nil }
                for f in obj.fields {
                    if let hit = containsIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return hit }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let hit = containsIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return hit }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            if visited.contains(type) { return nil }
            visited.insert(type)
            let mangled = mangleType(type)
            if let obj = ctx.env.instantiatedObjects[mangled] ?? ctx.env.lookupObject(baseName), obj.isIsolated {
                return nil
            }
            for arg in args {
                if let hit = containsIsolatedPtr(arg, ctx: ctx, visited: &visited) { return hit }
            }
            if let st = ctx.env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsIsolatedPtr(subType, ctx: ctx, visited: &visited) { return hit }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsIsolatedPtr(subType, ctx: ctx, visited: &visited) { return hit }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let hit = containsIsolatedPtr(subType, ctx: ctx, visited: &visited) { return hit }
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func validateIsolatedPtrPointee(
        _ pointee: LilaType,
        ctx: CheckContext
    ) throws {
        if case .pointer = pointee {
            throw LilaCompileError.pointerError(
                code: .LP009,
                message: "pointer-to-pointer types ('isolated ptr \(pointee.descriptionName)') are not permitted"
            )
        }
        if isSynchronizedObjectType(pointee, env: ctx.env) {
            throw LilaCompileError.pointerError(
                code: .LP009,
                message: "synchronized object '\(pointee.descriptionName)' cannot be wrapped in 'isolated ptr'"
            )
        }
        var visited = Set<LilaType>()
        if let reason = findResourceViolationForIsolatedPtr(pointee, ctx: ctx, visited: &visited) {
            throw LilaCompileError.pointerError(
                code: .LP013,
                message: "type '\(pointee.descriptionName)' cannot be placed behind 'isolated ptr': \(reason)"
            )
        }
    }

    private static func findResourceViolationForIsolatedPtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .string, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .bool, .void, .constant, .reflectDescriptor:
            return nil
        case .invocation:
            return "contains non-copyable 'Invocation' type"
        case .threadHandle:
            return "contains non-copyable 'LiThreadHandle' type"
        case .buffer(let elem):
            return findResourceViolationForIsolatedPtr(elem, ctx: ctx, visited: &visited)
        case .pointer(let kind, let inner):
            switch kind {
            case .single:
                return "contains 'single' pointer field of type '\(type.descriptionName)'"
            case .multiple:
                return "contains 'multiple' pointer field of type '\(type.descriptionName)'"
            case .local:
                return "contains 'local' pointer field of type '\(type.descriptionName)'"
            case .isolated:
                return findResourceViolationForIsolatedPtr(inner, ctx: ctx, visited: &visited)
            }
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil { return nil }
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return findResourceViolationForIsolatedPtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return findResourceViolationForIsolatedPtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                if st.isLocal {
                    return "contains 'local struct \(name)'"
                }
                if st.deinitBody != nil {
                    return "struct '\(name)' declares 'deinit'"
                }
                for f in st.fields {
                    if let r = findResourceViolationForIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return r }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return nil }
                if obj.isLocal {
                    return "contains 'local object \(name)'"
                }
                if obj.isIsolated {
                    return "isolated object '\(name)' cannot be placed behind 'isolated ptr'; own it directly as a field instead"
                }
                if obj.deinitDecl != nil {
                    return "object '\(name)' declares 'deinit'"
                }
                for f in obj.fields {
                    if let r = findResourceViolationForIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return r }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let r = findResourceViolationForIsolatedPtr(f.type, ctx: ctx, visited: &visited) { return r }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let st = ctx.env.lookupStruct(baseName) {
                if st.deinitBody != nil {
                    return "struct '\(baseName)' declares 'deinit'"
                }
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForIsolatedPtr(subType, ctx: ctx, visited: &visited) { return r }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return nil }
                if obj.isIsolated {
                    return "isolated object '\(baseName)' cannot be placed behind 'isolated ptr'; own it directly as a field instead"
                }
                if obj.deinitDecl != nil {
                    return "object '\(baseName)' declares 'deinit'"
                }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForIsolatedPtr(subType, ctx: ctx, visited: &visited) { return r }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let r = findResourceViolationForIsolatedPtr(subType, ctx: ctx, visited: &visited) { return r }
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func isSynchronizedObjectType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var current = type
        var visited = Set<String>()
        while case .custom(let name) = current {
            guard visited.insert(name).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                current = aliasT
                continue
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.isSynchronized
            }
            return false
        }
        if case .generic(let baseName, _) = current {
            let mangled = mangleType(current)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                return obj.isSynchronized
            }
        }
        return false
    }

    static func validatePointerType(
        _ type: LilaType,
        position: PointerTypePosition,
        isTakes: Bool,
        isComptime: Bool = false,
        isMutable: Bool = false,
        ctx: CheckContext
    ) throws {
        if isMutable {
            guard isLocalCompositeType(type, env: ctx.env) else {
                throw LilaCompileError.pointerError(
                    code: .LP012,
                    message: "'var' parameter modifier is only supported for 'local' composite view types, found '\(type.descriptionName)'"
                )
            }
        }
        if isComptime {
            guard isTakes,
                  case .pointer(.single(isMutable: false), .invocation) = type else {
                throw LilaCompileError.pointerError(
                    code: .LP012,
                    message: "'comptime' parameter modifier requires 'takes' and 'single ptr Invocation<R>', found '\(type.descriptionName)'"
                )
            }
        }
        if isTakes {
            guard case .pointer(let kind, let pointee) = type else {
                throw LilaCompileError.pointerError(
                    code: .LP012,
                    message: "'takes' parameter modifier requires a 'single ptr' or 'single mut ptr' type, found '\(type.descriptionName)'"
                )
            }
            if kind == .local(isMultiple: true, isMutable: true) {
                throw LilaCompileError.pointerError(
                    code: .LP006,
                    message: "'local multiple mut ptr' is not permitted"
                )
            }
            if kind.isLocal {
                throw LilaCompileError.pointerError(
                    code: .LP012,
                    message: "'takes' cannot be combined with local access '\(kind.modifierDescription)'"
                )
            }
            if case .multiple = kind {
                throw LilaCompileError.pointerError(
                    code: .LP012,
                    message: "'takes' is not allowed on '\(kind.modifierDescription)'"
                )
            }
            if case .pointer = pointee {
                throw LilaCompileError.pointerError(
                    code: .LP009,
                    message: "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                )
            }
            if isSynchronizedObjectType(pointee, env: ctx.env) {
                throw LilaCompileError.pointerError(
                    code: .LP009,
                    message: "synchronized object '\(pointee.descriptionName)' is already implicitly shared and cannot be wrapped in '\(kind.modifierDescription)'"
                )
            }
            try validatePointerType(pointee, position: .other(context: "pointee of '\(type.descriptionName)'"), isTakes: false, ctx: ctx)
            return
        }

        switch type {
        case .pointer(let kind, let pointee):
            if kind == .local(isMultiple: true, isMutable: true) {
                throw LilaCompileError.pointerError(
                    code: .LP006,
                    message: "'local multiple mut ptr' is not permitted"
                )
            }
            if case .pointer(let innerKind, _) = pointee {
                let allowedNested = kind.isLocal && !kind.isLocalMultiple && (innerKind.isSingle || innerKind.isMultiple)
                if !allowedNested {
                    throw LilaCompileError.pointerError(
                        code: .LP009,
                        message: "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                    )
                }
            }
            if !kind.isLocal && isSynchronizedObjectType(pointee, env: ctx.env) {
                throw LilaCompileError.pointerError(
                    code: .LP009,
                    message: "synchronized object '\(pointee.descriptionName)' is already implicitly shared and cannot be wrapped in '\(kind.modifierDescription)'"
                )
            }
            if kind.isLocal {
                switch position {
                case .param, .localField, .returnTypeWithLifetime:
                    break
                case .variable:
                    if kind.isLocalMultiple {
                        throw LilaCompileError.pointerError(
                            code: .LP008,
                            message: "local access type '\(type.descriptionName)' is not allowed outside function parameter modes"
                        )
                    }
                case .field, .returnType, .localPointerPointee, .other:
                    throw LilaCompileError.pointerError(
                        code: .LP008,
                        message: "local access type '\(type.descriptionName)' is not allowed outside function parameter modes"
                    )
                }
            } else if case .single = kind {
                if case .param(let callable, let pName) = position {
                    throw LilaCompileError.pointerError(
                        code: .LP012,
                        message: "parameter '\(pName)' of '\(callable)' has type '\(type.descriptionName)' and must use 'takes'"
                    )
                }
            } else if case .multiple = kind {
                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: type, ctx: ctx)
            } else if case .isolated = kind {
                try validateIsolatedPtrPointee(pointee, ctx: ctx)
            }
            let pointeePos: PointerTypePosition = kind.isLocal
                ? .localPointerPointee(context: "pointee of '\(type.descriptionName)'")
                : .other(context: "pointee of '\(type.descriptionName)'")
            try validatePointerType(pointee, position: pointeePos, isTakes: false, ctx: ctx)

        case .generic(_, let args):
            if containsLocalType(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                switch position {
                case .param, .localField, .variable, .returnTypeWithLifetime, .localPointerPointee:
                    break
                case .field(let owner, let fieldName):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "non-local field '\(owner).\(fieldName)' cannot contain local type '\(type.descriptionName)'"
                    )
                case .returnType(let callable):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "function '\(callable)' returning local type '\(type.descriptionName)' must declare '@lifetime(...)'"
                    )
                case .other(let context):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "local type '\(type.descriptionName)' is not allowed in \(context)"
                    )
                }
            }
            for arg in args {
                try validatePointerType(arg, position: .other(context: "generic argument"), isTakes: false, ctx: ctx)
            }

        case .custom, .localComposite:
            if containsLocalType(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                switch position {
                case .param, .localField, .variable, .returnTypeWithLifetime, .localPointerPointee:
                    break
                case .field(let owner, let fieldName):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "non-local field '\(owner).\(fieldName)' cannot contain local type '\(type.descriptionName)'"
                    )
                case .returnType(let callable):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "function '\(callable)' returning local type '\(type.descriptionName)' must declare '@lifetime(...)'"
                    )
                case .other(let context):
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "local type '\(type.descriptionName)' is not allowed in \(context)"
                    )
                }
            }

        case .buffer(let elem):
            try validatePointerType(elem, position: .other(context: "buffer element"), isTakes: false, ctx: ctx)

        case .function(let params, let ret, _, _):
            for p in params {
                try validatePointerType(p, position: .other(context: "function parameter"), isTakes: false, ctx: ctx)
            }
            try validatePointerType(ret, position: .other(context: "function return type"), isTakes: false, ctx: ctx)

        case .invocation(let ret, _, _):
            try validatePointerType(ret, position: .other(context: "invocation return type"), isTakes: false, ctx: ctx)

        case .threadHandle(let ret):
            try validatePointerType(ret, position: .other(context: "thread handle return type"), isTakes: false, ctx: ctx)

        case .associated(let base, _):
            try validatePointerType(base, position: .other(context: "associated base"), isTakes: false, ctx: ctx)

        default:
            break
        }
    }

    static func validateMultiplePtrResourceBoundary(
        pointee: LilaType,
        pointerType: LilaType,
        ctx: CheckContext
    ) throws {
        var visited = Set<LilaType>()
        if let reason = findResourceViolationForMultiplePtr(pointee, ctx: ctx, visited: &visited) {
            throw LilaCompileError.pointerError(
                code: .LP013,
                message: "type '\(pointee.descriptionName)' cannot be placed behind '\(pointerType.descriptionName)': \(reason)"
            )
        }
    }

    private static func findResourceViolationForMultiplePtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .string, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .bool, .void, .constant, .reflectDescriptor:
            return nil
        case .invocation:
            return "contains non-copyable 'Invocation' type"
        case .threadHandle:
            return "contains non-copyable 'LiThreadHandle' type"
        case .buffer(let elem):
            return findResourceViolationForMultiplePtr(elem, ctx: ctx, visited: &visited)
        case .pointer(let kind, let inner):
            if case .single = kind {
                return "contains 'single' pointer field of type '\(type.descriptionName)'"
            }
            if case .isolated = kind {
                return "contains 'isolated' pointer field of type '\(type.descriptionName)'"
            }
            return findResourceViolationForMultiplePtr(inner, ctx: ctx, visited: &visited)
        case .custom(let name):
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return findResourceViolationForMultiplePtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return findResourceViolationForMultiplePtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                if st.isLocal {
                    return "contains 'local struct \(name)'"
                }
                if st.deinitBody != nil {
                    return "struct '\(name)' declares 'deinit'"
                }
                for f in st.fields {
                    if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                        return r
                    }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return nil }
                if obj.isLocal {
                    return "contains 'local object \(name)'"
                }
                if obj.isIsolated {
                    return "isolated object '\(name)' cannot be placed behind 'multiple ptr'"
                }
                if obj.deinitDecl != nil {
                    return "object '\(name)' declares 'deinit'"
                }
                for f in obj.fields {
                    if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                        return r
                    }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                            return r
                        }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let st = ctx.env.lookupStruct(baseName) {
                if st.deinitBody != nil {
                    return "struct '\(baseName)' declares 'deinit'"
                }
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) {
                        return r
                    }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return nil }
                if obj.isIsolated {
                    return "isolated object '\(baseName)' cannot be placed behind 'multiple ptr'"
                }
                if obj.deinitDecl != nil {
                    return "object '\(baseName)' declares 'deinit'"
                }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) {
                        return r
                    }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) {
                            return r
                        }
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func typeHasDeinit(_ type: LilaType, ctx: CheckContext) -> Bool {
        var visited = Set<LilaType>()
        var worklist: [LilaType] = [type]
        while let current = worklist.popLast() {
            switch current {
            case .pointer(_, let inner):
                worklist.append(inner)
            case .buffer(let elem):
                worklist.append(elem)
            case .custom(let name):
                if ctx.activeTypeParams[name] != nil { continue }
                if !visited.insert(current).inserted { continue }
                if let aliasT = ctx.env.lookupTypeAlias(name) {
                    worklist.append(aliasT)
                } else if let nt = ctx.env.lookupNewtype(name) {
                    worklist.append(nt.baseRuntimeType)
                } else if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                    if st.deinitBody != nil { return true }
                    for f in st.fields { worklist.append(f.type) }
                } else if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                    if obj.deinitDecl != nil { return true }
                    for f in obj.fields { worklist.append(f.type) }
                } else if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                    for v in u.variants {
                        for f in v.fields { worklist.append(f.type) }
                    }
                }
            case .generic(let baseName, let args):
                if !visited.insert(current).inserted { continue }
                if let st = ctx.env.lookupStruct(baseName) {
                    if st.deinitBody != nil { return true }
                    let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for f in st.fields {
                        worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                    }
                } else if let obj = ctx.env.lookupObject(baseName) {
                    if obj.deinitDecl != nil { return true }
                    let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for f in obj.fields {
                        worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                    }
                } else if let u = ctx.env.lookupUnion(baseName) {
                    let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for v in u.variants {
                        for f in v.fields {
                            worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                        }
                    }
                } else {
                    for arg in args { worklist.append(arg) }
                }
            default:
                break
            }
        }
        return false
    }

    static func isNonCopyable(_ type: LilaType, ctx: CheckContext) -> Bool {
        var visited = Set<LilaType>()
        var worklist: [LilaType] = [type]
        while let current = worklist.popLast() {
            switch current {
            case .invocation, .threadHandle:
                return true
            case .pointer(let kind, _):
                switch kind {
                case .single:
                    return true
                case .local(_, isMutable: true):
                    return true
                case .local(_, isMutable: false), .multiple, .isolated:
                    break
                }
            case .localComposite(let inner):
                worklist.append(inner)
            case .buffer(let elem):
                worklist.append(elem)
            case .custom(let name):
                if ctx.activeTypeParams[name] != nil { continue }
                if !visited.insert(current).inserted { continue }
                if let aliasT = ctx.env.lookupTypeAlias(name) {
                    worklist.append(aliasT)
                } else if let nt = ctx.env.lookupNewtype(name) {
                    worklist.append(nt.baseRuntimeType)
                } else if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                    if st.deinitBody != nil { return true }
                    for f in st.fields { worklist.append(f.type) }
                } else if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                    if obj.isSynchronized { continue }
                    if obj.isIsolated || obj.deinitDecl != nil { return true }
                    for f in obj.fields { worklist.append(f.type) }
                } else if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                    for v in u.variants {
                        for f in v.fields { worklist.append(f.type) }
                    }
                }
            case .generic(let baseName, let args):
                if !visited.insert(current).inserted { continue }
                if let st = ctx.env.lookupStruct(baseName) {
                    if st.deinitBody != nil { return true }
                    let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for f in st.fields {
                        worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                    }
                } else if let obj = ctx.env.lookupObject(baseName) {
                    if obj.isSynchronized { continue }
                    if obj.isIsolated || obj.deinitDecl != nil { return true }
                    let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for f in obj.fields {
                        worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                    }
                } else if let u = ctx.env.lookupUnion(baseName) {
                    let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                    for v in u.variants {
                        for f in v.fields {
                            worklist.append(substituteTypeRaw(f.type, map: subMap, selfType: current))
                        }
                    }
                }
            default:
                break
            }
        }
        return false
    }

    // MARK: - Isolation Type Queries

    static func validateIsolatedFieldType(
        _ type: LilaType,
        objectName: String,
        fieldName: String,
        ctx: CheckContext
    ) throws {
        if let offending = containsMultiplePtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "A 'multiple ptr' cannot be isolated (field '\(objectName).\(fieldName)' reaches '\(offending)'). Declare this field 'private' or 'public'."
            )
        }
    }

    static func containsMultiplePtr(_ type: LilaType, ctx: CheckContext) -> String? {
        var visited = Set<LilaType>()
        return containsMultiplePtr(type, ctx: ctx, visited: &visited)
    }

    private static func containsMultiplePtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .pointer(let kind, let inner):
            if case .multiple = kind {
                return type.descriptionName
            }
            if case .single = kind {
                return containsMultiplePtr(inner, ctx: ctx, visited: &visited)
            }
            if case .isolated = kind {
                return containsMultiplePtr(inner, ctx: ctx, visited: &visited)
            }
            return nil
        case .buffer(let elem):
            return containsMultiplePtr(elem, ctx: ctx, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsMultiplePtr(ret, ctx: ctx, visited: &visited)
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil { return nil }
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return containsMultiplePtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return containsMultiplePtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                for f in st.fields {
                    if let hit = containsMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return nil }
                for f in obj.fields {
                    if let hit = containsMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let hit = containsMultiplePtr(f.type, ctx: ctx, visited: &visited) {
                            return hit
                        }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            if visited.contains(type) { return nil }
            visited.insert(type)
            if (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray), let elem = args.first {
                if let hit = containsMultiplePtr(elem, ctx: ctx, visited: &visited) {
                    return hit
                }
            }
            if let st = ctx.env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsMultiplePtr(subType, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return nil }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsMultiplePtr(subType, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let hit = containsMultiplePtr(subType, ctx: ctx, visited: &visited) {
                            return hit
                        }
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func isPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        var visited = Set<LilaType>()
        return isPointerFree(type, ctx: ctx, visited: &visited)
    }

    private static func isPointerFree(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .pointer, .invocation, .threadHandle, .localComposite:
            return false
        case .buffer(let elem):
            return isPointerFree(elem, ctx: ctx, visited: &visited)
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil { return true }
            if visited.contains(type) { return true }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return isPointerFree(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return isPointerFree(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                if st.isLocal { return false }
                return st.fields.allSatisfy { isPointerFree($0.type, ctx: ctx, visited: &visited) }
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return true }
                if obj.isIsolated || obj.isLocal { return false }
                return obj.fields.allSatisfy { isPointerFree($0.type, ctx: ctx, visited: &visited) }
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { isPointerFree($0.type, ctx: ctx, visited: &visited) }
                }
            }
            return true
        case .generic(let baseName, let args):
            if visited.contains(type) { return true }
            visited.insert(type)
            if (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray), let elem = args.first {
                if !isPointerFree(elem, ctx: ctx, visited: &visited) {
                    return false
                }
            }
            if let st = ctx.env.lookupStruct(baseName) {
                if st.isLocal { return false }
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.allSatisfy { f in
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    return isPointerFree(subType, ctx: ctx, visited: &visited)
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return true }
                if obj.isIsolated || obj.isLocal { return false }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.allSatisfy { f in
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    return isPointerFree(subType, ctx: ctx, visited: &visited)
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { f in
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        return isPointerFree(subType, ctx: ctx, visited: &visited)
                    }
                }
            }
            return true
        default:
            return true
        }
    }

    static func isCopyableAndPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        !isNonCopyable(type, ctx: ctx) && isPointerFree(type, ctx: ctx)
    }

    // MARK: - Conversion Matrix (Section 7) & Automatic Read-Only Borrowing (Option B)

    /// Returns `true` when an ordinary (non-pointer) parameter of `type` is passed as an
    /// automatic read-only borrow rather than a small register/scalar value copy.
    static func isBorrowedValueType(_ type: LilaType, ctx: CheckContext) -> Bool {
        var visited = Set<LilaType>()
        return isBorrowedValueType(type, ctx: ctx, visited: &visited)
    }

    private static func isBorrowedValueType(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .reflectDescriptor, .constant, .inferred,
             .pointer, .invocation, .threadHandle:
            return false
        case .string, .buffer:
            return true
        case .selfType, .associated, .localComposite:
            return true
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil {
                return true
            }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return isBorrowedValueType(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return isBorrowedValueType(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                return !obj.isSynchronized
            }
            if ctx.env.instantiatedStructs[name] != nil || ctx.env.lookupStruct(name) != nil {
                return true
            }
            if ctx.env.instantiatedUnions[name] != nil || ctx.env.lookupUnion(name) != nil {
                return true
            }
            return false
        case .generic(let baseName, _):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = ctx.env.instantiatedObjects[mangled] ?? ctx.env.lookupObject(baseName) {
                return !obj.isSynchronized
            }
            return true
        }
    }

    static func paramAccessMode(for param: LilaParam, ctx: CheckContext) -> ParamAccessMode {
        if param.isTakes {
            if case .pointer(.single(let isMut), _) = param.type {
                return isMut ? .takesSingleMutPtr : .takesSinglePtr
            }
        }
        if param.isMutable && isLocalCompositeType(param.type, env: ctx.env) {
            return .localMutableView
        }
        if case .pointer(let kind, _) = param.type {
            switch kind {
            case .local(false, false): return .localPtr
            case .local(false, true): return .localMutPtr
            case .local(true, false): return .localMultiplePtr
            case .local(true, true): return .localMultiplePtr
            case .multiple(false): return .multiplePtr
            case .multiple(true): return .multipleMutPtr
            case .single(false): return .takesSinglePtr
            case .single(true): return .takesSingleMutPtr
            case .isolated: return .isolatedPtr
            }
        }
        return isBorrowedValueType(param.type, ctx: ctx) ? .borrowed : .byValue
    }

    /// Explicit conversion matrix from Implementer's Addendum §7.
    /// Returns `nil` when allowed, or the diagnostic code when rejected.
    static func checkPointerConversion(
        source: PointerSourceKind,
        target: ParamAccessMode,
        isNonCopyableValue: Bool
    ) -> LilaPointerDiagnosticCode? {
        switch (source, target) {
        // Row: ordinary var
        case (.ordinaryVar, .localPtr): return nil
        case (.ordinaryVar, .localMutPtr): return nil
        case (.ordinaryVar, .localMultiplePtr): return nil
        case (.ordinaryVar, .multiplePtr): return .LP014
        case (.ordinaryVar, .multipleMutPtr): return .LP014
        case (.ordinaryVar, .takesSinglePtr): return .LP010
        case (.ordinaryVar, .takesSingleMutPtr): return .LP010
        case (.ordinaryVar, .isolatedPtr): return .LP014
        case (.ordinaryVar, .borrowed), (.ordinaryVar, .byValue): return isNonCopyableValue ? .LP011 : nil

        // Row: ordinary let
        case (.ordinaryLet, .localPtr): return nil
        case (.ordinaryLet, .localMutPtr): return .LP004
        case (.ordinaryLet, .localMultiplePtr): return nil
        case (.ordinaryLet, .multiplePtr): return .LP014
        case (.ordinaryLet, .multipleMutPtr): return .LP014
        case (.ordinaryLet, .takesSinglePtr): return .LP010
        case (.ordinaryLet, .takesSingleMutPtr): return .LP010
        case (.ordinaryLet, .isolatedPtr): return .LP014
        case (.ordinaryLet, .borrowed), (.ordinaryLet, .byValue): return isNonCopyableValue ? .LP011 : nil

        // Row: temporary (newly constructed / rvalue)
        case (.temporary, .localPtr): return nil
        case (.temporary, .localMutPtr): return .LP004
        case (.temporary, .localMultiplePtr): return nil
        case (.temporary, .multiplePtr): return .LP009
        case (.temporary, .multipleMutPtr): return .LP009
        case (.temporary, .takesSinglePtr): return .LP010
        case (.temporary, .takesSingleMutPtr): return .LP010
        case (.temporary, .isolatedPtr): return nil
        case (.temporary, .borrowed), (.temporary, .byValue): return nil

        // Row: single ptr
        case (.singlePtr, .localPtr): return nil
        case (.singlePtr, .localMutPtr): return .LP004
        case (.singlePtr, .localMultiplePtr): return nil
        case (.singlePtr, .multiplePtr): return .LP009
        case (.singlePtr, .multipleMutPtr): return .LP009
        case (.singlePtr, .takesSinglePtr): return nil
        case (.singlePtr, .takesSingleMutPtr): return .LP004
        case (.singlePtr, .isolatedPtr): return .LP004
        case (.singlePtr, .borrowed), (.singlePtr, .byValue): return .LP009

        // Row: single mut ptr
        case (.singleMutPtr, .localPtr): return nil
        case (.singleMutPtr, .localMutPtr): return nil
        case (.singleMutPtr, .localMultiplePtr): return nil
        case (.singleMutPtr, .multiplePtr): return .LP009
        case (.singleMutPtr, .multipleMutPtr): return .LP009
        case (.singleMutPtr, .takesSinglePtr): return nil
        case (.singleMutPtr, .takesSingleMutPtr): return nil
        case (.singleMutPtr, .isolatedPtr): return nil
        case (.singleMutPtr, .borrowed), (.singleMutPtr, .byValue): return .LP009

        // Row: multiple ptr
        case (.multiplePtr, .localPtr): return nil
        case (.multiplePtr, .localMutPtr): return .LP004
        case (.multiplePtr, .localMultiplePtr): return nil
        case (.multiplePtr, .multiplePtr): return nil
        case (.multiplePtr, .multipleMutPtr): return .LP004
        case (.multiplePtr, .takesSinglePtr): return .LP010
        case (.multiplePtr, .takesSingleMutPtr): return .LP010
        case (.multiplePtr, .isolatedPtr): return .LP009
        case (.multiplePtr, .borrowed), (.multiplePtr, .byValue): return .LP009

        // Row: multiple mut ptr
        case (.multipleMutPtr, .localPtr): return .LP009
        case (.multipleMutPtr, .localMutPtr): return .LP009
        case (.multipleMutPtr, .localMultiplePtr): return nil
        case (.multipleMutPtr, .multiplePtr): return .LP016
        case (.multipleMutPtr, .multipleMutPtr): return nil
        case (.multipleMutPtr, .takesSinglePtr): return .LP010
        case (.multipleMutPtr, .takesSingleMutPtr): return .LP010
        case (.multipleMutPtr, .isolatedPtr): return .LP009
        case (.multipleMutPtr, .borrowed), (.multipleMutPtr, .byValue): return .LP009

        // Row: local ptr
        case (.localPtr, .localPtr): return nil
        case (.localPtr, .localMutPtr): return .LP004
        case (.localPtr, .localMultiplePtr): return .LP009
        case (.localPtr, .multiplePtr): return .LP005
        case (.localPtr, .multipleMutPtr): return .LP005
        case (.localPtr, .takesSinglePtr): return .LP005
        case (.localPtr, .takesSingleMutPtr): return .LP005
        case (.localPtr, .isolatedPtr): return .LP005
        case (.localPtr, .borrowed), (.localPtr, .byValue): return .LP009

        // Row: local mut ptr
        case (.localMutPtr, .localPtr): return nil
        case (.localMutPtr, .localMutPtr): return nil
        case (.localMutPtr, .localMultiplePtr): return .LP009
        case (.localMutPtr, .multiplePtr): return .LP005
        case (.localMutPtr, .multipleMutPtr): return .LP005
        case (.localMutPtr, .takesSinglePtr): return .LP005
        case (.localMutPtr, .takesSingleMutPtr): return .LP005
        case (.localMutPtr, .isolatedPtr): return .LP005
        case (.localMutPtr, .borrowed), (.localMutPtr, .byValue): return .LP009

        // Row: local multiple ptr
        case (.localMultiplePtr, .localPtr): return .LP009
        case (.localMultiplePtr, .localMutPtr): return .LP004
        case (.localMultiplePtr, .localMultiplePtr): return nil
        case (.localMultiplePtr, .multiplePtr): return .LP005
        case (.localMultiplePtr, .multipleMutPtr): return .LP005
        case (.localMultiplePtr, .takesSinglePtr): return .LP005
        case (.localMultiplePtr, .takesSingleMutPtr): return .LP005
        case (.localMultiplePtr, .isolatedPtr): return .LP005
        case (.localMultiplePtr, .borrowed), (.localMultiplePtr, .byValue): return .LP009

        // Row: isolated ptr (inside non-mutating fn)
        case (.isolatedPtr, .localPtr): return nil
        case (.isolatedPtr, .localMutPtr): return .LP004
        case (.isolatedPtr, .localMultiplePtr): return nil
        case (.isolatedPtr, .isolatedPtr): return nil
        case (.isolatedPtr, .multiplePtr), (.isolatedPtr, .multipleMutPtr): return .LP009
        case (.isolatedPtr, .takesSinglePtr), (.isolatedPtr, .takesSingleMutPtr): return .LP009
        case (.isolatedPtr, .borrowed), (.isolatedPtr, .byValue): return .LP009

        // Row: isolated ptr (inside mutating fn / init / deinit)
        case (.isolatedMutPtr, .localPtr): return nil
        case (.isolatedMutPtr, .localMutPtr): return nil
        case (.isolatedMutPtr, .localMultiplePtr): return nil
        case (.isolatedMutPtr, .isolatedPtr): return nil
        case (.isolatedMutPtr, .multiplePtr), (.isolatedMutPtr, .multipleMutPtr): return .LP009
        case (.isolatedMutPtr, .takesSinglePtr), (.isolatedMutPtr, .takesSingleMutPtr): return .LP009
        case (.isolatedMutPtr, .borrowed), (.isolatedMutPtr, .byValue): return .LP009

        case (_, .localMutableView): return .LP009
        }
    }

    // MARK: - Path & Source Classification Helpers

    static func isAddressablePath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            return ctx.env.lookupVariable(name) != nil
        case .selfRef:
            return true
        case .memberAccess(let inner, _):
            return isAddressablePath(inner, ctx: ctx)
        default:
            return false
        }
    }

    static func resolveAccessPath(for expr: LilaExpr, ctx: CheckContext) -> AccessPath? {
        switch expr {
        case .variable(let name):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                return nil
            }
            return binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
        case .selfRef:
            return AccessPath(rootScopeDepth: -1, rootName: "self", fields: [])
        case .memberAccess(let inner, let member):
            return resolveAccessPath(for: inner, ctx: ctx)?.appending(member)
        case .subscriptAccess(let inner, _), .rangeSlice(let inner, _, _, _):
            return resolveAccessPath(for: inner, ctx: ctx)?.appending("[]")
        default:
            return nil
        }
    }

    static func isPathRootedAtIsolatedSelfField(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        guard let objName = ctx.currentObjectType else { return false }
        let objDef = ctx.env.instantiatedObjects[objName] ?? ctx.env.lookupObject(objName)
        var curr = expr
        while true {
            switch curr {
            case .memberAccess(let inner, let member):
                if case .selfRef = inner {
                    return objDef?.fields.first(where: { $0.name == member })?.visibility == .isolated
                }
                curr = inner
            case .subscriptAccess(let inner, _), .rangeSlice(let inner, _, _, _):
                curr = inner
            default:
                return false
            }
        }
    }

    static func recordVariableEscape(_ expr: LilaExpr, type: LilaType, context: String, ctx: inout CheckContext) {
        guard case .variable(let name) = expr else { return }
        guard !isCopyableAndPointerFree(type, ctx: ctx) else { return }
        guard let (_, depth) = ctx.env.lookupVariableWithDepth(name) else { return }
        let key = VarKey(scopeDepth: depth, name: name)
        if ctx.escapedVariables[key] == nil {
            ctx.escapedVariables[key] = context
        }
    }

    static func sourceKind(for expr: LilaExpr, type: LilaType, ctx: CheckContext) -> PointerSourceKind {
        if case .selfRef = expr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
            return .localMutPtr
        }
        if case .pointer(let kind, _) = type {
            if ctx.selfMode == .readOnly,
               case .single(true) = kind,
               isPathRootedAtIsolatedSelfField(expr, ctx: ctx) {
                return .singlePtr
            }
            if case .memberAccess(let inner, _) = expr,
               case .single(true) = kind,
               isAddressablePathMutable(inner, ctx: ctx) == .ordinaryLet {
                return .singlePtr
            }
            switch kind {
            case .single(false): return .singlePtr
            case .single(true): return .singleMutPtr
            case .multiple(false): return .multiplePtr
            case .multiple(true): return .multipleMutPtr
            case .local(false, false): return .localPtr
            case .local(false, true): return .localMutPtr
            case .local(true, _): return .localMultiplePtr
            case .isolated: return ctx.isInIsolatedMutableContext ? .isolatedMutPtr : .isolatedPtr
            }
        }
        return isAddressablePathMutable(expr, ctx: ctx)
    }

    static func isAddressablePathMutable(_ expr: LilaExpr, ctx: CheckContext) -> PointerSourceKind {
        switch expr {
        case .variable(let name):
            guard let binding = ctx.env.lookupVariable(name) else { return .temporary }
            if case .pointer(let pk, _) = binding.type {
                if pk == .isolated {
                    return ctx.isInIsolatedMutableContext ? .ordinaryVar : .ordinaryLet
                }
                return pk.isMutable ? .ordinaryVar : .ordinaryLet
            }
            return binding.isMutable ? .ordinaryVar : .ordinaryLet
        case .selfRef:
            return ctx.selfMode == .readOnly ? .ordinaryLet : .ordinaryVar
        case .memberAccess(let inner, let member):
            let innerKind = isAddressablePathMutable(inner, ctx: ctx)
            if innerKind == .temporary { return .temporary }
            // Look up if inner is a pointer or ordinary struct/object
            guard let innerType = inferredPathType(inner, ctx: ctx) else { return innerKind }
            if case .pointer(let ptrKind, let pointee) = innerType {
                if ptrKind == .isolated {
                    if !ctx.isInIsolatedMutableContext { return .ordinaryLet }
                } else if !ptrKind.isMutable {
                    return .ordinaryLet
                }
                if let objDef = try? lookupCheckedObjectReadOnly(for: pointee, ctx: ctx),
                   let fieldDef = objDef.fields.first(where: { $0.name == member }),
                   !fieldDef.isMutable {
                    return .ordinaryLet
                }
                return .ordinaryVar
            }
            if innerKind == .ordinaryLet { return .ordinaryLet }
            if let objDef = try? lookupCheckedObjectReadOnly(for: innerType, ctx: ctx),
               let fieldDef = objDef.fields.first(where: { $0.name == member }),
               !fieldDef.isMutable {
                return .ordinaryLet
            }
            return .ordinaryVar
        default:
            return .temporary
        }
    }

    static func inferredPathType(_ expr: LilaExpr, ctx: CheckContext) -> LilaType? {
        switch expr {
        case .variable(let name):
            return ctx.env.lookupVariable(name)?.type
        case .selfRef:
            return ctx.currentSelfType
        case .memberAccess(let inner, let member):
            guard let innerType = inferredPathType(inner, ctx: ctx) else { return nil }
            let target = innerType.pointeeType ?? innerType
            if let st = try? lookupCheckedStructReadOnly(for: target, ctx: ctx) {
                return st.fields.first(where: { $0.name == member })?.type
            }
            if let obj = try? lookupCheckedObjectReadOnly(for: target, ctx: ctx) {
                return obj.fields.first(where: { $0.name == member })?.type
            }
            return nil
        default:
            return nil
        }
    }

    private static func lookupCheckedStructReadOnly(for type: LilaType, ctx: CheckContext) throws -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.env.lookupStruct(name)
        case .generic(let baseName, _):
            return ctx.env.instantiatedStructs[mangleType(type)] ?? ctx.env.lookupStruct(baseName)
        default:
            return nil
        }
    }

    private static func lookupCheckedObjectReadOnly(for type: LilaType, ctx: CheckContext) throws -> CheckedObjectDef? {
        switch type {
        case .custom(let name):
            return ctx.env.lookupObject(name)
        case .generic(let baseName, _):
            return ctx.env.instantiatedObjects[mangleType(type)] ?? ctx.env.lookupObject(baseName)
        default:
            return nil
        }
    }

    // MARK: - Call Argument Checking & Exclusivity (Rule A)

    static func checkPointerAwareCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
        receiverPath: AccessPath? = nil,
        receiverProvenance: [ProvenanceRoot] = [],
        receiverIsExclusive: Bool = false,
        calleeEffects: LilaEffectSet = .none,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> [LilaCallArg] {
        try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            receiverPath: receiverPath,
            receiverProvenance: receiverProvenance,
            receiverIsExclusive: receiverIsExclusive,
            calleeEffects: calleeEffects,
            ctx: &ctx,
            stripMismatchedLabels: stripMismatchedLabels
        ).args
    }

    static func checkPointerAwareCallArgumentsWithProvenance(
        _ args: [LilaCallArg],
        params: [LilaParam],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
        receiverPath: AccessPath? = nil,
        receiverProvenance: [ProvenanceRoot] = [],
        receiverIsExclusive: Bool = false,
        calleeEffects: LilaEffectSet = .none,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> (args: [LilaCallArg], provenances: [[ProvenanceRoot]]) {
        guard args.count == params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
        }

        var loweredArgs: [LilaCallArg] = []
        var argAccesses: [CallAccessRecord] = []
        var argProvenances: [[ProvenanceRoot]] = []

        for (i, param) in params.enumerated() {
            let arg = args[i]
            if let label = arg.label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }

            let targetMode = paramAccessMode(for: param, ctx: ctx)
            let isTemp = !isAddressablePath(arg.expr, ctx: ctx)
            let isLocalSelfRef: Bool
            if case .selfRef = arg.expr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                isLocalSelfRef = true
            } else {
                isLocalSelfRef = false
            }

            let expectedExprType = param.type.pointeeType ?? param.type
            let isClosureArg: Bool = {
                if case .closureExpr = arg.expr { return true }
                if case .variable(let vn) = arg.expr, ctx.pendingStatementWhereDecls[vn] != nil { return true }
                return false
            }()
            var capturedArgProvenance: [ProvenanceRoot] = []
            func evaluateArg() throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
                if let pre = preChecked?[i] {
                    capturedArgProvenance = (preCheckedProvenances != nil && i < preCheckedProvenances!.count)
                        ? preCheckedProvenances![i]
                        : []
                    return pre
                }
                ctx.lastExprProvenance = []
                let res: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)
                if isClosureArg {
                    let prev = ctx.isCheckingLocalClosureArg
                    ctx.isCheckingLocalClosureArg = true
                    defer { ctx.isCheckingLocalClosureArg = prev }
                    res = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                } else {
                    res = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                }
                capturedArgProvenance = ctx.lastExprProvenance
                return res
            }

            func verifyBaseType(_ valType: LilaType) throws {
                let actualBaseType = valType.pointeeType ?? valType
                let expectedBaseType = param.type.pointeeType ?? param.type
                if param.type.isPointer {
                    if case .pointer(let outerK, .pointer(let innerK, let innerPt)) = valType,
                       outerK.isLocal, !innerK.isLocal, innerK != .isolated,
                       case .pointer(let paramK, _) = param.type, paramK.isLocal,
                       isTypeAssignable(innerPt, to: expectedBaseType) {
                        return
                    }
                    if !valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type) {
                        try checkImplicitNewtypeConversion(from: valType, to: param.type, ctx: &ctx)
                        return
                    }
                    guard isTypeAssignable(actualBaseType, to: expectedBaseType) else {
                        throw LilaCompileError.typeMismatch(
                            expected: param.type.descriptionName,
                            actual: valType.descriptionName
                        )
                    }
                } else if !valType.isPointer {
                    try checkTypeAssignableOrImplicitNewtype(actual: valType, expected: param.type, ctx: &ctx)
                } else {
                    guard isTypeAssignable(actualBaseType, to: expectedBaseType) else {
                        throw LilaCompileError.typeMismatch(
                            expected: param.type.descriptionName,
                            actual: valType.descriptionName
                        )
                    }
                }
            }

            var takesVarKey: VarKey? = nil
            var outExpr: LilaExpr
            let valType: LilaType

            switch targetMode {
            case .takesSinglePtr, .takesSingleMutPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected 'takes', found 'mut'"
                    )
                }
                if arg.marker == .none {
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            code: .LP005,
                            message: "'self' has local access only and cannot be passed to 'takes' parameter '\(param.name)'"
                        )
                    }
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            code: .LP015,
                            message: "call-site marker mismatch for parameter '\(param.name)': expected 'takes', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)'"
                        )
                    }
                    if case .pointer(let k, _) = valType {
                        if k.isLocal {
                            throw LilaCompileError.pointerError(
                                code: .LP005,
                                message: "local access '\(valType.descriptionName)' cannot escape to 'takes' parameter '\(param.name)'"
                            )
                        }
                        if case .multiple = k {
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                        if case .isolated = k {
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'; absorption into 'isolated ptr' is one-way"
                            )
                        }
                        if case .single(let srcMut) = k {
                            if targetMode == .takesSingleMutPtr && !srcMut {
                                throw LilaCompileError.pointerError(
                                    code: .LP004,
                                    message: "cannot obtain mutable access '\(param.type.descriptionName)' for parameter '\(param.name)' from read-only '\(valType.descriptionName)'"
                                )
                            }
                            if srcMut && targetMode == .takesSinglePtr {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                                    takesVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: .takes(checkedExpr))
                                } else {
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: checkedExpr)
                                }
                            } else {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                                    takesVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .takes(checkedExpr)
                                } else {
                                    outExpr = checkedExpr
                                }
                            }
                        } else {
                            outExpr = checkedExpr
                        }
                    } else {
                        let targetKind: LilaPointerKind = (targetMode == .takesSingleMutPtr) ? .single(isMutable: true) : .single(isMutable: false)
                        outExpr = .allocPointer(kind: targetKind, value: checkedExpr)
                    }
                } else {
                    // arg.marker == .takes
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            code: .LP005,
                            message: "'self' has local access only and cannot be passed to 'takes' parameter '\(param.name)'"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    let resolvedNameAndDepth: (String, Int)? = {
                        if isClosureArg, case .variable(let mangledName) = checkedExpr,
                           let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                            return (mangledName, mDepth)
                        }
                        if case .variable(let vName) = arg.expr,
                           let (_, vDepth) = ctx.env.lookupVariableWithDepth(vName) {
                            return (vName, vDepth)
                        }
                        return nil
                    }()
                    guard let (varName, depth) = resolvedNameAndDepth else {
                        throw LilaCompileError.pointerError(
                            code: .LP010,
                            message: "'takes' can only be applied to a whole variable of 'single' pointer type"
                        )
                    }
                    if ctx.isInStructDeinit && depth == ctx.structDeinitFieldScopeDepth && ctx.structDeinitFields.contains(varName) {
                        throw LilaCompileError.pointerError(
                            code: .LP010,
                            message: "'takes' cannot move out of field '\(varName)'"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                        )
                    }
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    if case .localPtr = srcKind {
                        throw LilaCompileError.pointerError(code: .LP005, message: "local access cannot be passed to 'takes' parameter '\(param.name)'")
                    }
                    if case .localMutPtr = srcKind {
                        throw LilaCompileError.pointerError(code: .LP005, message: "local access cannot be passed to 'takes' parameter '\(param.name)'")
                    }
                    if case .localMultiplePtr = srcKind {
                        throw LilaCompileError.pointerError(code: .LP005, message: "local access cannot be passed to 'takes' parameter '\(param.name)'")
                    }
                    try verifyBaseType(valType)
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                    takesVarKey = VarKey(scopeDepth: depth, name: varName)
                    if srcKind == .singleMutPtr && targetMode == .takesSinglePtr {
                        outExpr = .convertPointer(kind: .single(isMutable: false), expr: .takes(checkedExpr))
                    } else {
                        outExpr = .takes(checkedExpr)
                    }
                }

            case .localMutPtr:
                if arg.marker == .takes {
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found 'takes'"
                    )
                }
                if isTemp {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    guard case .pointer(let pk, _) = valType,
                          pk == .local(isMultiple: false, isMutable: true) else {
                        throw LilaCompileError.pointerError(
                            code: .LP004,
                            message: "cannot pass a temporary expression as mutable parameter '\(param.name)'"
                        )
                    }
                    if arg.marker != .mut {
                        throw LilaCompileError.pointerError(
                            code: .LP015,
                            message: "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    try verifyBaseType(valType)
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind: PointerSourceKind = .localMutPtr
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                    outExpr = checkedExpr
                } else {
                    if arg.marker != .mut {
                        throw LilaCompileError.pointerError(
                            code: .LP015,
                            message: "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind: PointerSourceKind
                    if case .pointer(let outerK, .pointer(let innerK, _)) = effectiveValType, outerK.isLocal {
                        if innerK == .multiple(isMutable: true) {
                            srcKind = .multipleMutPtr
                        } else if outerK.isMutable && innerK.isMutable {
                            srcKind = .localMutPtr
                        } else {
                            srcKind = .localPtr
                        }
                    } else {
                        srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    }
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                    outExpr = checkedExpr
                }

            case .multipleMutPtr:
                if arg.marker == .takes {
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found 'takes'"
                    )
                }
                if isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "'self' has local access only and cannot escape to parameter '\(param.name)' ('\(param.type.descriptionName)')"
                    )
                }
                if arg.marker == .mut {
                    if isTemp {
                        throw LilaCompileError.pointerError(
                            code: .LP004,
                            message: "cannot pass a temporary expression as mutable parameter '\(param.name)'"
                        )
                    }
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'local' pointer parameter"
                        )
                    }
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                    outExpr = checkedExpr
                } else {
                    // arg.marker == .none
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            code: .LP015,
                            message: "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)'"
                        )
                    }
                    if case .pointer(let k, _) = valType {
                        switch k {
                        case .multiple(true):
                            outExpr = checkedExpr
                        case .multiple(false):
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot obtain mutable access '\(param.type.descriptionName)' for parameter '\(param.name)' from read-only '\(valType.descriptionName)'"
                            )
                        case .single:
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                code: .LP005,
                                message: "local access '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                            )
                        case .isolated:
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                    } else {
                        if let pointee = param.type.pointeeType {
                            try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                        }
                        outExpr = .allocPointer(kind: .multiple(isMutable: true), value: checkedExpr)
                    }
                }

            case .isolatedPtr:
                guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                    throw LilaCompileError.isolationError(
                        "'isolated ptr' parameter '\(param.name)' cannot be used outside an 'isolated object'"
                    )
                }
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'takes', found 'mut'"
                    )
                }
                if arg.marker == .takes {
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            code: .LP005,
                            message: "'self' has local access only and cannot be passed to 'takes'"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    let resolvedNameAndDepth: (String, Int)? = {
                        if isClosureArg, case .variable(let mangledName) = checkedExpr,
                           let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                            return (mangledName, mDepth)
                        }
                        if case .variable(let vName) = arg.expr,
                           let (_, vDepth) = ctx.env.lookupVariableWithDepth(vName) {
                            return (vName, vDepth)
                        }
                        return nil
                    }()
                    guard let (varName, depth) = resolvedNameAndDepth else {
                        throw LilaCompileError.pointerError(
                            code: .LP010,
                            message: "'takes' can only be applied to a whole variable of 'single' pointer type"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be given away inside it"
                        )
                    }
                    try verifyBaseType(valType)
                    guard case .pointer(.single(let srcMut), let pointee) = valType else {
                        throw LilaCompileError.pointerError(
                            code: .LP010,
                            message: "'takes' requires a 'single mut ptr' variable for absorption into '\(param.type.descriptionName)', found '\(valType.descriptionName)'"
                        )
                    }
                    guard srcMut else {
                        throw LilaCompileError.pointerError(
                            code: .LP004,
                            message: "cannot absorb read-only 'single ptr' into '\(param.type.descriptionName)'; absorption requires 'single mut ptr'"
                        )
                    }
                    try validateIsolatedPtrPointee(pointee, ctx: ctx)
                    takesVarKey = VarKey(scopeDepth: depth, name: varName)
                    outExpr = .convertPointer(kind: .isolated, expr: .takes(checkedExpr))
                } else {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if case .pointer(let k, let srcPointee) = valType {
                        switch k {
                        case .isolated:
                            outExpr = checkedExpr
                        case .single(let srcMut):
                            guard isTemp else {
                                throw LilaCompileError.pointerError(
                                    code: .LP002,
                                    message: "cannot absorb 'single' pointer without 'takes'"
                                )
                            }
                            guard srcMut else {
                                throw LilaCompileError.pointerError(
                                    code: .LP004,
                                    message: "cannot absorb read-only 'single ptr' into '\(param.type.descriptionName)'; absorption requires 'single mut ptr'"
                                )
                            }
                            try validateIsolatedPtrPointee(srcPointee, ctx: ctx)
                            outExpr = .convertPointer(kind: .isolated, expr: checkedExpr)
                        case .multiple:
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                code: .LP005,
                                message: "local access '\(valType.descriptionName)' cannot escape into '\(param.type.descriptionName)'"
                            )
                        }
                    } else {
                        guard isTemp else {
                            throw LilaCompileError.pointerError(
                                code: .LP014,
                                message: "cannot implicitly create persistent pointer '\(param.type.descriptionName)' from existing ordinary value"
                            )
                        }
                        if let pointee = param.type.pointeeType {
                            try validateIsolatedPtrPointee(pointee, ctx: ctx)
                        }
                        outExpr = .allocPointer(kind: .isolated, value: checkedExpr)
                    }
                }

            case .multiplePtr:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'takes'"
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                if isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "'self' has local access only and cannot escape to parameter '\(param.name)' ('\(param.type.descriptionName)')"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'local' pointer parameter"
                    )
                }
                if isTemp && !valType.isPointer {
                    if let pointee = param.type.pointeeType {
                        try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                    }
                    outExpr = .allocPointer(kind: .multiple(isMutable: false), value: checkedExpr)
                } else if isTemp, case .pointer(let k, _) = valType {
                    switch k {
                    case .multiple(false):
                        outExpr = checkedExpr
                    case .multiple(true):
                        throw LilaCompileError.pointerError(
                            code: .LP016,
                            message: "cannot convert '\(valType.descriptionName)' to immutable '\(param.type.descriptionName)' for parameter '\(param.name)'"
                        )
                    case .single:
                        throw LilaCompileError.pointerError(
                            code: .LP009,
                            message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                        )
                    case .local:
                        throw LilaCompileError.pointerError(
                            code: .LP005,
                            message: "local access '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                        )
                    case .isolated:
                        throw LilaCompileError.pointerError(
                            code: .LP009,
                            message: "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                        )
                    }
                } else {
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                    outExpr = checkedExpr
                }

            case .localMutableView:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'takes'"
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                let (checkedExpr, evaluatedType, _) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if !isTemp {
                    if isAddressablePathMutable(arg.expr, ctx: ctx) == .ordinaryLet {
                        throw LilaCompileError.pointerError(
                            code: .LP004,
                            message: "cannot obtain mutable view for parameter '\(param.name)' from read-only binding"
                        )
                    }
                }
                outExpr = checkedExpr

            case .localPtr, .localMultiplePtr, .borrowed, .byValue:
                let isNonPointerMode = (targetMode == .byValue || targetMode == .borrowed)
                let isLocalViewParam = containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'takes'"
                    throw LilaCompileError.pointerError(
                        code: .LP015,
                        message: "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                if isNonPointerMode && isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "'self' has local access only and cannot escape to parameter '\(param.name)'"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation, !targetMode.isLocal && !isLocalViewParam {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'local' pointer parameter"
                    )
                }
                if case .pointer(let outerK, .pointer(let innerK, _)) = valType, outerK.isLocal {
                    let srcKind: PointerSourceKind = (innerK == .multiple(isMutable: true))
                        ? .multipleMutPtr
                        : ((outerK.isMutable && innerK.isMutable) ? .localMutPtr : .localPtr)
                    let nonCopyable = !isTemp && isNonCopyable(valType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                } else if isTemp, case .pointer(let k, _) = valType {
                    let srcKind: PointerSourceKind
                    switch k {
                    case .single(false): srcKind = .singlePtr
                    case .single(true): srcKind = .singleMutPtr
                    case .multiple(false): srcKind = .multiplePtr
                    case .multiple(true): srcKind = .multipleMutPtr
                    case .local(false, false): srcKind = .localPtr
                    case .local(false, true): srcKind = .localMutPtr
                    case .local(true, _): srcKind = .localMultiplePtr
                    case .isolated: srcKind = ctx.isInIsolatedMutableContext ? .isolatedMutPtr : .isolatedPtr
                    }
                    let nonCopyable = isNonCopyable(valType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        if diag == .LP009, isNonPointerMode,
                           case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                code: .LP005,
                                message: "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                } else {
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                    if let diag = checkPointerConversion(source: srcKind, target: targetMode, isNonCopyableValue: nonCopyable) {
                        if diag == .LP009, isNonPointerMode,
                           case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                code: .LP005,
                                message: "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(
                            code: diag,
                            message: pointerConversionMessage(code: diag, paramName: param.name, sourceType: valType, targetType: param.type)
                        )
                    }
                }
                outExpr = checkedExpr
            }

            if !targetMode.isLocal && !containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                recordVariableEscape(arg.expr, type: valType, context: "non-local parameter '\(param.name)'", ctx: &ctx)
            }

            let path = resolveAccessPath(for: arg.expr, ctx: ctx)
            let cap = targetMode.borrowCapability
            if (cap.isMutableAccess || arg.marker == .mut), !valType.isPointer {
                LilaTypeChecker.markTargetRootMutated(arg.expr, ctx: &ctx)
            }
            ctx.strictness.consumeResultValueIfVariable(arg.expr, env: ctx.env)
            let isStatefulSingleClosureBorrow: Bool = {
                guard case .pointer(let pk, .function(_, _, _, let isPure)) = valType,
                      pk.isSingle, !isPure else {
                    return false
                }
                return true
            }()
            let argIsExclusive = cap.isExclusive || isStatefulSingleClosureBorrow
            if cap.isExclusive, case .variable(let vn) = arg.expr {
                try noteCapturedPointerMutation(name: vn, ctx: &ctx)
            }
            argAccesses.append(CallAccessRecord(
                capability: cap,
                path: path,
                provenance: capturedArgProvenance,
                isExclusive: argIsExclusive,
                isTemp: isTemp,
                takesVar: takesVarKey
            ))
            argProvenances.append(capturedArgProvenance)

            let outLabel = stripMismatchedLabels ? nil : arg.label
            loweredArgs.append(LilaCallArg(label: outLabel, marker: arg.marker, expr: outExpr))
        }

        try checkCallSiteBorrowExclusivity(
            receiverPath: receiverPath,
            receiverProvenance: receiverProvenance,
            receiverCapability: receiverIsExclusive ? .exclusiveBorrow : .sharedBorrow(isExplicitLocal: false),
            args: argAccesses,
            calleeEffects: calleeEffects,
            ctx: ctx
        )

        // Apply moves for `takes` arguments now that exclusivity and conversions have succeeded.
        for access in argAccesses {
            if let key = access.takesVar {
                ctx.movedVariables.insert(key)
            }
        }

        return (loweredArgs, argProvenances)
    }

    /// Unified call-site borrow & exclusivity checker (`LP007`).
    /// Enforces all four overlap rules through `BorrowCapability` so `local [mut] ptr`,
    /// Option B automatic borrows, `mutating self`, and future `borrow` / `mut borrow`
    /// parameters share a single exclusivity implementation:
    ///   1. `for..in` iterated-path exclusivity
    ///   2. Mutable-global vs `@sideEffects(State)` shared-borrow aliasing guard
    ///   3. Argument-vs-argument overlapping path exclusivity (including view provenance)
    ///   4. Receiver-vs-argument overlapping path exclusivity (including view provenance)
    static func checkCallSiteBorrowExclusivity(
        receiverPath: AccessPath?,
        receiverProvenance: [ProvenanceRoot] = [],
        receiverCapability: BorrowCapability,
        args: [CallAccessRecord],
        calleeEffects: LilaEffectSet,
        ctx: CheckContext
    ) throws {
        // 0. Check active upward-borrow locks against directly accessed argument paths.
        for access in args {
            if let argPath = access.path {
                try checkBorrowLocks(accessing: argPath, isWrite: access.isExclusive, ctx: ctx)
            }
        }

        // 1. Iterated-path exclusivity & 2. Mutable-global aliasing guard
        for access in args {
            if let argPath = access.path {
                if access.isExclusive,
                   ctx.iteratedPaths.contains(where: { $0.overlaps(argPath) }) {
                    throw LilaCompileError.pointerError(
                        code: .LP007,
                        message: "cannot mutate or transfer '\(argPath.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
                if access.capability.isSharedBorrow, !access.isTemp, calleeEffects.permits(.state),
                   argPath.rootScopeDepth == 0,
                   let globalBinding = ctx.env.scopes.first?.variables[argPath.rootName],
                   globalBinding.isMutable {
                    throw LilaCompileError.pointerError(
                        code: .LP007,
                        message: "cannot pass mutable global '\(argPath.rootName)' to a read-only borrowed parameter of a function with '@sideEffects(State)'; copy it into a local variable first"
                    )
                }
            }
            for root in access.provenance where root.path.rootScopeDepth != tempRootDepth {
                if (root.mode == .exclusive || access.isExclusive),
                   ctx.iteratedPaths.contains(where: { $0.overlaps(root.path) }) {
                    throw LilaCompileError.pointerError(
                        code: .LP007,
                        message: "cannot mutably borrow '\(root.path.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
            }
        }

        func effectiveAccesses(_ access: CallAccessRecord) -> [(path: AccessPath, isExclusive: Bool)] {
            var list: [(path: AccessPath, isExclusive: Bool)] = []
            if let p = access.path {
                list.append((p, access.isExclusive))
            }
            for root in access.provenance where root.path.rootScopeDepth != tempRootDepth {
                list.append((root.path, (root.mode == .exclusive) || access.isExclusive))
            }
            return list
        }

        func areDisjointFieldsOnSameVariable(_ a: AccessPath?, _ b: AccessPath?) -> Bool {
            guard let a, let b else { return false }
            return !a.fields.isEmpty && !b.fields.isEmpty
                && a.rootScopeDepth == b.rootScopeDepth
                && a.rootName == b.rootName
                && !a.overlaps(b)
        }

        // 3. Rule A (argument vs argument): overlapping paths conflict if either access is exclusive.
        for i in 0..<args.count {
            let effI = effectiveAccesses(args[i])
            guard !effI.isEmpty else { continue }
            for j in (i + 1)..<args.count {
                if areDisjointFieldsOnSameVariable(args[i].path, args[j].path),
                   let pI = args[i].path, let pJ = args[j].path {
                    if pI.overlaps(pJ) && (args[i].isExclusive || args[j].isExclusive) {
                        throw LilaCompileError.pointerError(
                            code: .LP007,
                            message: "conflicting access to overlapping path '\(pI.rootName)' in function call"
                        )
                    }
                    continue
                }
                let effJ = effectiveAccesses(args[j])
                guard !effJ.isEmpty else { continue }
                for (pathI, excI) in effI {
                    for (pathJ, excJ) in effJ {
                        if pathI.overlaps(pathJ) && (excI || excJ) {
                            throw LilaCompileError.pointerError(
                                code: .LP007,
                                message: "conflicting access to overlapping path '\(pathI.rootName)' in function call"
                            )
                        }
                    }
                }
            }
        }

        // 4. Rule A (receiver vs argument): mutating receiver conflicts with overlapping
        // pointer or addressable borrowed arguments; read-only receiver conflicts with exclusive arguments.
        var receiverEntries: [(path: AccessPath, isExclusive: Bool)] = []
        if let recvPath = receiverPath {
            receiverEntries.append((recvPath, receiverCapability.isExclusive))
        }
        for root in receiverProvenance where root.path.rootScopeDepth != tempRootDepth {
            receiverEntries.append((root.path, (root.mode == .exclusive) || receiverCapability.isExclusive))
        }
        if !receiverEntries.isEmpty {
            for access in args {
                if case .valueCopy = access.capability, access.provenance.isEmpty { continue }
                if case .sharedBorrow(isExplicitLocal: false) = access.capability, access.isTemp, access.provenance.isEmpty { continue }
                if areDisjointFieldsOnSameVariable(receiverPath, access.path),
                   let recvP = receiverPath, let argP = access.path {
                    if recvP.overlaps(argP) && (receiverCapability.isExclusive || access.isExclusive) {
                        throw LilaCompileError.pointerError(
                            code: .LP007,
                            message: "conflicting access to overlapping path '\(recvP.rootName)' between method receiver and argument"
                        )
                    }
                    continue
                }
                let effArgs = effectiveAccesses(access)
                for (recvPath, recvIsExclusive) in receiverEntries {
                    for (argPath, argIsExclusive) in effArgs {
                        if recvPath.overlaps(argPath) && (recvIsExclusive || argIsExclusive) {
                            throw LilaCompileError.pointerError(
                                code: .LP007,
                                message: "conflicting access to overlapping path '\(recvPath.rootName)' between method receiver and argument"
                            )
                        }
                    }
                }
            }
        }
    }

    private static func pointerConversionMessage(
        code: LilaPointerDiagnosticCode,
        paramName: String,
        sourceType: LilaType,
        targetType: LilaType
    ) -> String {
        switch code {
        case .LP004:
            return "cannot obtain mutable access '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case .LP005:
            return "local access '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case .LP009:
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"
        case .LP010:
            return "'takes' on parameter '\(paramName)' requires a whole variable of 'single' pointer type, found '\(sourceType.descriptionName)'"
        case .LP011:
            return "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'"
        case .LP014:
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case .LP016:
            return "cannot weaken '\(sourceType.descriptionName)' to immutable '\(targetType.descriptionName)' for parameter '\(paramName)'"
        default:
            return "incompatible access for parameter '\(paramName)': '\(sourceType.descriptionName)' -> '\(targetType.descriptionName)'"
        }
    }

    // MARK: - Bindings, Assignments, and Returns

    static func checkAndLowerPointerValueTransfer(
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        targetType: LilaType?,
        isMutableBinding: Bool,
        contextDesc: String,
        allowLocalFieldStore: Bool = false,
        allowLocalReturn: Bool = false,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
        ctx.strictness.consumeResultValueIfVariable(rawValueExpr, env: ctx.env)
        if case .selfRef = rawValueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
            let ctxName = (ctx.selfMode == .initializing) ? "init" : "deinit"
            throw LilaCompileError.pointerError(
                code: .LP005,
                message: "'self' has local access only inside '\(ctxName)' and cannot escape into \(contextDesc)"
            )
        }

        // Explicit target type given (annotated var/let, reassignment, or function return)
        if let target = targetType {
            if case .pointer(let targetKind, let targetPointee) = target {
                if targetKind.isLocal {
                    if contextDesc.hasPrefix("assignment to "),
                       targetKind == .local(isMultiple: true, isMutable: false),
                       inferredType == target {
                        let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                        return (loweredValue, target, origin)
                    }
                    let isLocalVarStore = !targetKind.isLocalMultiple
                        && (contextDesc.hasPrefix("variable ") || contextDesc.hasPrefix("assignment to "))
                    if allowLocalFieldStore || allowLocalReturn || isLocalVarStore {
                        guard case .pointer(let srcKind, let srcPointee) = inferredType else {
                            throw LilaCompileError.pointerError(
                                code: .LP009,
                                message: "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)' in \(contextDesc)"
                            )
                        }
                        guard isTypeAssignable(srcPointee, to: targetPointee) else {
                            throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                        }
                        if targetKind == .local(isMultiple: true, isMutable: true) {
                            throw LilaCompileError.pointerError(
                                code: .LP006,
                                message: "'local multiple mut ptr' is not permitted"
                            )
                        }
                        if targetKind.isMutable && !srcKind.isMutable {
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if isAddressablePath(rawValueExpr, ctx: ctx) && (isNonCopyable(inferredType, ctx: ctx) || srcKind.isMutable) {
                            if allowLocalFieldStore || allowLocalReturn,
                               case .variable(let vName) = rawValueExpr,
                               let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.currentCallableScopeDepth ?? 1) {
                                ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                            } else {
                                throw LilaCompileError.pointerError(
                                    code: .LP002,
                                    message: "cannot copy single local pointer '\(inferredType.descriptionName)' into \(contextDesc)"
                                )
                            }
                        }
                        let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                        if srcKind == targetKind {
                            return (loweredValue, target, origin)
                        }
                        return (.convertPointer(kind: targetKind, expr: loweredValue), target, origin)
                    }
                    throw LilaCompileError.pointerError(
                        code: .LP008,
                        message: "local access type '\(target.descriptionName)' is not allowed in \(contextDesc)"
                    )
                }

                // Case 1: RHS is already a pointer
                if case .pointer(let srcKind, let srcPointee) = inferredType {
                    guard isTypeAssignable(srcPointee, to: targetPointee) else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                    if srcKind.isLocal {
                        throw LilaCompileError.pointerError(
                            code: .LP005,
                            message: "local access '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                        )
                    }

                    func resolveSingleTransfer() throws -> LilaExpr {
                        if case .takes = loweredValue {
                            return loweredValue
                        }
                        if case .variable(let vName) = rawValueExpr {
                            if (contextDesc == "return statement" || contextDesc == "__bufSet"),
                               let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.currentCallableScopeDepth ?? 1) {
                                ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                                return .takes(.variable(vName))
                            }
                            throw LilaCompileError.pointerError(
                                code: .LP002,
                                message: "cannot copy single pointer '\(vName)'; use 'takes \(vName)' to transfer it"
                            )
                        }
                        if isAddressablePath(rawValueExpr, ctx: ctx) {
                            throw LilaCompileError.pointerError(
                                code: .LP002,
                                message: "cannot copy single pointer field without transfer"
                            )
                        }
                        return loweredValue
                    }

                    switch (srcKind, targetKind) {
                    case (.single(let srcMut), .single(let dstMut)):
                        if dstMut && !srcMut {
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        if srcMut && !dstMut {
                            return (.convertPointer(kind: targetKind, expr: transferred), target, nil)
                        }
                        return (transferred, target, nil)

                    case (.single(let srcMut), .multiple(let dstMut)):
                        let transferred = try resolveSingleTransfer()
                        if dstMut && !srcMut {
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
                        return (.convertPointer(kind: targetKind, expr: transferred), target, nil)

                    case (.multiple, .single):
                        throw LilaCompileError.pointerError(
                            code: .LP009,
                            message: "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
                        )

                    case (.multiple(let srcMut), .multiple(let dstMut)):
                        if dstMut && !srcMut {
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if srcMut && !dstMut {
                            throw LilaCompileError.pointerError(
                                code: .LP016,
                                message: "cannot weaken '\(inferredType.descriptionName)' to immutable '\(target.descriptionName)'"
                            )
                        }
                        return (loweredValue, target, nil)

                    case (.isolated, .isolated):
                        guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                            throw LilaCompileError.isolationError(
                                "'isolated ptr' cannot be used outside an 'isolated object'"
                            )
                        }
                        return (loweredValue, target, nil)

                    case (.single(let srcMut), .isolated):
                        guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                            throw LilaCompileError.isolationError(
                                "'isolated ptr' cannot be used outside an 'isolated object'"
                            )
                        }
                        guard srcMut else {
                            throw LilaCompileError.pointerError(
                                code: .LP004,
                                message: "cannot absorb read-only '\(inferredType.descriptionName)' into '\(target.descriptionName)'; absorption requires 'single mut ptr'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        try validateIsolatedPtrPointee(targetPointee, ctx: ctx)
                        return (.convertPointer(kind: .isolated, expr: transferred), target, nil)

                    case (.isolated, .single), (.isolated, .multiple):
                        throw LilaCompileError.pointerError(
                            code: .LP009,
                            message: "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'; absorption into an isolated object is one-way"
                        )

                    default:
                        throw LilaCompileError.pointerError(
                            code: .LP009,
                            message: "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
                        )
                    }
                }

                if ctx.env.isImmediateNewtypeConversion(from: inferredType, to: target) {
                    try checkImplicitNewtypeConversion(from: inferredType, to: target, ctx: &ctx)
                    let (finalExpr, _, localOrigin) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawValueExpr,
                        loweredValue: loweredValue,
                        inferredType: ctx.env.eraseToRuntimeType(inferredType),
                        targetType: target,
                        isMutableBinding: isMutableBinding,
                        contextDesc: contextDesc,
                        ctx: &ctx
                    )
                    return (finalExpr, target, localOrigin)
                }

                // Case 2: RHS is an ordinary value — allowed ONLY if fresh (Section 5.2 / 5.3)
                if !isTypeAssignable(inferredType, to: targetPointee) {
                    if ctx.env.isImmediateNewtypeConversion(from: inferredType, to: targetPointee) {
                        try checkImplicitNewtypeConversion(from: inferredType, to: targetPointee, ctx: &ctx)
                    } else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        code: .LP014,
                        message: "cannot implicitly create persistent pointer '\(target.descriptionName)' from existing ordinary value"
                    )
                }
                if case .multiple = targetKind {
                    try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
                }
                if case .isolated = targetKind {
                    guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                        throw LilaCompileError.isolationError(
                            "'isolated ptr' cannot be allocated outside an 'isolated object'"
                        )
                    }
                    try validateIsolatedPtrPointee(targetPointee, ctx: ctx)
                }
                return (.allocPointer(kind: targetKind, value: loweredValue), target, nil)
            }

            // Target is non-pointer type
            if ctx.env.isImmediateNewtypeConversion(from: inferredType, to: target) {
                try checkImplicitNewtypeConversion(from: inferredType, to: target, ctx: &ctx)
                let (finalExpr, _, localOrigin) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawValueExpr,
                    loweredValue: loweredValue,
                    inferredType: ctx.env.eraseToRuntimeType(inferredType),
                    targetType: ctx.env.eraseToRuntimeType(target),
                    isMutableBinding: isMutableBinding,
                    contextDesc: contextDesc,
                    ctx: &ctx
                )
                return (finalExpr, target, localOrigin)
            }

            if case .pointer(let srcKind, let srcPointee) = inferredType {
                if srcKind.isLocal {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "local access '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                    )
                }
                if isTypeAssignable(srcPointee, to: target) {
                    throw LilaCompileError.pointerError(
                        code: .LP009,
                        message: "cannot convert pointer '\(inferredType.descriptionName)' to value type '\(target.descriptionName)'"
                    )
                }
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }

            guard isTypeAssignable(inferredType, to: target) else {
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }
            if isAddressablePath(rawValueExpr, ctx: ctx) && isNonCopyable(inferredType, ctx: ctx) {
                if ((allowLocalReturn && contextDesc == "return statement") || contextDesc == "__bufSet"),
                   case .variable(let vName) = rawValueExpr,
                   let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                   depth >= (ctx.currentCallableScopeDepth ?? 1) {
                    ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                    return (contextDesc == "__bufSet" ? .takes(.variable(vName)) : loweredValue, target, nil)
                }
                throw LilaCompileError.pointerError(
                    code: .LP011,
                    message: "cannot copy non-copyable value of type '\(inferredType.descriptionName)'"
                )
            }
            return (loweredValue, target, nil)
        }

        // Unannotated `let` / `var` declaration
        if case .pointer(let srcKind, _) = inferredType {
            switch srcKind {
            case .local(isMultiple: true, isMutable: false):
                let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                return (loweredValue, inferredType, origin)

            case .local(isMultiple: false, let isMut):
                if isMut && isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        code: .LP002,
                        message: "cannot copy single local pointer '\(inferredType.descriptionName)'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .local(isMultiple: true, isMutable: true):
                throw LilaCompileError.pointerError(
                    code: .LP006,
                    message: "'local multiple mut ptr' is not permitted"
                )

            case .single:
                if case .takes = loweredValue {
                    return (loweredValue, inferredType, nil)
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        code: .LP002,
                        message: "cannot copy single pointer without 'takes'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .multiple:
                return (loweredValue, inferredType, nil)

            case .isolated:
                guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                    throw LilaCompileError.isolationError(
                        "'isolated ptr' cannot be bound outside an 'isolated object'"
                    )
                }
                return (loweredValue, inferredType, nil)
            }
        }

        if isAddressablePath(rawValueExpr, ctx: ctx) && isNonCopyable(inferredType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                code: .LP011,
                message: "cannot copy non-copyable value of type '\(inferredType.descriptionName)'"
            )
        }

        return (loweredValue, inferredType, nil)
    }

    // MARK: - Upward Borrow Provenance & `@lifetime(...)`

    static func effectiveLifetimeSources(
        explicit: [LilaLifetimeSource]?,
        isMethod: Bool,
        isMutatingMethod: Bool,
        returnType: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> [LilaLifetimeSource]? {
        guard containsLocalType(returnType, env: env, activeTypeParams: activeTypeParams) else {
            return nil
        }
        if let explicit = explicit, !explicit.isEmpty {
            return explicit
        }
        if isMethod {
            return [LilaLifetimeSource(isMutable: isMutatingMethod, paramName: "self")]
        }
        return nil
    }

    static func containsMutOrMultiplePtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsMutOrMultiplePtr(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsMutOrMultiplePtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .pointer(let kind, let pointee):
            if kind == .single(isMutable: true) || kind == .multiple(isMutable: false) || kind == .multiple(isMutable: true) {
                return true
            }
            return containsMutOrMultiplePtr(pointee, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .localComposite(let inner):
            return containsMutOrMultiplePtr(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .buffer(let elem):
            return containsMutOrMultiplePtr(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsMutOrMultiplePtr(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsMutOrMultiplePtr(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.fields.contains { containsMutOrMultiplePtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains { containsMutOrMultiplePtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains {
                    containsMutOrMultiplePtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains {
                    containsMutOrMultiplePtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            return args.contains { containsMutOrMultiplePtr($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
        default:
            return false
        }
    }

    static func isImmortalAccessPath(_ path: AccessPath, ctx: CheckContext) -> Bool {
        guard path.rootScopeDepth == 0,
              let gb = ctx.env.scopes.first?.variables[path.rootName],
              !gb.isMutable,
              !containsMutOrMultiplePtr(gb.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) else {
            return false
        }
        return true
    }

    static func isImmortalExpr(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .string, .boolean, .intLiteral, .floatLiteral,
             .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64:
            return true
        case .numericConvert(_, let inner):
            return isImmortalExpr(inner, ctx: ctx)
        case .variable, .memberAccess:
            if let p = resolveAccessPath(for: expr, ctx: ctx) {
                return isImmortalAccessPath(p, ctx: ctx)
            }
            return false
        default:
            return false
        }
    }

    static func verifyReturnLifetime(
        provenance: [ProvenanceRoot],
        callableName: String,
        allowedSources: [LilaLifetimeSource]?,
        paramScopeDepth: Int,
        ctx: CheckContext
    ) throws {
        guard !provenance.isEmpty else { return }
        guard let allowed = allowedSources, !allowed.isEmpty else {
            throw LilaCompileError.pointerError(
                code: .LP005,
                message: "function '\(callableName)' returning a local view must declare '@lifetime(...)'"
            )
        }
        if allowed.contains(where: { $0.isImmortal }) {
            for root in provenance {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "returned local view from '\(callableName)' with '@lifetime(immortal)' cannot depend on a temporary value"
                    )
                }
                if isImmortalAccessPath(root.path, ctx: ctx) {
                    continue
                }
                throw LilaCompileError.pointerError(
                    code: .LP005,
                    message: "returned local view from '\(callableName)' with '@lifetime(immortal)' cannot depend on '\(root.path.rootName)'"
                )
            }
            return
        }
        for root in provenance {
            if isImmortalAccessPath(root.path, ctx: ctx) {
                continue
            }
            if root.path.rootName == "self" && root.path.rootScopeDepth < 0 {
                guard let src = allowed.first(where: { $0.paramName == "self" }) else {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "returned local view from '\(callableName)' depends on 'self', which is not listed in '@lifetime(...)'"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        code: .LP004,
                        message: "'@lifetime(self)' in '\(callableName)' must be '@lifetime(mut self)' to return an exclusive mutable view"
                    )
                }
            } else {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "returned local view from '\(callableName)' depends on a temporary value that goes out of scope"
                    )
                }
                guard root.path.rootScopeDepth == paramScopeDepth,
                      let src = allowed.first(where: { $0.paramName == root.path.rootName }) else {
                    throw LilaCompileError.pointerError(
                        code: .LP005,
                        message: "returned local view from '\(callableName)' depends on local '\(root.path.rootName)', which does not live long enough"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        code: .LP004,
                        message: "'@lifetime(\(src.paramName))' in '\(callableName)' must be '@lifetime(mut \(src.paramName))' to return an exclusive mutable view"
                    )
                }
            }
        }
    }

    static func mergeProvenanceRoots(_ roots: [ProvenanceRoot]) -> [ProvenanceRoot] {
        var result: [ProvenanceRoot] = []
        for root in roots {
            if let idx = result.firstIndex(where: { $0.path == root.path }) {
                let mergedMode: BorrowLockMode = (result[idx].mode == .exclusive || root.mode == .exclusive)
                    ? .exclusive
                    : .read
                result[idx] = ProvenanceRoot(path: root.path, mode: mergedMode)
            } else {
                result.append(root)
            }
        }
        return result
    }

    static func computeCallProvenance(
        lifetimeSources: [LilaLifetimeSource]?,
        params: [LilaParam],
        receiverType: LilaType? = nil,
        receiverPath: AccessPath?,
        receiverProvenance: [ProvenanceRoot],
        returnIsMutable: Bool = false,
        argPaths: [AccessPath?],
        argProvenances: [[ProvenanceRoot]],
        targetExpr: LilaExpr? = nil,
        argExprs: [LilaExpr] = [],
        ctx: CheckContext? = nil
    ) -> [ProvenanceRoot] {
        guard let sources = lifetimeSources, !sources.isEmpty else { return [] }
        var collected: [ProvenanceRoot] = []

        func addFromTarget(
            expr: LilaExpr?,
            targetType: LilaType?,
            path: AccessPath?,
            provenance: [ProvenanceRoot],
            isMutable: Bool,
            isCopy: Bool
        ) {
            if isCopy {
                let targetIsMutLocal: Bool = {
                    guard let ctx, let targetType else { return isMutable }
                    return containsLocalMutPtr(targetType, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                }()
                for r in provenance {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    let mode: BorrowLockMode = (r.mode == .exclusive || (targetIsMutLocal && returnIsMutable)) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if targetIsMutLocal, let p = path {
                    if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                    let lockMode: BorrowLockMode = returnIsMutable ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: p, mode: lockMode))
                }
                return
            }

            let srcMode: BorrowLockMode = isMutable ? .exclusive : .read
            if !provenance.isEmpty {
                for r in provenance {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    let mode: BorrowLockMode = (r.mode == .exclusive || isMutable) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if let p = path {
                    if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                    collected.append(ProvenanceRoot(path: p, mode: srcMode))
                }
            } else if let p = path {
                if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                collected.append(ProvenanceRoot(path: p, mode: srcMode))
            } else if let ctx, let expr, isImmortalExpr(expr, ctx: ctx) {
                return
            } else {
                collected.append(ProvenanceRoot(
                    path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []),
                    mode: srcMode
                ))
            }
        }

        for src in sources {
            if src.isImmortal { continue }
            if src.paramName == "self" {
                addFromTarget(
                    expr: targetExpr,
                    targetType: receiverType,
                    path: receiverPath,
                    provenance: receiverProvenance,
                    isMutable: src.isMutable,
                    isCopy: src.isCopy
                )
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }) {
                let expr = idx < argExprs.count ? argExprs[idx] : nil
                let path = idx < argPaths.count ? argPaths[idx] : nil
                let prov = idx < argProvenances.count ? argProvenances[idx] : []
                addFromTarget(
                    expr: expr,
                    targetType: params[idx].type,
                    path: path,
                    provenance: prov,
                    isMutable: src.isMutable,
                    isCopy: src.isCopy
                )
            }
        }
        return mergeProvenanceRoots(collected)
    }

    static func provenanceForLocalCompositeConstruction(
        params: [LilaParam],
        argExprs: [LilaExpr],
        argProvenances: [[ProvenanceRoot]],
        ctx: CheckContext
    ) -> [ProvenanceRoot] {
        var collected: [ProvenanceRoot] = []
        for (i, param) in params.enumerated() where i < argExprs.count {
            let isLocalPtrParam: Bool
            let isMutParam: Bool
            switch param.type {
            case .pointer(let kind, _) where kind.isLocal:
                isLocalPtrParam = true
                isMutParam = kind.isMutable
            default:
                isLocalPtrParam = containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                isMutParam = param.isMutable || containsLocalMutPtr(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
            }
            guard isLocalPtrParam else { continue }
            let prov = i < argProvenances.count ? argProvenances[i] : []
            let argPath = resolveAccessPath(for: argExprs[i], ctx: ctx)
            if !prov.isEmpty {
                for r in prov {
                    let mode: BorrowLockMode = (r.mode == .exclusive || isMutParam) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if let p = argPath {
                    collected.append(ProvenanceRoot(path: p, mode: isMutParam ? .exclusive : .read))
                }
            } else if let p = argPath {
                collected.append(ProvenanceRoot(path: p, mode: isMutParam ? .exclusive : .read))
            }
        }
        return mergeProvenanceRoots(collected)
    }

    static func checkMutableGlobalLocksForCall(calleeEffects: LilaEffectSet, ctx: CheckContext) throws {
        guard calleeEffects.permits(.state) else { return }
        for lock in ctx.activeBorrowLocks {
            for root in lock.roots {
                guard root.path.rootScopeDepth == 0 else { continue }
                if let globalBinding = ctx.env.scopes.first?.variables[root.path.rootName],
                   globalBinding.isMutable {
                    throw LilaCompileError.pointerError(
                        code: .LP007,
                        message: "cannot call '@sideEffects(State)' function while mutable global '\(root.path.rootName)' is borrowed by '\(lock.ownerVarName)'"
                    )
                }
            }
        }
    }

    static func pathTraversesMultipleMutOrLocalMultiple(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            if let t = ctx.env.lookupVariable(name)?.type,
               case .pointer(let k, _) = t {
                return (k == .multiple(isMutable: true)) || k.isLocalMultiple
            }
            return false
        case .selfRef:
            return false
        case .memberAccess(let inner, _):
            if pathTraversesMultipleMutOrLocalMultiple(inner, ctx: ctx) { return true }
            if let t = inferredPathType(expr, ctx: ctx),
               case .pointer(let k, _) = t {
                return (k == .multiple(isMutable: true)) || k.isLocalMultiple
            }
            return false
        default:
            return false
        }
    }

    static func checkLifetimeArgsNotMultipleMut(
        lifetimeSources: [LilaLifetimeSource]?,
        params: [LilaParam],
        targetExpr: LilaExpr?,
        args: [LilaCallArg],
        ctx: CheckContext
    ) throws {
        guard let sources = lifetimeSources, !sources.isEmpty else { return }
        for src in sources {
            if src.isImmortal { continue }
            if src.paramName == "self" {
                if let recv = targetExpr, pathTraversesMultipleMutOrLocalMultiple(recv, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        code: .LP009,
                        message: "cannot derive a borrowed view through 'multiple mut ptr' or 'local multiple ptr'"
                    )
                }
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }), idx < args.count {
                if pathTraversesMultipleMutOrLocalMultiple(args[idx].expr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        code: .LP009,
                        message: "cannot derive a borrowed view through 'multiple mut ptr' or 'local multiple ptr' parameter '\(src.paramName)'"
                    )
                }
            }
        }
    }

    static func checkBorrowLocks(
        accessing path: AccessPath,
        isWrite: Bool,
        ctx: CheckContext
    ) throws {
        for lock in ctx.activeBorrowLocks {
            for root in lock.roots {
                guard root.path.rootScopeDepth != tempRootDepth else { continue }
                if root.path.overlaps(path) {
                    if root.mode == .exclusive {
                        throw LilaCompileError.pointerError(
                            code: .LP007,
                            message: "cannot \(isWrite ? "mutate" : "read") '\(path.rootName)' while exclusive mutable view '\(lock.ownerVarName)' is in scope"
                        )
                    } else if isWrite {
                        throw LilaCompileError.pointerError(
                            code: .LP007,
                            message: "cannot mutate '\(path.rootName)' while read-only view '\(lock.ownerVarName)' is in scope"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Control Flow Helpers

    static func branchAlwaysExits(_ stmts: [LilaStmt]) -> Bool {
        stmts.contains { stmtAlwaysExits($0) }
    }

    private static func stmtAlwaysExits(_ stmt: LilaStmt) -> Bool {
        switch stmt {
        case .returnStmt, .breakStmt, .continueStmt:
            return true
        case .block(let body):
            return branchAlwaysExits(body)
        case .ifElse(_, let thenB, let elseB):
            guard let elseB = elseB else { return false }
            return branchAlwaysExits(thenB) && branchAlwaysExits(elseB)
        case .matchStmt(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { branchAlwaysExits($0.body) }
        case .comptimeBlock(let body):
            return branchAlwaysExits(body)
        case .stmtWithWhere(let inner, _):
            return stmtAlwaysExits(inner)
        case .expr(let expr):
            switch expr {
            case .compileError:
                return true
            case .intrinsicCall(let name, _, _) where name == "__trap":
                return true
            case .call(let name, _) where name == LilaStdlibNames.assertPanic:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }
}
