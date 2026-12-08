// PointerTypeValidation.swift
//
// Pointer type validation, resource boundary checks, non-copyability,
// and isolation pointer queries (`LilaTypeChecker` extension).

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

    struct NominalTypeFlags {
        let isLocal: Bool
        let isIsolated: Bool
        let isSynchronized: Bool
        let hasDeinit: Bool
    }

    enum ResolvedNominalInfo {
        case activeTypeParam
        case alias(LilaType)
        case newtype(baseRuntimeType: LilaType)
        case nominal(flags: NominalTypeFlags, fieldTypes: [LilaType])
    }

    static func resolveNominalInfo(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        includeFields: Bool = true
    ) -> ResolvedNominalInfo? {
        switch type {
        case .custom(let name):
            if activeTypeParams[name] != nil {
                return .activeTypeParam
            }
            if let aliasT = env.lookupTypeAlias(name) {
                return .alias(aliasT)
            }
            if let nt = env.lookupNewtype(name) {
                return .newtype(baseRuntimeType: nt.baseRuntimeType)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.deinitDecl != nil
                    ),
                    fieldTypes: includeFields ? obj.fields.map(\.type) : []
                )
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.deinitBody != nil
                    ),
                    fieldTypes: includeFields ? st.fields.map(\.type) : []
                )
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                let fields: [LilaType] = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
                return .nominal(
                    flags: NominalTypeFlags(isLocal: false, isIsolated: false, isSynchronized: false, hasDeinit: false),
                    fieldTypes: fields
                )
            }
            return nil
        case .generic(let baseName, let args):
            if let obj = env.lookupObject(baseName) {
                let fields: [LilaType]
                if includeFields {
                    let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                    fields = obj.fields.map { substituteTypeRaw($0.type, map: subMap, selfType: type) }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.deinitDecl != nil
                    ),
                    fieldTypes: fields
                )
            }
            if let st = env.lookupStruct(baseName) {
                let fields: [LilaType]
                if includeFields {
                    let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                    fields = st.fields.map { substituteTypeRaw($0.type, map: subMap, selfType: type) }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.deinitBody != nil
                    ),
                    fieldTypes: fields
                )
            }
            if let u = env.lookupUnion(baseName) {
                let fields: [LilaType]
                if includeFields {
                    let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                    fields = u.variants.flatMap { v in
                        v.fields.map { substituteTypeRaw($0.type, map: subMap, selfType: type) }
                    }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: NominalTypeFlags(isLocal: false, isIsolated: false, isSynchronized: false, hasDeinit: false),
                    fieldTypes: fields
                )
            }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] {
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.deinitDecl != nil
                    ),
                    fieldTypes: includeFields ? obj.fields.map(\.type) : []
                )
            }
            if let st = env.instantiatedStructs[mangled] {
                return .nominal(
                    flags: NominalTypeFlags(
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.deinitBody != nil
                    ),
                    fieldTypes: includeFields ? st.fields.map(\.type) : []
                )
            }
            if let u = env.instantiatedUnions[mangled] {
                let fields: [LilaType] = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
                return .nominal(
                    flags: NominalTypeFlags(isLocal: false, isIsolated: false, isSynchronized: false, hasDeinit: false),
                    fieldTypes: fields
                )
            }
            return nil
        default:
            return nil
        }
    }

    static func isLocalCompositeType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var current = type
        var visited = Set<LilaType>()
        while true {
            if case .localComposite(let inner) = current {
                current = inner
                continue
            }
            guard visited.insert(current).inserted else { return false }
            switch resolveNominalInfo(current, env: env, includeFields: false) {
            case .alias(let aliasT):
                current = aliasT
            case .nominal(let flags, _):
                return flags.isLocal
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

    static func containsLocalType(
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
        case .custom, .generic:
            if case .custom(let name) = type, activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            switch resolveNominalInfo(type, env: env, activeTypeParams: activeTypeParams) {
            case .activeTypeParam:
                return false
            case .alias(let aliasT):
                return containsLocalType(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .newtype(let baseRuntimeType):
                return containsLocalType(baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .nominal(let flags, let fieldTypes):
                if flags.isLocal { return true }
                return fieldTypes.contains { containsLocalType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            case .none:
                if case .generic(_, let args) = type {
                    return args.contains { containsLocalType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
                }
                return false
            }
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

    static func containsLocalMutPtr(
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
        var visited = Set<LilaType>()
        while visited.insert(current).inserted {
            switch resolveNominalInfo(current, env: env, includeFields: false) {
            case .alias(let aliasT):
                current = aliasT
            case .nominal(let flags, _):
                return flags.isIsolated
            default:
                return false
            }
        }
        return false
    }

    static func containsIsolatedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsIsolatedObject(type, env: env, visited: &visited)
    }

    static func containsIsolatedObject(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .custom, .generic:
            guard visited.insert(type).inserted else { return false }
            switch resolveNominalInfo(type, env: env) {
            case .alias(let aliasT):
                return containsIsolatedObject(aliasT, env: env, visited: &visited)
            case .newtype(let baseRuntimeType):
                return containsIsolatedObject(baseRuntimeType, env: env, visited: &visited)
            case .nominal(let flags, let fieldTypes):
                if flags.isIsolated { return true }
                return fieldTypes.contains { containsIsolatedObject($0, env: env, visited: &visited) }
            case .activeTypeParam, .none:
                if case .generic(_, let args) = type {
                    return args.contains { containsIsolatedObject($0, env: env, visited: &visited) }
                }
                return false
            }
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

    static func containsIsolatedPtr(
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
        case .custom, .generic:
            if case .custom(let name) = type, ctx.activeTypeParams[name] != nil { return nil }
            guard visited.insert(type).inserted else { return nil }
            let resolved = resolveNominalInfo(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
            if case .nominal(let flags, _) = resolved, flags.isIsolated {
                return nil
            }
            if case .generic(_, let args) = type {
                for arg in args {
                    if let hit = containsIsolatedPtr(arg, ctx: ctx, visited: &visited) { return hit }
                }
            }
            switch resolved {
            case .activeTypeParam, .none:
                return nil
            case .alias(let aliasT):
                return containsIsolatedPtr(aliasT, ctx: ctx, visited: &visited)
            case .newtype(let baseRuntimeType):
                return containsIsolatedPtr(baseRuntimeType, ctx: ctx, visited: &visited)
            case .nominal(_, let fieldTypes):
                for f in fieldTypes {
                    if let hit = containsIsolatedPtr(f, ctx: ctx, visited: &visited) { return hit }
                }
                return nil
            }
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

    static func findResourceViolationForIsolatedPtr(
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
        var visited = Set<LilaType>()
        while visited.insert(current).inserted {
            switch resolveNominalInfo(current, env: env, includeFields: false) {
            case .alias(let aliasT):
                current = aliasT
            case .nominal(let flags, _):
                return flags.isSynchronized
            default:
                return false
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

    static func containsSyncPtr(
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
        case .custom, .generic:
            if case .custom(let name) = type, activeTypeParams[name] != nil { return nil }
            guard visited.insert(type).inserted else { return nil }
            if case .generic(_, let args) = type {
                for arg in args {
                    if let hit = containsSyncPtr(arg, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
            }
            switch resolveNominalInfo(type, env: env, activeTypeParams: activeTypeParams) {
            case .activeTypeParam, .none:
                return nil
            case .alias(let aliasT):
                return containsSyncPtr(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .newtype(let baseRuntimeType):
                return containsSyncPtr(baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .nominal(let flags, let fieldTypes):
                if flags.isSynchronized { return nil }
                for f in fieldTypes {
                    if let hit = containsSyncPtr(f, env: env, activeTypeParams: activeTypeParams, visited: &visited) { return hit }
                }
                return nil
            }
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

    static func findResourceViolationForMultiplePtr(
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
                || baseName == LilaStdlibNames.range
                || baseName == LilaStdlibNames.closedRange {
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
            case .custom, .generic:
                if case .custom(let name) = current, ctx.activeTypeParams[name] != nil { continue }
                if !visited.insert(current).inserted { continue }
                switch resolveNominalInfo(current, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                case .activeTypeParam:
                    continue
                case .alias(let aliasT):
                    worklist.append(aliasT)
                case .newtype(let baseRuntimeType):
                    worklist.append(baseRuntimeType)
                case .nominal(let flags, let fieldTypes):
                    if flags.hasDeinit { return true }
                    worklist.append(contentsOf: fieldTypes)
                case .none:
                    if case .generic(_, let args) = current {
                        worklist.append(contentsOf: args)
                    }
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
            case .custom, .generic:
                if case .custom(let name) = current, ctx.activeTypeParams[name] != nil { continue }
                if !visited.insert(current).inserted { continue }
                switch resolveNominalInfo(current, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                case .activeTypeParam, .none:
                    continue
                case .alias(let aliasT):
                    worklist.append(aliasT)
                case .newtype(let baseRuntimeType):
                    worklist.append(baseRuntimeType)
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized { continue }
                    if flags.isIsolated || flags.hasDeinit { return true }
                    worklist.append(contentsOf: fieldTypes)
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

    static func containsDisallowedIsolatedFieldPtr(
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

    static func isPointerFree(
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
        case .custom, .generic:
            if case .custom(let name) = type, ctx.activeTypeParams[name] != nil { return true }
            guard visited.insert(type).inserted else { return true }
            if case .generic(let baseName, let args) = type,
               (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
               let elem = args.first,
               !isPointerFree(elem, ctx: ctx, visited: &visited) {
                return false
            }
            switch resolveNominalInfo(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            case .activeTypeParam, .none:
                return true
            case .alias(let aliasT):
                return isPointerFree(aliasT, ctx: ctx, visited: &visited)
            case .newtype(let baseRuntimeType):
                return isPointerFree(baseRuntimeType, ctx: ctx, visited: &visited)
            case .nominal(let flags, let fieldTypes):
                if flags.isSynchronized { return true }
                if flags.isIsolated || flags.isLocal { return false }
                return fieldTypes.allSatisfy { isPointerFree($0, ctx: ctx, visited: &visited) }
            }
        default:
            return true
        }
    }

    static func isCopyableAndPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        !isNonCopyable(type, ctx: ctx) && isPointerFree(type, ctx: ctx)
    }

}
