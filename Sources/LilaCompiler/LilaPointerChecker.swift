// LilaPointerChecker.swift
//
// Static pointer, access-mode, lifetime/escape, move-tracking, conversion-matrix,
// and call-site exclusivity checking for LILA.

import Foundation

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
        case syncPointee
        case other(context: String)
    }

    enum PointerSourceKind {
        case ordinaryVar
        case ordinaryLet
        case temporary
        case singleConstPtr
        case singleMutPtr
        case multipleConstPtr
        case syncMutPtr
        case view
        case mut
        case isolatedPtr
        case isolatedMutPtr
    }

    /// Unified semantic borrow/ownership capability for parameters and receivers.
    enum BorrowCapability: Equatable, Hashable, Sendable {
        /// Small scalar or handle copied directly by value (no live borrow).
        case valueCopy
        /// Temporary, non-owning read-only borrow (automatic borrows and `view T`).
        case sharedBorrow(isExplicitLocal: Bool)
        /// Temporary, non-owning exclusive mutable borrow (`mut T`, `mutating self`, `take` on `Optional`).
        case exclusiveBorrow
        /// Persistent ownership transfer (`take single (const | mut) ptr` or `take Optional<single ptr>`).
        case ownedTransfer(isMutable: Bool)
        /// Persistent shared handle (`multiple const ptr`, `sync mut ptr`).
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
        let rootKey: VarKey?
        let provenance: [ProvenanceRoot]
        let isExclusive: Bool
        let isTemp: Bool
        let takeVar: VarKey?

        init(
            capability: BorrowCapability,
            path: AccessPath?,
            rootKey: VarKey? = nil,
            provenance: [ProvenanceRoot],
            isExclusive: Bool,
            isTemp: Bool,
            takeVar: VarKey?
        ) {
            self.capability = capability
            self.path = path
            self.rootKey = rootKey
            self.provenance = provenance
            self.isExclusive = isExclusive
            self.isTemp = isTemp
            self.takeVar = takeVar
        }
    }

    enum ParamAccessMode {
        case view
        case mut
        case localMutableView
        case multipleConstPtr
        case syncMutPtr
        case takeSingleConstPtr
        case takeSingleMutPtr
        case takeOptionalSinglePtr
        case isolatedPtr
        case borrowed
        case byValue

        var borrowCapability: BorrowCapability {
            switch self {
            case .view: return .sharedBorrow(isExplicitLocal: true)
            case .mut, .localMutableView: return .exclusiveBorrow
            case .multipleConstPtr, .syncMutPtr: return .persistentShared(isMutable: false)
            case .takeSingleConstPtr, .takeOptionalSinglePtr: return .ownedTransfer(isMutable: false)
            case .takeSingleMutPtr: return .ownedTransfer(isMutable: true)
            case .isolatedPtr: return .isolatedHandle
            case .borrowed: return .sharedBorrow(isExplicitLocal: false)
            case .byValue: return .valueCopy
            }
        }

        var expectedMarker: LilaArgMarker {
            switch self {
            case .mut: return .mut
            case .takeSingleConstPtr, .takeSingleMutPtr, .takeOptionalSinglePtr: return .take
            default: return .none
            }
        }

        var isExclusive: Bool { borrowCapability.isExclusive }

        var isLocal: Bool { borrowCapability.isNonEscapingLocal }

        var baseType: (LilaType) -> LilaType {
            switch self {
            case .view: return { .pointer(.local(isMutable: false), $0) }
            case .mut: return { .pointer(.local(isMutable: true), $0) }
            case .multipleConstPtr: return { .pointer(.multiple(isMutable: false), $0) }
            case .syncMutPtr: return { .pointer(.sync(isMutable: true), $0) }
            case .takeSingleConstPtr: return { .pointer(.single(isMutable: false), $0) }
            case .takeSingleMutPtr: return { .pointer(.single(isMutable: true), $0) }
            case .isolatedPtr: return { .pointer(.isolated, $0) }
            case .takeOptionalSinglePtr, .localMutableView, .borrowed, .byValue: return { $0 }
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
                "pointer-to-pointer types ('isolated ptr \(pointee.descriptionName)') are not permitted"
            )
        }
        if isSynchronizedObjectType(pointee, env: ctx.env) {
            throw LilaCompileError.pointerError(
                "synchronized object '\(pointee.descriptionName)' cannot be wrapped in 'isolated ptr'"
            )
        }
        var visited = Set<LilaType>()
        if let reason = findResourceViolationForIsolatedPtr(pointee, ctx: ctx, visited: &visited) {
            throw LilaCompileError.pointerError(
                "type '\(pointee.descriptionName)' cannot be placed behind 'isolated ptr': \(reason)"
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
            case .sync:
                return "contains 'sync' pointer field of type '\(type.descriptionName)'"
            case .local:
                return "contains '\(kind.modifierDescription)' borrow field of type '\(type.descriptionName)'"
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

    static func containsSyncPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> String? {
        var visited = Set<LilaType>()
        return containsSyncPtr(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsSyncPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .pointer(let kind, let inner):
            if kind.isSync { return type.descriptionName }
            return containsSyncPtr(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .buffer(let elem), .localComposite(let elem):
            return containsSyncPtr(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .invocation, .threadHandle, .function:
            return nil
        case .custom(let name):
            if activeTypeParams[name] != nil { return nil }
            guard visited.insert(type).inserted else { return nil }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsSyncPtr(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsSyncPtr(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isSynchronized { return nil }
                for f in obj.fields {
                    if let hit = containsSyncPtr(f.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
                return nil
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                for f in st.fields {
                    if let hit = containsSyncPtr(f.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
                return nil
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let hit = containsSyncPtr(f.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return nil }
            for arg in args {
                if let hit = containsSyncPtr(arg, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
            }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                if obj.isSynchronized { return nil }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subT = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsSyncPtr(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subT = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsSyncPtr(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
            }
            if let u = env.instantiatedUnions[mangled] ?? env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subT = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let hit = containsSyncPtr(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func isOptionalSinglePtr(_ type: LilaType) -> (isMutable: Bool, pointee: LilaType)? {
        guard case .generic(let baseName, let args) = type,
              baseName == "Optional", args.count == 1,
              case .pointer(.single(let isMut), let pointee) = args[0] else {
            return nil
        }
        return (isMut, pointee)
    }

    static func validatePointerType(
        _ type: LilaType,
        position: PointerTypePosition,
        isTake: Bool,
        isComptime: Bool = false,
        isMutable: Bool = false,
        ctx: CheckContext
    ) throws {
        if isMutable {
            guard isLocalCompositeType(type, env: ctx.env) else {
                throw LilaCompileError.pointerError(
                    "'var' parameter modifier is only supported for 'local' composite view types, found '\(type.descriptionName)'"
                )
            }
        }
        if isComptime {
            guard isTake,
                  case .pointer(.single(isMutable: false), .invocation) = type else {
                throw LilaCompileError.pointerError(
                    "'comptime' parameter modifier requires 'take' and 'single const ptr Invocation<R>', found '\(type.descriptionName)'"
                )
            }
        }
        if isTake {
            if let (_, optPointee) = isOptionalSinglePtr(type) {
                if case .pointer = optPointee {
                    throw LilaCompileError.pointerError(
                        "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                    )
                }
                if isSynchronizedObjectType(optPointee, env: ctx.env) {
                    throw LilaCompileError.pointerError(
                        "synchronized object '\(optPointee.descriptionName)' must use 'sync mut ptr \(optPointee.descriptionName)'"
                    )
                }
                try validatePointerType(type, position: .other(context: "parameter"), isTake: false, ctx: ctx)
                return
            }
            guard case .pointer(let kind, let pointee) = type else {
                throw LilaCompileError.pointerError(
                    "'take' parameter modifier requires 'single const ptr T', 'single mut ptr T', or 'Optional<single (const | mut) ptr T>', found '\(type.descriptionName)'"
                )
            }
            guard kind.isSingle else {
                if kind.isLocal {
                    throw LilaCompileError.pointerError(
                        "'take' cannot be combined with borrow modifier '\(kind.modifierDescription)'"
                    )
                }
                if case .multiple(isMutable: true) = kind {
                    throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")
                }
                if case .sync(isMutable: false) = kind {
                    throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported; use 'sync mut ptr'")
                }
                throw LilaCompileError.pointerError(
                    "'take' is not allowed on '\(kind.modifierDescription)'"
                )
            }
            if case .pointer = pointee {
                throw LilaCompileError.pointerError(
                    "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                )
            }
            if isSynchronizedObjectType(pointee, env: ctx.env) {
                throw LilaCompileError.pointerError(
                    "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync mut ptr \(pointee.descriptionName)'"
                )
            }
            if !kind.isMutable, let offending = containsSyncPtr(pointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                )
            }
            try validatePointerType(pointee, position: .other(context: "pointee of '\(type.descriptionName)'"), isTake: false, ctx: ctx)
            return
        }

        switch type {
        case .pointer(let kind, let pointee):
            if case .multiple(isMutable: true) = kind {
                throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")
            }
            if case .sync(isMutable: false) = kind {
                throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported; use 'sync mut ptr'")
            }
            if case .pointer(let innerKind, _) = pointee {
                let allowedNested = kind.isLocal && (innerKind.isSingle || innerKind == .multiple(isMutable: false))
                if !allowedNested {
                    throw LilaCompileError.pointerError(
                        "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                    )
                }
            }
            if kind.isSync {
                if !isSynchronizedObjectType(pointee, env: ctx.env) && ctx.activeTypeParams[pointee.descriptionName] == nil {
                    throw LilaCompileError.pointerError(
                        "'sync mut ptr' pointee must be a 'synchronized object', found '\(pointee.descriptionName)'"
                    )
                }
                try validatePointerType(pointee, position: .syncPointee, isTake: false, ctx: ctx)
                return
            }
            if isSynchronizedObjectType(pointee, env: ctx.env) {
                throw LilaCompileError.pointerError(
                    "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync mut ptr \(pointee.descriptionName)'"
                )
            }
            if kind.isLocal {
                if let offending = containsSyncPtr(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot form '\(kind.modifierDescription)' borrow targeting synchronized type '\(offending)'"
                    )
                }
                switch position {
                case .param, .localField, .returnTypeWithLifetime, .variable:
                    break
                case .field, .returnType, .localPointerPointee, .syncPointee, .other:
                    throw LilaCompileError.pointerError(
                        "borrow type '\(type.descriptionName)' is not allowed in \( { if case .other(let c) = position { return c } else { return "this position" } }() )"
                    )
                }
            } else if case .single(let isMut) = kind {
                if !isMut, let offending = containsSyncPtr(pointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                    )
                }
                if case .param(let callable, let pName) = position {
                    throw LilaCompileError.pointerError(
                        "parameter '\(pName)' of '\(callable)' has type '\(type.descriptionName)' and must use 'take'"
                    )
                }
            } else if case .multiple(isMutable: false) = kind {
                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: type, ctx: ctx)
            } else if case .isolated = kind {
                try validateIsolatedPtrPointee(pointee, ctx: ctx)
            }
            let pointeePos: PointerTypePosition = kind.isLocal
                ? .localPointerPointee(context: "pointee of '\(type.descriptionName)'")
                : .other(context: "pointee of '\(type.descriptionName)'")
            try validatePointerType(pointee, position: pointeePos, isTake: false, ctx: ctx)

        case .generic(_, let args):
            if isSynchronizedObjectType(type, env: ctx.env) {
                if case .syncPointee = position {
                    // Valid as direct pointee of `sync mut ptr`
                } else {
                    throw LilaCompileError.pointerError(
                        "synchronized object '\(type.descriptionName)' cannot be used as a bare value type; use 'sync mut ptr \(type.descriptionName)'"
                    )
                }
            }
            if containsLocalType(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                switch position {
                case .param, .localField, .variable, .returnTypeWithLifetime, .localPointerPointee:
                    break
                case .field(let owner, let fieldName):
                    throw LilaCompileError.pointerError(
                        "non-local field '\(owner).\(fieldName)' cannot contain local type '\(type.descriptionName)'"
                    )
                case .returnType(let callable):
                    throw LilaCompileError.pointerError(
                        "function '\(callable)' returning local type '\(type.descriptionName)' must declare '@lifetime(...)'"
                    )
                case .syncPointee:
                    throw LilaCompileError.pointerError(
                        "local type '\(type.descriptionName)' cannot be used as a 'sync mut ptr' pointee"
                    )
                case .other(let context):
                    throw LilaCompileError.pointerError(
                        "local type '\(type.descriptionName)' is not allowed in \(context)"
                    )
                }
            }
            for arg in args {
                try validatePointerType(arg, position: .other(context: "generic argument"), isTake: false, ctx: ctx)
            }

        case .custom, .localComposite:
            if isSynchronizedObjectType(type, env: ctx.env) {
                if case .syncPointee = position {
                    // Valid as direct pointee of `sync mut ptr`
                } else {
                    throw LilaCompileError.pointerError(
                        "synchronized object '\(type.descriptionName)' cannot be used as a bare value type; use 'sync mut ptr \(type.descriptionName)'"
                    )
                }
            }
            if containsLocalType(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                switch position {
                case .param, .localField, .variable, .returnTypeWithLifetime, .localPointerPointee:
                    break
                case .field(let owner, let fieldName):
                    throw LilaCompileError.pointerError(
                        "non-local field '\(owner).\(fieldName)' cannot contain local type '\(type.descriptionName)'"
                    )
                case .returnType(let callable):
                    throw LilaCompileError.pointerError(
                        "function '\(callable)' returning local type '\(type.descriptionName)' must declare '@lifetime(...)'"
                    )
                case .syncPointee:
                    throw LilaCompileError.pointerError(
                        "local type '\(type.descriptionName)' cannot be used as a 'sync mut ptr' pointee"
                    )
                case .other(let context):
                    throw LilaCompileError.pointerError(
                        "local type '\(type.descriptionName)' is not allowed in \(context)"
                    )
                }
            }

        case .buffer(let elem):
            try validatePointerType(elem, position: .other(context: "buffer element"), isTake: false, ctx: ctx)

        case .function(let params, let ret, _, _):
            for p in params {
                try validatePointerType(p, position: .other(context: "function parameter"), isTake: false, ctx: ctx)
            }
            try validatePointerType(ret, position: .other(context: "function return type"), isTake: false, ctx: ctx)

        case .invocation(let ret, _, _):
            try validatePointerType(ret, position: .other(context: "invocation return type"), isTake: false, ctx: ctx)

        case .threadHandle(let ret):
            try validatePointerType(ret, position: .other(context: "thread handle return type"), isTake: false, ctx: ctx)

        case .associated(let base, _):
            try validatePointerType(base, position: .other(context: "associated base"), isTake: false, ctx: ctx)

        default:
            break
        }
    }

    static func validateMultiplePtrResourceBoundary(
        pointee: LilaType,
        pointerType: LilaType,
        ctx: CheckContext
    ) throws {
        if isFrozenType(pointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            return
        }
        var visited = Set<LilaType>()
        let reason = findResourceViolationForMultiplePtr(pointee, ctx: ctx, visited: &visited)
            ?? "type '\(pointee.descriptionName)' does not satisfy 'Frozen'"
        throw LilaCompileError.pointerError(
            "type '\(pointee.descriptionName)' cannot be placed behind '\(pointerType.descriptionName)': \(reason)"
        )
    }

    private static func findResourceViolationForMultiplePtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .string, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .bool, .constant:
            return nil
        case .void, .reflectDescriptor, .localComposite, .associated, .selfType, .inferred:
            return "type '\(type.descriptionName)' does not satisfy 'Frozen'"
        case .function(_, _, let effects, _):
            return effects.isEmpty ? nil : "effectful function types do not satisfy 'Frozen'"
        case .invocation:
            return "contains non-copyable 'Invocation' type"
        case .threadHandle:
            return "contains non-copyable 'LiThreadHandle' type"
        case .buffer(let elem):
            return findResourceViolationForMultiplePtr(elem, ctx: ctx, visited: &visited)
        case .pointer(let kind, let inner):
            switch kind {
            case .single(isMutable: false), .multiple(isMutable: false):
                if case .function = inner {
                    return "closure pointers do not satisfy 'Frozen'"
                }
                return findResourceViolationForMultiplePtr(inner, ctx: ctx, visited: &visited)
            case .single(isMutable: true):
                return "contains mutable 'single mut ptr' field of type '\(type.descriptionName)'"
            case .sync:
                return "contains 'sync mut ptr' field of type '\(type.descriptionName)'"
            case .isolated:
                return "contains 'isolated' pointer field of type '\(type.descriptionName)'"
            case .multiple(isMutable: true), .local:
                return "contains '\(kind.modifierDescription)' field of type '\(type.descriptionName)'"
            }
        case .custom(let name):
            if let paramBoundOpt = ctx.activeTypeParams[name] {
                if let bound = paramBoundOpt,
                   constraintImplies(bound, .named(name: "Frozen", typeArgs: []), env: ctx.env) {
                    return nil
                }
                return "type parameter '\(name)' must conform to 'Frozen'"
            }
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return findResourceViolationForMultiplePtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return findResourceViolationForMultiplePtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                if st.isLocal { return "contains 'local struct \(name)'" }
                if st.deinitBody != nil { return "struct '\(name)' declares 'deinit'" }
                for f in st.fields {
                    if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) { return r }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return "synchronized object '\(name)' does not satisfy 'Frozen'" }
                if obj.isLocal { return "contains 'local object \(name)'" }
                if obj.isIsolated { return "isolated object '\(name)' cannot be placed behind 'multiple const ptr'" }
                if obj.deinitDecl != nil { return "object '\(name)' declares 'deinit'" }
                for f in obj.fields {
                    if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) { return r }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let r = findResourceViolationForMultiplePtr(f.type, ctx: ctx, visited: &visited) { return r }
                    }
                }
                return nil
            }
            return nil
        case .generic(let baseName, let args):
            if visited.contains(type) { return nil }
            visited.insert(type)
            if baseName == LilaStdlibNames.array
                || baseName == LilaStdlibNames.fixedArray
                || baseName == "Optional"
                || baseName == "Result"
                || baseName == "std.ranges.Range"
                || baseName == "std.ranges.ClosedRange" {
                for arg in args {
                    if case .constant = arg { continue }
                    if let r = findResourceViolationForMultiplePtr(arg, ctx: ctx, visited: &visited) { return r }
                }
                return nil
            }
            if let st = ctx.env.lookupStruct(baseName) {
                if st.deinitBody != nil { return "struct '\(baseName)' declares 'deinit'" }
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) { return r }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return "synchronized object '\(baseName)' does not satisfy 'Frozen'" }
                if obj.isIsolated { return "isolated object '\(baseName)' cannot be placed behind 'multiple const ptr'" }
                if obj.deinitDecl != nil { return "object '\(baseName)' declares 'deinit'" }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) { return r }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let r = findResourceViolationForMultiplePtr(subType, ctx: ctx, visited: &visited) { return r }
                    }
                }
            }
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
                case .local(isMutable: true):
                    return true
                case .local(isMutable: false), .multiple, .sync, .isolated:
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
        if let offending = containsDisallowedIsolatedFieldPtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "Field '\(objectName).\(fieldName)' cannot be 'isolated' because it reaches '\(offending)'."
            )
        }
    }

    static func containsDisallowedIsolatedFieldPtr(_ type: LilaType, ctx: CheckContext) -> String? {
        var visited = Set<LilaType>()
        return containsDisallowedIsolatedFieldPtr(type, ctx: ctx, visited: &visited)
    }

    private static func containsDisallowedIsolatedFieldPtr(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .pointer(let kind, let inner):
            if kind == .multiple(isMutable: true) || kind.isSync {
                return type.descriptionName
            }
            if case .single = kind {
                return containsDisallowedIsolatedFieldPtr(inner, ctx: ctx, visited: &visited)
            }
            if case .multiple = kind {
                return containsDisallowedIsolatedFieldPtr(inner, ctx: ctx, visited: &visited)
            }
            if case .isolated = kind {
                return containsDisallowedIsolatedFieldPtr(inner, ctx: ctx, visited: &visited)
            }
            return nil
        case .buffer(let elem):
            return containsDisallowedIsolatedFieldPtr(elem, ctx: ctx, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsDisallowedIsolatedFieldPtr(ret, ctx: ctx, visited: &visited)
        case .custom(let name):
            if ctx.activeTypeParams[name] != nil { return nil }
            if visited.contains(type) { return nil }
            visited.insert(type)
            if let aliasT = ctx.env.lookupTypeAlias(name) {
                return containsDisallowedIsolatedFieldPtr(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.env.lookupNewtype(name) {
                return containsDisallowedIsolatedFieldPtr(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let st = ctx.env.instantiatedStructs[name] ?? ctx.env.lookupStruct(name) {
                for f in st.fields {
                    if let hit = containsDisallowedIsolatedFieldPtr(f.type, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
                return nil
            }
            if let obj = ctx.env.instantiatedObjects[name] ?? ctx.env.lookupObject(name) {
                if obj.isSynchronized { return nil }
                for f in obj.fields {
                    if let hit = containsDisallowedIsolatedFieldPtr(f.type, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
                return nil
            }
            if let u = ctx.env.instantiatedUnions[name] ?? ctx.env.lookupUnion(name) {
                for v in u.variants {
                    for f in v.fields {
                        if let hit = containsDisallowedIsolatedFieldPtr(f.type, ctx: ctx, visited: &visited) {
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
            for arg in args {
                if let hit = containsDisallowedIsolatedFieldPtr(arg, ctx: ctx, visited: &visited) {
                    return hit
                }
            }
            if let st = ctx.env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in st.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsDisallowedIsolatedFieldPtr(subType, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
            }
            if let obj = ctx.env.lookupObject(baseName) {
                if obj.isSynchronized { return nil }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for f in obj.fields {
                    let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                    if let hit = containsDisallowedIsolatedFieldPtr(subType, ctx: ctx, visited: &visited) {
                        return hit
                    }
                }
            }
            if let u = ctx.env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                for v in u.variants {
                    for f in v.fields {
                        let subType = substituteTypeRaw(f.type, map: subMap, selfType: type)
                        if let hit = containsDisallowedIsolatedFieldPtr(subType, ctx: ctx, visited: &visited) {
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
        case .pointer(let kind, _):
            return kind == .multiple(isMutable: false)
        case .invocation, .threadHandle, .localComposite:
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
        if containsSyncPtr(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
            return false
        }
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
        if param.isTake {
            if case .pointer(.single(let isMut), _) = param.type {
                return isMut ? .takeSingleMutPtr : .takeSingleConstPtr
            }
            if isOptionalSinglePtr(param.type) != nil {
                return .takeOptionalSinglePtr
            }
        }
        if param.isMutable && isLocalCompositeType(param.type, env: ctx.env) {
            return .localMutableView
        }
        if case .pointer(let kind, _) = param.type {
            switch kind {
            case .local(false): return .view
            case .local(true): return .mut
            case .multiple(false): return .multipleConstPtr
            case .multiple(true): return .multipleConstPtr
            case .sync: return .syncMutPtr
            case .single(false): return .takeSingleConstPtr
            case .single(true): return .takeSingleMutPtr
            case .isolated: return .isolatedPtr
            }
        }
        return isBorrowedValueType(param.type, ctx: ctx) ? .borrowed : .byValue
    }

    /// Returns `nil` when allowed, or a descriptive error message when rejected.
    static func checkPointerConversion(
        paramName: String,
        source: PointerSourceKind,
        sourceType: LilaType,
        target: ParamAccessMode,
        targetType: LilaType,
        isNonCopyableValue: Bool
    ) -> String? {
        switch (source, target) {
        // Row: ordinary var
        case (.ordinaryVar, .view), (.ordinaryVar, .mut): return nil
        case (.ordinaryVar, .multipleConstPtr), (.ordinaryVar, .syncMutPtr),
             (.ordinaryVar, .takeSingleConstPtr), (.ordinaryVar, .takeSingleMutPtr),
             (.ordinaryVar, .takeOptionalSinglePtr), (.ordinaryVar, .isolatedPtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryVar, .borrowed), (.ordinaryVar, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: ordinary let
        case (.ordinaryLet, .view): return nil
        case (.ordinaryLet, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .multipleConstPtr), (.ordinaryLet, .syncMutPtr),
             (.ordinaryLet, .takeSingleConstPtr), (.ordinaryLet, .takeSingleMutPtr),
             (.ordinaryLet, .takeOptionalSinglePtr), (.ordinaryLet, .isolatedPtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .borrowed), (.ordinaryLet, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: temporary (newly constructed / rvalue)
        case (.temporary, .view),
             (.temporary, .multipleConstPtr), (.temporary, .syncMutPtr),
             (.temporary, .takeSingleConstPtr), (.temporary, .takeSingleMutPtr),
             (.temporary, .takeOptionalSinglePtr), (.temporary, .isolatedPtr),
             (.temporary, .borrowed), (.temporary, .byValue):
            return nil
        case (.temporary, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from temporary expression"

        // Row: single const ptr
        case (.singleConstPtr, .view),
             (.singleConstPtr, .multipleConstPtr),
             (.singleConstPtr, .takeSingleConstPtr):
            return nil
        case (.singleConstPtr, .mut), (.singleConstPtr, .takeSingleMutPtr), (.singleConstPtr, .isolatedPtr):
            return "cannot obtain mutable access '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.singleConstPtr, .syncMutPtr), (.singleConstPtr, .takeOptionalSinglePtr),
             (.singleConstPtr, .borrowed), (.singleConstPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: single mut ptr
        case (.singleMutPtr, .view), (.singleMutPtr, .mut),
             (.singleMutPtr, .multipleConstPtr),
             (.singleMutPtr, .takeSingleConstPtr), (.singleMutPtr, .takeSingleMutPtr),
             (.singleMutPtr, .isolatedPtr):
            return nil
        case (.singleMutPtr, .syncMutPtr), (.singleMutPtr, .takeOptionalSinglePtr),
             (.singleMutPtr, .borrowed), (.singleMutPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: multiple const ptr
        case (.multipleConstPtr, .view), (.multipleConstPtr, .multipleConstPtr):
            return nil
        case (.multipleConstPtr, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .takeSingleConstPtr), (.multipleConstPtr, .takeSingleMutPtr),
             (.multipleConstPtr, .takeOptionalSinglePtr):
            return "'take' on parameter '\(paramName)' requires 'single const ptr', 'single mut ptr', or 'Optional<single ptr>', found '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .syncMutPtr), (.multipleConstPtr, .isolatedPtr),
             (.multipleConstPtr, .borrowed), (.multipleConstPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: sync mut ptr
        case (.syncMutPtr, .syncMutPtr):
            return nil
        case (.syncMutPtr, _):
            return "cannot borrow or convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: view
        case (.view, .view):
            return nil
        case (.view, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.view, .multipleConstPtr), (.view, .syncMutPtr),
             (.view, .takeSingleConstPtr), (.view, .takeSingleMutPtr),
             (.view, .takeOptionalSinglePtr), (.view, .isolatedPtr):
            return "borrow '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case (.view, .borrowed), (.view, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: mut
        case (.mut, .view), (.mut, .mut):
            return nil
        case (.mut, .multipleConstPtr), (.mut, .syncMutPtr),
             (.mut, .takeSingleConstPtr), (.mut, .takeSingleMutPtr),
             (.mut, .takeOptionalSinglePtr), (.mut, .isolatedPtr):
            return "borrow '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case (.mut, .borrowed), (.mut, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: isolated ptr (inside non-mutating fn)
        case (.isolatedPtr, .view), (.isolatedPtr, .isolatedPtr):
            return nil
        case (.isolatedPtr, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.isolatedPtr, _):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: isolated ptr (inside mutating fn / init / deinit)
        case (.isolatedMutPtr, .view), (.isolatedMutPtr, .mut), (.isolatedMutPtr, .isolatedPtr):
            return nil
        case (.isolatedMutPtr, _):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        case (_, .localMutableView):
            return "incompatible access for parameter '\(paramName)': '\(sourceType.descriptionName)' -> '\(targetType.descriptionName)'"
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
            return .mut
        }
        if case .pointer(let kind, _) = type {
            if ctx.selfMode == .readOnly,
               case .single(true) = kind,
               isPathRootedAtIsolatedSelfField(expr, ctx: ctx) {
                return .singleConstPtr
            }
            if case .memberAccess(let inner, _) = expr,
               case .single(true) = kind,
               isAddressablePathMutable(inner, ctx: ctx) == .ordinaryLet {
                return .singleConstPtr
            }
            switch kind {
            case .single(false): return .singleConstPtr
            case .single(true): return .singleMutPtr
            case .multiple: return .multipleConstPtr
            case .sync: return .syncMutPtr
            case .local(false): return .view
            case .local(true): return .mut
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
            if innerKind == .ordinaryLet {
                if case .pointer(let pk, _) = innerType, !pk.isMutable && pk != .isolated {
                    return .ordinaryLet
                }
                if isPathThroughDeeplyImmutablePointer(inner, ctx: ctx) {
                    return .ordinaryLet
                }
            }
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

    private static func isPathThroughDeeplyImmutablePointer(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        var cur = expr
        while true {
            if let t = inferredPathType(cur, ctx: ctx),
               case .pointer(let pk, _) = t,
               pk == .single(isMutable: false) || pk == .multiple(isMutable: false) || pk == .local(isMutable: false) {
                return true
            }
            if case .memberAccess(let inner, _) = cur {
                cur = inner
            } else {
                return false
            }
        }
    }

    private static func isSlotMutablePath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            guard let b = ctx.env.lookupVariable(name) else { return false }
            return b.isMutable
        case .selfRef:
            return ctx.selfMode != .readOnly
        case .memberAccess(let inner, let member):
            guard isAddressablePathMutable(inner, ctx: ctx) == .ordinaryVar,
                  !isPathThroughDeeplyImmutablePointer(inner, ctx: ctx),
                  let innerType = inferredPathType(inner, ctx: ctx) else {
                return false
            }
            let target = innerType.pointeeType ?? innerType
            if let st = try? lookupCheckedStructReadOnly(for: target, ctx: ctx),
               st.fields.contains(where: { $0.name == member }) {
                return true
            }
            if let obj = try? lookupCheckedObjectReadOnly(for: target, ctx: ctx),
               let f = obj.fields.first(where: { $0.name == member }) {
                return f.isMutable
            }
            return false
        default:
            return false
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

    // MARK: - Call Argument Checking & Exclusivity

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
                    // 1-level `view U` or `mut U` receiving a 2-level `view|mut (innerPtr U)`
                    if case .pointer(let outerK, .pointer(let innerK, let innerPt)) = valType,
                       outerK.isLocal, !innerK.isLocal, innerK != .isolated,
                       case .pointer(let paramK, _) = param.type, paramK.isLocal,
                       !expectedBaseType.isPointer,
                       isTypeAssignable(innerPt, to: expectedBaseType) {
                        return
                    }
                    // 2-level `view|mut (expectedInnerPtr U)` parameter
                    if case .pointer(let paramK, .pointer(let expInnerK, let expInnerPt)) = param.type, paramK.isLocal {
                        if case .pointer(let valK, .pointer(let valInnerK, let valInnerPt)) = valType, valK.isLocal {
                            let innerOk = valInnerK == expInnerK
                                || (!paramK.isMutable && !expInnerK.isMutable && expInnerK.isSingle && valInnerK.isSingle)
                            if innerOk && isTypeAssignable(valInnerPt, to: expInnerPt) {
                                return
                            }
                        } else if case .pointer(let srcK, let srcPt) = valType, !srcK.isLocal {
                            let innerOk = srcK == expInnerK
                                || (!paramK.isMutable && !expInnerK.isMutable && expInnerK.isSingle && srcK.isSingle)
                            if innerOk && isTypeAssignable(srcPt, to: expInnerPt) {
                                return
                            }
                        }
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

            var takeVarKey: VarKey? = nil
            var outExpr: LilaExpr
            let valType: LilaType

            switch targetMode {
            case .takeSingleConstPtr, .takeSingleMutPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
                    )
                }
                if arg.marker == .none {
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
                        )
                    }
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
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
                    if case .pointer(let k, let srcPointee) = valType {
                        if k.isLocal {
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape to 'take' parameter '\(param.name)'"
                            )
                        }
                        if case .multiple = k {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                        if case .sync = k {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                        if case .isolated = k {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'; absorption into 'isolated ptr' is one-way"
                            )
                        }
                        if case .single(let srcMut) = k {
                            if targetMode == .takeSingleMutPtr && !srcMut {
                                throw LilaCompileError.pointerError(
                                    "cannot obtain mutable access '\(param.type.descriptionName)' for parameter '\(param.name)' from read-only '\(valType.descriptionName)'"
                                )
                            }
                            if targetMode == .takeSingleConstPtr,
                               let offending = containsSyncPtr(srcPointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                                throw LilaCompileError.pointerError(
                                    "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                                )
                            }
                            if srcMut && targetMode == .takeSingleConstPtr {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                                    takeVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(checkedExpr))
                                } else {
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: checkedExpr)
                                }
                            } else {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.env.lookupVariableWithDepth(mangledName) {
                                    takeVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .take(checkedExpr)
                                } else {
                                    outExpr = checkedExpr
                                }
                            }
                        } else {
                            outExpr = checkedExpr
                        }
                    } else {
                        let targetKind: LilaPointerKind = (targetMode == .takeSingleMutPtr) ? .single(isMutable: true) : .single(isMutable: false)
                        if !targetKind.isMutable,
                           let offending = containsSyncPtr(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                            )
                        }
                        outExpr = .allocPointer(kind: targetKind, value: checkedExpr)
                    }
                } else {
                    // arg.marker == .take
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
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
                            "'take' can only move out of a whole variable of 'single const ptr' / 'single mut ptr' or a mutable 'Optional<single (const | mut) ptr T>' place"
                        )
                    }
                    if ctx.isInStructDeinit && depth == ctx.structDeinitFieldScopeDepth && ctx.structDeinitFields.contains(varName) {
                        throw LilaCompileError.pointerError(
                            "'take' cannot move out of field '\(varName)'"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it, because the closure may be called more than once"
                        )
                    }
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    if case .view = srcKind {
                        throw LilaCompileError.pointerError("borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'")
                    }
                    if case .mut = srcKind {
                        throw LilaCompileError.pointerError("borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'")
                    }
                    try verifyBaseType(valType)
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                    if targetMode == .takeSingleConstPtr,
                       case .pointer(_, let pt) = effectiveValType,
                       let offending = containsSyncPtr(pt, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError(
                            "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                        )
                    }
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    if srcKind == .singleMutPtr && targetMode == .takeSingleConstPtr {
                        outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(checkedExpr))
                    } else {
                        outExpr = .take(checkedExpr)
                    }
                }

            case .takeOptionalSinglePtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
                    )
                }
                if arg.marker == .none {
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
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
                    outExpr = checkedExpr
                } else {
                    let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: param.type, ctx: &ctx)
                    valType = optType
                    outExpr = optTakeExpr
                }

            case .mut:
                if arg.marker == .take {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found 'take'"
                    )
                }
                if isTemp {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    guard case .pointer(let pk, _) = valType,
                          pk == .local(isMutable: true) else {
                        throw LilaCompileError.pointerError(
                            "cannot pass a temporary expression as 'mut' parameter '\(param.name)'"
                        )
                    }
                    if arg.marker != .mut {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    try verifyBaseType(valType)
                    outExpr = checkedExpr
                } else {
                    if arg.marker != .mut {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let isTwoLevelParam = param.type.pointeeType?.isPointer == true
                    let srcKind: PointerSourceKind
                    if isTwoLevelParam {
                        if case .pointer(let outerK, .pointer) = effectiveValType, outerK.isLocal {
                            srcKind = outerK.isMutable ? .mut : .view
                        } else {
                            srcKind = isSlotMutablePath(arg.expr, ctx: ctx) ? .mut : .view
                        }
                    } else if case .pointer(let outerK, .pointer(let innerK, _)) = effectiveValType, outerK.isLocal {
                        srcKind = (outerK.isMutable && innerK.isMutable) ? .mut : .view
                    } else {
                        srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    }
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                    outExpr = checkedExpr
                }

            case .isolatedPtr:
                guard ctx.currentIsolatedObjectName != nil || ctx.isCheckingConfinedGenericContainer || !ctx.activeTypeParams.isEmpty else {
                    throw LilaCompileError.isolationError(
                        "'isolated ptr' parameter '\(param.name)' cannot be used outside an 'isolated object'"
                    )
                }
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'take', found 'mut'"
                    )
                }
                if arg.marker == .take {
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            "'self' has local access only and cannot be passed to 'take'"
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
                            "'take' can only be applied to a whole variable of 'single' pointer type"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it"
                        )
                    }
                    try verifyBaseType(valType)
                    guard case .pointer(.single(let srcMut), let pointee) = valType else {
                        throw LilaCompileError.pointerError(
                            "'take' requires a 'single mut ptr' variable for absorption into '\(param.type.descriptionName)', found '\(valType.descriptionName)'"
                        )
                    }
                    guard srcMut else {
                        throw LilaCompileError.pointerError(
                            "cannot absorb read-only 'single const ptr' into '\(param.type.descriptionName)'; absorption requires 'single mut ptr'"
                        )
                    }
                    try validateIsolatedPtrPointee(pointee, ctx: ctx)
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    outExpr = .convertPointer(kind: .isolated, expr: .take(checkedExpr))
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
                                    "cannot absorb 'single' pointer without 'take'"
                                )
                            }
                            guard srcMut else {
                                throw LilaCompileError.pointerError(
                                    "cannot absorb read-only 'single const ptr' into '\(param.type.descriptionName)'; absorption requires 'single mut ptr'"
                                )
                            }
                            try validateIsolatedPtrPointee(srcPointee, ctx: ctx)
                            outExpr = .convertPointer(kind: .isolated, expr: checkedExpr)
                        case .multiple, .sync:
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape into '\(param.type.descriptionName)'"
                            )
                        }
                    } else {
                        guard isTemp else {
                            throw LilaCompileError.pointerError(
                                "cannot implicitly create persistent pointer '\(param.type.descriptionName)' from existing ordinary value"
                            )
                        }
                        if let pointee = param.type.pointeeType {
                            try validateIsolatedPtrPointee(pointee, ctx: ctx)
                        }
                        outExpr = .allocPointer(kind: .isolated, value: checkedExpr)
                    }
                }

            case .multipleConstPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'take', found 'mut'"
                    )
                }
                if isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        "'self' has local access only and cannot escape to parameter '\(param.name)' ('\(param.type.descriptionName)')"
                    )
                }
                if arg.marker == .take {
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
                            "'take' can only be applied to a whole variable of 'single const ptr' or 'single mut ptr' type"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it"
                        )
                    }
                    try verifyBaseType(valType)
                    guard case .pointer(.single, _) = valType else {
                        throw LilaCompileError.pointerError(
                            "'take' for '\(param.type.descriptionName)' requires a 'single const ptr' or 'single mut ptr' variable, found '\(valType.descriptionName)'"
                        )
                    }
                    if let pointee = param.type.pointeeType {
                        try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                    }
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    outExpr = .convertPointer(kind: .multiple(isMutable: false), expr: .take(checkedExpr))
                } else {
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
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
                        case .single:
                            if let pointee = param.type.pointeeType {
                                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                            }
                            outExpr = .convertPointer(kind: .multiple(isMutable: false), expr: checkedExpr)
                        case .multiple(true), .sync, .isolated:
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                            )
                        }
                    } else {
                        let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                            ? ctx.env.eraseToRuntimeType(valType)
                            : valType
                        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                        if srcKind == .singleConstPtr || srcKind == .singleMutPtr {
                            throw LilaCompileError.pointerError(
                                "cannot share single pointer without 'take'; use 'take \(arg.expr)' to promote to '\(param.type.descriptionName)'"
                            )
                        }
                        let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                        if let msg = checkPointerConversion(
                            paramName: param.name,
                            source: srcKind,
                            sourceType: valType,
                            target: targetMode,
                            targetType: param.type,
                            isNonCopyableValue: nonCopyable
                        ) {
                            throw LilaCompileError.pointerError(msg)
                        }
                        outExpr = checkedExpr
                    }
                }

            case .syncMutPtr:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to parameter '\(param.name)'"
                    )
                }
                guard case .pointer(.sync(isMutable: true), _) = valType else {
                    throw LilaCompileError.pointerError(
                        "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                    )
                }
                outExpr = checkedExpr

            case .localMutableView:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                let (checkedExpr, evaluatedType, _) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if !isTemp {
                    if isAddressablePathMutable(arg.expr, ctx: ctx) == .ordinaryLet {
                        throw LilaCompileError.pointerError(
                            "cannot obtain mutable view for parameter '\(param.name)' from read-only binding"
                        )
                    }
                }
                outExpr = checkedExpr

            case .view, .borrowed, .byValue:
                let isNonPointerMode = (targetMode == .byValue || targetMode == .borrowed)
                let isLocalViewParam = containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                if isNonPointerMode && isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        "'self' has local access only and cannot escape to parameter '\(param.name)'"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation, !targetMode.isLocal && !isLocalViewParam {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
                    )
                }
                if case .view = targetMode,
                   containsSyncPtr(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil || isSynchronizedObjectType(valType, env: ctx.env) {
                    throw LilaCompileError.pointerError(
                        "cannot form 'view' borrow from synchronized type '\(valType.descriptionName)'"
                    )
                }
                if case .pointer(let outerK, .pointer(let innerK, _)) = valType, outerK.isLocal {
                    let srcKind: PointerSourceKind = (outerK.isMutable && innerK.isMutable) ? .mut : .view
                    let nonCopyable = !isTemp && isNonCopyable(valType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                } else if isTemp, case .pointer(let k, _) = valType {
                    let srcKind: PointerSourceKind
                    switch k {
                    case .single(false): srcKind = .singleConstPtr
                    case .single(true): srcKind = .singleMutPtr
                    case .multiple: srcKind = .multipleConstPtr
                    case .sync: srcKind = .syncMutPtr
                    case .local(false): srcKind = .view
                    case .local(true): srcKind = .mut
                    case .isolated: srcKind = ctx.isInIsolatedMutableContext ? .isolatedMutPtr : .isolatedPtr
                    }
                    let nonCopyable = isNonCopyable(valType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        if isNonPointerMode, case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(msg)
                    }
                } else {
                    let effectiveValType = (!valType.isPointer && ctx.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        if isNonPointerMode, case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(msg)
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
                rootKey: syntacticRootVarKey(arg.expr, env: ctx.env),
                provenance: capturedArgProvenance,
                isExclusive: argIsExclusive,
                isTemp: isTemp,
                takeVar: takeVarKey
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

        // Apply moves for `take` arguments now that exclusivity and conversions have succeeded.
        for access in argAccesses {
            if let key = access.takeVar {
                ctx.movedVariables.insert(key)
            }
        }

        return (loweredArgs, argProvenances)
    }

    /// Unified call-site borrow & exclusivity checker.
    /// Enforces all four overlap rules through `BorrowCapability` so `view`/`mut` parameters,
    /// automatic borrows, `mutating self`, and destructive `Optional` `take`
    /// share a single exclusivity implementation:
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
                try checkBorrowLocks(accessing: argPath, throughKey: access.rootKey, isWrite: access.isExclusive, ctx: ctx)
            }
        }

        // 1. Iterated-path exclusivity & 2. Mutable-global aliasing guard
        for access in args {
            if let argPath = access.path {
                if access.isExclusive,
                   ctx.iteratedPaths.contains(where: { $0.overlaps(argPath) }) {
                    throw LilaCompileError.pointerError(
                        "cannot mutate or transfer '\(argPath.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
                if access.capability.isSharedBorrow, !access.isTemp, calleeEffects.permits(.state),
                   argPath.rootScopeDepth == 0,
                   let globalBinding = ctx.env.scopes.first?.variables[argPath.rootName],
                   globalBinding.isMutable {
                    throw LilaCompileError.pointerError(
                        "cannot pass mutable global '\(argPath.rootName)' to a read-only borrowed parameter of a function with '@sideEffects(State)'; copy it into a local variable first"
                    )
                }
            }
            for root in access.provenance where root.path.rootScopeDepth != tempRootDepth {
                if (root.mode == .exclusive || access.isExclusive),
                   ctx.iteratedPaths.contains(where: { $0.overlaps(root.path) }) {
                    throw LilaCompileError.pointerError(
                        "cannot mutably borrow '\(root.path.rootName)' while it is being iterated in a 'for..in' loop"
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

        // 3. Argument vs argument: overlapping paths conflict if either access is exclusive.
        for i in 0..<args.count {
            let effI = effectiveAccesses(args[i])
            guard !effI.isEmpty else { continue }
            for j in (i + 1)..<args.count {
                if areDisjointFieldsOnSameVariable(args[i].path, args[j].path),
                   let pI = args[i].path, let pJ = args[j].path {
                    if pI.overlaps(pJ) && (args[i].isExclusive || args[j].isExclusive) {
                        throw LilaCompileError.pointerError(
                            "conflicting access to overlapping path '\(pI.rootName)' in function call"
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
                                "conflicting access to overlapping path '\(pathI.rootName)' in function call"
                            )
                        }
                    }
                }
            }
        }

        // 4. Receiver vs argument: mutating receiver conflicts with overlapping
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
                            "conflicting access to overlapping path '\(recvP.rootName)' between method receiver and argument"
                        )
                    }
                    continue
                }
                let effArgs = effectiveAccesses(access)
                for (recvPath, recvIsExclusive) in receiverEntries {
                    for (argPath, argIsExclusive) in effArgs {
                        if recvPath.overlaps(argPath) && (recvIsExclusive || argIsExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(recvPath.rootName)' between method receiver and argument"
                            )
                        }
                    }
                }
            }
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
                "'self' has local access only inside '\(ctxName)' and cannot escape into \(contextDesc)"
            )
        }

        // Explicit target type given (annotated var/let, reassignment, or function return)
        if let target = targetType {
            if case .pointer(let targetKind, let targetPointee) = target {
                if case .multiple(isMutable: true) = targetKind {
                    throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")
                }
                if case .sync(isMutable: false) = targetKind {
                    throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported; use 'sync mut ptr'")
                }
                if targetKind.isLocal {
                    if contextDesc.hasPrefix("assignment to "),
                       targetKind == .local(isMutable: false),
                       inferredType == target {
                        let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                        return (loweredValue, target, origin)
                    }
                    let isLocalVarInit = contextDesc.hasPrefix("variable ")
                    let isLocalVarStore = isLocalVarInit || contextDesc.hasPrefix("assignment to ")
                    if allowLocalFieldStore || allowLocalReturn || isLocalVarStore {
                        // Case A & B: Initializing `let v: view T := place` (1-level value -> view T or 2-level pointer -> view (ptr U))
                        if targetKind == .local(isMutable: false) && isLocalVarInit {
                            if targetPointee.isPointer, isTypeAssignable(inferredType, to: targetPointee) {
                                guard isAddressablePath(rawValueExpr, ctx: ctx) else {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from temporary expression in \(contextDesc)"
                                    )
                                }
                                if let syncHit = containsSyncPtr(inferredType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from type containing '\(syncHit)'"
                                    )
                                }
                                return (loweredValue, target, resolveAccessPath(for: rawValueExpr, ctx: ctx))
                            }
                            if !inferredType.isPointer {
                                guard isAddressablePath(rawValueExpr, ctx: ctx) else {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from temporary expression in \(contextDesc)"
                                    )
                                }
                                if isSynchronizedObjectType(inferredType, env: ctx.env) ||
                                   containsSyncPtr(inferredType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from '\(inferredType.descriptionName)'"
                                    )
                                }
                                guard isTypeAssignable(inferredType, to: targetPointee) else {
                                    throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                                }
                                return (loweredValue, target, resolveAccessPath(for: rawValueExpr, ctx: ctx))
                            }
                        }
                        guard case .pointer(let srcKind, let srcPointee) = inferredType else {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)' in \(contextDesc)"
                            )
                        }
                        if srcKind.isSync || containsSyncPtr(inferredType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
                            throw LilaCompileError.pointerError(
                                "cannot form '\(targetKind.modifierDescription)' borrow from '\(inferredType.descriptionName)'"
                            )
                        }
                        guard isTypeAssignable(srcPointee, to: targetPointee) else {
                            throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                        }
                        if targetKind.isMutable && !srcKind.isMutable {
                            throw LilaCompileError.pointerError(
                                "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if !targetKind.isMutable, isAddressablePath(rawValueExpr, ctx: ctx) && srcKind == .local(isMutable: true) && (allowLocalFieldStore || allowLocalReturn) {
                            if case .variable(let vName) = rawValueExpr,
                               let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.currentCallableScopeDepth ?? 1) {
                                ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                            }
                        }
                        if targetKind.isMutable && isAddressablePath(rawValueExpr, ctx: ctx) && (isNonCopyable(inferredType, ctx: ctx) || srcKind.isMutable) {
                            if allowLocalFieldStore || allowLocalReturn,
                               case .variable(let vName) = rawValueExpr,
                               let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.currentCallableScopeDepth ?? 1) {
                                ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                            } else if !isLocalVarStore {
                                throw LilaCompileError.pointerError(
                                    "cannot copy mutable borrow '\(inferredType.descriptionName)' into \(contextDesc)"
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
                        "borrow type '\(target.descriptionName)' is not allowed in \(contextDesc)"
                    )
                }

                // Case 1: RHS is already a pointer
                if case .pointer(let srcKind, let srcPointee) = inferredType {
                    guard isTypeAssignable(srcPointee, to: targetPointee) else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                    if srcKind.isLocal {
                        throw LilaCompileError.pointerError(
                            "borrow '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                        )
                    }

                    func resolveSingleTransfer(forMultiple: Bool = false) throws -> LilaExpr {
                        if case .take = loweredValue {
                            return loweredValue
                        }
                        if case .variable(let vName) = rawValueExpr {
                            if let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.currentCallableScopeDepth ?? 1),
                               (contextDesc == "__bufSet" || ctx.bufTakeVariables.contains(VarKey(scopeDepth: depth, name: vName))) {
                                ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                                return .take(.variable(vName))
                            }
                            let msg = forMultiple
                                ? "cannot share single pointer '\(vName)' without 'take'; use 'take \(vName)' to promote to '\(target.descriptionName)'"
                                : "cannot copy single pointer '\(vName)'; use 'take \(vName)' to transfer ownership"
                            throw LilaCompileError.pointerError(msg)
                        }
                        if isAddressablePath(rawValueExpr, ctx: ctx) {
                            throw LilaCompileError.pointerError(
                                "cannot move out of non-Optional field without 'take' or wrapping in 'Optional<...>'"
                            )
                        }
                        return loweredValue
                    }

                    switch (srcKind, targetKind) {
                    case (.single(let srcMut), .single(let dstMut)):
                        if dstMut && !srcMut {
                            throw LilaCompileError.pointerError(
                                "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if !dstMut,
                           let offending = containsSyncPtr(targetPointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        if srcMut && !dstMut {
                            return (.convertPointer(kind: targetKind, expr: transferred), target, nil)
                        }
                        return (transferred, target, nil)

                    case (.single, .multiple(isMutable: false)):
                        let transferred = try resolveSingleTransfer(forMultiple: true)
                        try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
                        return (.convertPointer(kind: targetKind, expr: transferred), target, nil)

                    case (.multiple, .single):
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
                        )

                    case (.multiple(isMutable: false), .multiple(isMutable: false)):
                        return (loweredValue, target, nil)

                    case (.sync(isMutable: true), .sync(isMutable: true)):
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
                                "cannot absorb read-only '\(inferredType.descriptionName)' into '\(target.descriptionName)'; absorption requires 'single mut ptr'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        try validateIsolatedPtrPointee(targetPointee, ctx: ctx)
                        return (.convertPointer(kind: .isolated, expr: transferred), target, nil)

                    case (.isolated, .single), (.isolated, .multiple):
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'; absorption into an isolated object is one-way"
                        )

                    default:
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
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

                // Case 2: RHS is an ordinary value — allowed ONLY if fresh
                if !isTypeAssignable(inferredType, to: targetPointee) {
                    if ctx.env.isImmediateNewtypeConversion(from: inferredType, to: targetPointee) {
                        try checkImplicitNewtypeConversion(from: inferredType, to: targetPointee, ctx: &ctx)
                    } else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                }
                if targetKind.isSync {
                    throw LilaCompileError.pointerError(
                        "cannot implicitly create '\(target.descriptionName)' from '\(inferredType.descriptionName)'; instantiate the synchronized object directly"
                    )
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot implicitly create persistent pointer '\(target.descriptionName)' from existing ordinary value"
                    )
                }
                if case .single(isMutable: false) = targetKind,
                   let offending = containsSyncPtr(targetPointee, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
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
                        "borrow '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                    )
                }
                if isTypeAssignable(srcPointee, to: target) {
                    throw LilaCompileError.pointerError(
                        "cannot convert pointer '\(inferredType.descriptionName)' to value type '\(target.descriptionName)'"
                    )
                }
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }

            guard isTypeAssignable(inferredType, to: target) else {
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }
            if isAddressablePath(rawValueExpr, ctx: ctx) && isNonCopyable(inferredType, ctx: ctx) {
                let isPermittedReturnOrBuf = (contextDesc == "__bufSet")
                    || (allowLocalReturn && contextDesc == "return statement"
                        && (ctx.isInsideStdlib || containsLocalType(target, env: ctx.env, activeTypeParams: ctx.activeTypeParams)))
                if isPermittedReturnOrBuf,
                   case .variable(let vName) = rawValueExpr,
                   let (_, depth) = ctx.env.lookupVariableWithDepth(vName),
                   depth >= (ctx.currentCallableScopeDepth ?? 1) {
                    ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                    return (contextDesc == "__bufSet" ? .take(.variable(vName)) : loweredValue, target, nil)
                }
                throw LilaCompileError.pointerError(
                    "cannot move or copy non-copyable value of type '\(inferredType.descriptionName)'; wrap it in 'single const ptr' or 'single mut ptr' and move with 'take'"
                )
            }
            return (loweredValue, target, nil)
        }

        // Unannotated `let` / `var` declaration
        if case .pointer(let srcKind, _) = inferredType {
            switch srcKind {
            case .local(isMutable: false):
                let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                return (loweredValue, inferredType, origin)

            case .local(isMutable: true):
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot copy exclusive mutable borrow '\(inferredType.descriptionName)'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .single:
                if case .take = loweredValue {
                    return (loweredValue, inferredType, nil)
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot copy single pointer without 'take'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .multiple(isMutable: false), .sync(isMutable: true):
                return (loweredValue, inferredType, nil)

            case .multiple(isMutable: true):
                throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")

            case .sync(isMutable: false):
                throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported")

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
                "cannot copy non-copyable value of type '\(inferredType.descriptionName)'"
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
                "function '\(callableName)' returning a 'view'/'mut' borrow must declare '@lifetime(...)'"
            )
        }
        if allowed.contains(where: { $0.isImmortal }) {
            for root in provenance {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' with '@lifetime(immortal)' cannot depend on a temporary value"
                    )
                }
                if isImmortalAccessPath(root.path, ctx: ctx) {
                    continue
                }
                throw LilaCompileError.pointerError(
                    "returned borrow from '\(callableName)' with '@lifetime(immortal)' cannot depend on '\(root.path.rootName)'"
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
                        "returned borrow from '\(callableName)' depends on 'self', which is not listed in '@lifetime(...)'"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        "'@lifetime(self)' in '\(callableName)' must be '@lifetime(mut self)' to return an exclusive mutable borrow"
                    )
                }
            } else {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' depends on a temporary value that goes out of scope"
                    )
                }
                guard root.path.rootScopeDepth == paramScopeDepth,
                      let src = allowed.first(where: { $0.paramName == root.path.rootName }) else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' depends on local '\(root.path.rootName)', which does not live long enough"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        "'@lifetime(\(src.paramName))' in '\(callableName)' must be '@lifetime(mut \(src.paramName))' to return an exclusive mutable borrow"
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
                        "cannot call '@sideEffects(State)' function while mutable global '\(root.path.rootName)' is borrowed by '\(lock.ownerVarName)'"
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
                return k == .multiple(isMutable: true) || k.isSync
            }
            return false
        case .selfRef:
            return false
        case .memberAccess(let inner, _):
            if pathTraversesMultipleMutOrLocalMultiple(inner, ctx: ctx) { return true }
            if let t = inferredPathType(expr, ctx: ctx),
               case .pointer(let k, _) = t {
                return k == .multiple(isMutable: true) || k.isSync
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
                        "cannot derive a borrowed view through 'sync mut ptr'"
                    )
                }
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }), idx < args.count {
                if pathTraversesMultipleMutOrLocalMultiple(args[idx].expr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot derive a borrowed view through 'sync mut ptr' parameter '\(src.paramName)'"
                    )
                }
            }
        }
    }

    static func syntacticRootVarKey(_ expr: LilaExpr, env: LilaTypeEnv) -> VarKey? {
        switch expr {
        case .variable(let name):
            guard let (_, depth) = env.lookupVariableWithDepth(name) else { return nil }
            return VarKey(scopeDepth: depth, name: name)
        case .memberAccess(let inner, _), .mutBorrow(let inner), .take(let inner):
            return syntacticRootVarKey(inner, env: env)
        default:
            return nil
        }
    }

    static func checkBorrowLocks(
        accessing path: AccessPath,
        through expr: LilaExpr? = nil,
        throughKey explicitKey: VarKey? = nil,
        isWrite: Bool,
        ctx: CheckContext
    ) throws {
        let rootKey = explicitKey ?? expr.flatMap { syntacticRootVarKey($0, env: ctx.env) }
        let startIdx: Int
        if let k = rootKey,
           let ownerIdx = ctx.activeBorrowLocks.lastIndex(where: { $0.ownerScopeDepth == k.scopeDepth && $0.ownerVarName == k.name }) {
            startIdx = ownerIdx + 1
        } else {
            startIdx = 0
        }
        for lock in ctx.activeBorrowLocks.dropFirst(startIdx) {
            for root in lock.roots {
                guard root.path.rootScopeDepth != tempRootDepth else { continue }
                if root.path.overlaps(path) {
                    if root.mode == .exclusive {
                        throw LilaCompileError.pointerError(
                            "cannot \(isWrite ? "mutate" : "read") '\(path.rootName)' while exclusive mutable borrow '\(lock.ownerVarName)' is in scope"
                        )
                    } else if isWrite {
                        throw LilaCompileError.pointerError(
                            "cannot mutate '\(path.rootName)' while read-only borrow '\(lock.ownerVarName)' is in scope"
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
