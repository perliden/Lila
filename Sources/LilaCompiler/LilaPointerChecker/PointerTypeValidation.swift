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
        public let originatesFromOwnedOrDirectSource: Bool

        public init(
            path: AccessPath,
            mode: BorrowLockMode,
            originatesFromOwnedOrDirectSource: Bool = false
        ) {
            self.path = path
            self.mode = mode
            self.originatesFromOwnedOrDirectSource = originatesFromOwnedOrDirectSource
        }
    }

    public struct TwoComponentProvenance: Equatable, Hashable, Sendable {
        public var inherited: [ProvenanceRoot]
        public var cursorLocks: [ProvenanceRoot]

        public static let empty = TwoComponentProvenance(inherited: [], cursorLocks: [])

        public init(inherited: [ProvenanceRoot] = [], cursorLocks: [ProvenanceRoot] = []) {
            self.inherited = inherited
            self.cursorLocks = cursorLocks
        }

        public var isEmpty: Bool {
            inherited.isEmpty && cursorLocks.isEmpty
        }

        public var allRoots: [ProvenanceRoot] {
            LilaTypeChecker.mergeProvenanceRoots(inherited + cursorLocks)
        }

        private static func remappingRoots(
            _ roots: [ProvenanceRoot],
            to mode: BorrowLockMode
        ) -> [ProvenanceRoot] {
            roots.map {
                ProvenanceRoot(
                    path: $0.path,
                    mode: mode,
                    originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
                )
            }
        }

        public func downgradedToRead() -> TwoComponentProvenance {
            TwoComponentProvenance(
                inherited: Self.remappingRoots(inherited, to: .read),
                cursorLocks: Self.remappingRoots(cursorLocks, to: .read)
            )
        }

        public func upgradedToExclusive() -> TwoComponentProvenance {
            TwoComponentProvenance(
                inherited: Self.remappingRoots(inherited, to: .exclusive),
                cursorLocks: Self.remappingRoots(cursorLocks, to: .exclusive)
            )
        }

        public static func union(_ list: [TwoComponentProvenance]) -> TwoComponentProvenance {
            var allInherited: [ProvenanceRoot] = []
            var allCursorLocks: [ProvenanceRoot] = []
            for p in list {
                allInherited.append(contentsOf: p.inherited)
                allCursorLocks.append(contentsOf: p.cursorLocks)
            }
            return TwoComponentProvenance(
                inherited: LilaTypeChecker.mergeProvenanceRoots(allInherited),
                cursorLocks: LilaTypeChecker.mergeProvenanceRoots(allCursorLocks)
            )
        }
    }

    public struct ActiveBorrowLock: Equatable, Hashable, Sendable {
        public let ownerScopeDepth: Int
        public let ownerVarName: String
        public let ownerPath: AccessPath?
        public var provenance: TwoComponentProvenance

        public var roots: [ProvenanceRoot] {
            provenance.allRoots
        }

        public init(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            provenance: TwoComponentProvenance
        ) {
            self.ownerScopeDepth = ownerScopeDepth
            self.ownerVarName = ownerVarName
            self.ownerPath = ownerPath
            self.provenance = provenance
        }

        public init(ownerScopeDepth: Int, ownerVarName: String, ownerPath: AccessPath? = nil, roots: [ProvenanceRoot]) {
            self.init(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: TwoComponentProvenance(inherited: roots, cursorLocks: [])
            )
        }
    }

    static let tempRootDepth = Int.max

    enum PointerTypePosition {
        case variable(name: String)
        case field(owner: String, name: String)
        case localField(owner: String, name: String)
        case localGenericArg(container: String, param: String)
        case param(callable: String, name: String)
        case returnType(callable: String)
        case returnTypeWithLifetime(callable: String)
        case localPointerPointee(context: String)
        case syncPointee
        case other(context: String)
    }

    enum PointerSourceKind: Equatable {
        case ordinaryVar
        case ordinaryLet
        case temporary
        case singleConstPtr
        case singleMutPtr
        case multipleConstPtr
        case linkPtr(isReadOnly: Bool)
        case syncMutPtr
        case view
        case mut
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

        var isBorrow: Bool {
            switch self {
            case .sharedBorrow, .exclusiveBorrow: return true
            case .valueCopy, .ownedTransfer, .persistentShared: return false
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
            case .valueCopy, .sharedBorrow, .persistentShared(isMutable: false):
                return false
            }
        }

        var isNonEscapingLocal: Bool {
            switch self {
            case .sharedBorrow(isExplicitLocal: true), .exclusiveBorrow:
                return true
            case .valueCopy, .sharedBorrow(isExplicitLocal: false), .ownedTransfer, .persistentShared:
                return false
            }
        }

        var isMutableAccess: Bool {
            switch self {
            case .exclusiveBorrow, .ownedTransfer(isMutable: true), .persistentShared(isMutable: true):
                return true
            case .valueCopy, .sharedBorrow, .ownedTransfer(isMutable: false), .persistentShared(isMutable: false):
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
        let provenance: TwoComponentProvenance
        let isExclusive: Bool
        let isTemp: Bool
        let takeVar: VarKey?

        init(
            capability: BorrowCapability,
            path: AccessPath?,
            rootKey: VarKey? = nil,
            provenance: TwoComponentProvenance,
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
        case linkPtr
        case syncMutPtr
        case takeSingleConstPtr
        case takeSingleMutPtr
        case takeOptionalSinglePtr
        case borrowed
        case byValue

        var borrowCapability: BorrowCapability {
            switch self {
            case .view: return .sharedBorrow(isExplicitLocal: true)
            case .mut, .localMutableView: return .exclusiveBorrow
            case .multipleConstPtr, .syncMutPtr: return .persistentShared(isMutable: false)
            case .linkPtr: return .valueCopy
            case .takeSingleConstPtr, .takeOptionalSinglePtr: return .ownedTransfer(isMutable: false)
            case .takeSingleMutPtr: return .ownedTransfer(isMutable: true)
            case .borrowed: return .sharedBorrow(isExplicitLocal: false)
            case .byValue: return .valueCopy
            }
        }

        var expectedMarker: LilaArgMarker {
            switch self {
            case .mut: return .mut
            case .takeSingleConstPtr, .takeSingleMutPtr, .takeOptionalSinglePtr: return .take
            case .view, .localMutableView, .multipleConstPtr, .linkPtr, .syncMutPtr, .borrowed, .byValue: return .none
            }
        }

        var isExclusive: Bool { borrowCapability.isExclusive }

        var isLocal: Bool { borrowCapability.isNonEscapingLocal }

        var baseType: (LilaType) -> LilaType {
            switch self {
            case .view: return { .pointer(.local(isMutable: false), $0) }
            case .mut: return { .pointer(.local(isMutable: true), $0) }
            case .multipleConstPtr: return { .pointer(.multiple(isMutable: false), $0) }
            case .linkPtr: return { .pointer(.multiple(isMutable: true), $0) }
            case .syncMutPtr: return { .pointer(.sync(isMutable: true), $0) }
            case .takeSingleConstPtr: return { .pointer(.single(isMutable: false), $0) }
            case .takeSingleMutPtr: return { .pointer(.single(isMutable: true), $0) }
            case .takeOptionalSinglePtr, .localMutableView, .borrowed, .byValue: return { $0 }
            }
        }
    }

    // MARK: - Pointer Type Validation & Resource Boundaries

    enum NominalKind {
        case `struct`
        case object
        case union
    }

    struct NominalTypeFlags {
        let kind: NominalKind
        let name: String
        let isLocal: Bool
        let isIsolated: Bool
        let isSynchronized: Bool
        let hasDeinit: Bool
    }

    enum ResolvedNominalInfo {
        case activeTypeParam
        case alias(LilaType)
        case newtype(immediateUnderlying: LilaType, baseRuntimeType: LilaType)
        case nominal(flags: NominalTypeFlags, fieldTypes: [LilaType])
    }

    enum NominalLookupSource {
        case env(LilaTypeEnv)
        case reflect(ReflectMetadataTable)
    }

    struct NominalCycleWalker {
        let source: NominalLookupSource
        let activeTypeParams: [String: LilaTypespecExpr?]

        init(env: LilaTypeEnv, activeTypeParams: [String: LilaTypespecExpr?] = [:]) {
            self.init(source: .env(env), activeTypeParams: activeTypeParams)
        }

        init(source: NominalLookupSource, activeTypeParams: [String: LilaTypespecExpr?] = [:]) {
            self.source = source
            self.activeTypeParams = activeTypeParams
        }

        enum Step<Result> {
            case stop(Result)
            case skip
            case descend([LilaType])
        }

        mutating func search<Result>(
            _ root: LilaType,
            includeFields: Bool = true,
            visit: (LilaType, ResolvedNominalInfo?) -> Step<Result>
        ) -> Result? {
            // Cycle state is per-search; keeping it local prevents a reused walker from
            // silently skipping types visited by an earlier search.
            var visited = Set<LilaType>()
            var worklist: [LilaType] = [root]
            while let current = worklist.popLast() {
                let info: ResolvedNominalInfo?
                switch current {
                case .custom, .generic:
                    if case .custom(let name) = current, activeTypeParams[name] != nil {
                        info = .activeTypeParam
                    } else {
                        guard visited.insert(current).inserted else { continue }
                        switch source {
                        case .env(let env):
                            info = LilaTypeChecker.resolveNominalInfo(
                                current,
                                env: env,
                                activeTypeParams: activeTypeParams,
                                includeFields: includeFields
                            )
                        case .reflect(let reflect):
                            info = reflect.resolveNominalInfo(current, includeFields: includeFields)
                        }
                    }
                case .int8, .int16, .int32, .int64,
                     .uint8, .uint16, .uint32, .uint64,
                     .float32, .float64, .string, .bool, .void,
                     .selfType, .buffer, .pointer, .associated, .function,
                     .invocation, .threadHandle, .constant, .reflectDescriptor,
                     .localComposite, .inferred:
                    info = nil
                }

                switch visit(current, info) {
                case .stop(let result):
                    return result
                case .skip:
                    continue
                case .descend(let children):
                    for child in children.reversed() {
                        worklist.append(child)
                    }
                }
            }
            return nil
        }
    }

    private static func nominalInfo(
        kind: NominalKind,
        name: String,
        isLocal: Bool = false,
        isIsolated: Bool = false,
        isSynchronized: Bool = false,
        hasDeinit: Bool = false,
        fieldTypes: [LilaType]
    ) -> ResolvedNominalInfo {
        .nominal(
            flags: NominalTypeFlags(
                kind: kind,
                name: name,
                isLocal: isLocal,
                isIsolated: isIsolated,
                isSynchronized: isSynchronized,
                hasDeinit: hasDeinit
            ),
            fieldTypes: fieldTypes
        )
    }

    private static func objectNominalInfo(
        name: String,
        obj: CheckedObjectDef,
        fieldTypes: [LilaType]
    ) -> ResolvedNominalInfo {
        nominalInfo(
            kind: .object,
            name: name,
            isLocal: obj.isLocal,
            isIsolated: obj.isIsolated,
            isSynchronized: obj.isSynchronized,
            hasDeinit: obj.deinitDecl != nil,
            fieldTypes: fieldTypes
        )
    }

    private static func structNominalInfo(
        name: String,
        st: CheckedStructDef,
        fieldTypes: [LilaType]
    ) -> ResolvedNominalInfo {
        nominalInfo(
            kind: .struct,
            name: name,
            isLocal: st.isLocal,
            hasDeinit: st.deinitBody != nil,
            fieldTypes: fieldTypes
        )
    }

    private static func unionNominalInfo(name: String, fieldTypes: [LilaType]) -> ResolvedNominalInfo {
        nominalInfo(kind: .union, name: name, fieldTypes: fieldTypes)
    }

    private static func substitutedFieldTypes(
        _ fieldTypes: [LilaType],
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType,
        includeFields: Bool
    ) -> [LilaType] {
        guard includeFields else { return [] }
        let subMap = typeParamSubstitutionMap(typeParams, args: args)
        return fieldTypes.map { substituteTypeRaw($0, map: subMap, selfType: selfType) }
    }

    static func resolveNominalInfo(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        includeFields: Bool = true
    ) -> ResolvedNominalInfo? {
        switch type {
        case .custom(let name):
            return resolveCustomNominalInfo(name: name, env: env, activeTypeParams: activeTypeParams, includeFields: includeFields)
        case .generic(let baseName, let args):
            return resolveGenericNominalInfo(type, baseName: baseName, args: args, env: env, includeFields: includeFields)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .pointer, .associated, .function,
             .invocation, .threadHandle, .constant, .reflectDescriptor,
             .localComposite, .inferred:
            return nil
        }
    }

    private static func resolveCustomNominalInfo(
        name: String,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        includeFields: Bool
    ) -> ResolvedNominalInfo? {
        if activeTypeParams[name] != nil {
            return .activeTypeParam
        }
        if let aliasT = env.lookupTypeAlias(name) {
            return .alias(aliasT)
        }
        if let nt = env.lookupNewtype(name) {
            return .newtype(immediateUnderlying: nt.immediateUnderlying, baseRuntimeType: nt.baseRuntimeType)
        }
        // `lookupObject`/`lookupStruct`/`lookupUnion` already prefer `instantiated*` entries.
        if let obj = env.lookupObject(name) {
            return objectNominalInfo(
                name: name,
                obj: obj,
                fieldTypes: includeFields ? obj.fields.map(\.type) : []
            )
        }
        if let st = env.lookupStruct(name) {
            return structNominalInfo(
                name: name,
                st: st,
                fieldTypes: includeFields ? st.fields.map(\.type) : []
            )
        }
        if let u = env.lookupUnion(name) {
            let fields = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
            return unionNominalInfo(name: name, fieldTypes: fields)
        }
        return nil
    }

    private static func resolveGenericNominalInfo(
        _ type: LilaType,
        baseName: String,
        args: [LilaType],
        env: LilaTypeEnv,
        includeFields: Bool
    ) -> ResolvedNominalInfo? {
        if let obj = env.lookupObject(baseName) {
            let fields = substitutedFieldTypes(
                obj.fields.map(\.type),
                typeParams: obj.typeParams,
                args: args,
                selfType: type,
                includeFields: includeFields
            )
            return objectNominalInfo(name: baseName, obj: obj, fieldTypes: fields)
        }
        if let st = env.lookupStruct(baseName) {
            let fields = substitutedFieldTypes(
                st.fields.map(\.type),
                typeParams: st.typeParams,
                args: args,
                selfType: type,
                includeFields: includeFields
            )
            return structNominalInfo(name: baseName, st: st, fieldTypes: fields)
        }
        if let u = env.lookupUnion(baseName) {
            let variantFields = u.variants.flatMap { $0.fields.map(\.type) }
            let fields = substitutedFieldTypes(
                variantFields,
                typeParams: u.typeParams,
                args: args,
                selfType: type,
                includeFields: includeFields
            )
            return unionNominalInfo(name: baseName, fieldTypes: fields)
        }
        let mangled = mangleType(type)
        if let obj = env.instantiatedObjects[mangled] {
            return objectNominalInfo(
                name: baseName,
                obj: obj,
                fieldTypes: includeFields ? obj.fields.map(\.type) : []
            )
        }
        if let st = env.instantiatedStructs[mangled] {
            return structNominalInfo(
                name: baseName,
                st: st,
                fieldTypes: includeFields ? st.fields.map(\.type) : []
            )
        }
        if let u = env.instantiatedUnions[mangled] {
            let fields = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
            return unionNominalInfo(name: baseName, fieldTypes: fields)
        }
        return nil
    }

    /// Follows aliases (and, when requested, unwraps `local ...` markers) to the flags of the
    /// first resolved nominal type, guarding against alias cycles.
    private static func resolveNominalFlagsFollowingAliases(
        _ type: LilaType,
        env: LilaTypeEnv,
        unwrapLocalComposite: Bool
    ) -> NominalTypeFlags? {
        var current = type
        var visited = Set<LilaType>()
        while true {
            if unwrapLocalComposite, case .localComposite(let inner) = current {
                current = inner
                continue
            }
            guard visited.insert(current).inserted else { return nil }
            switch resolveNominalInfo(current, env: env, includeFields: false) {
            case .alias(let aliasT):
                current = aliasT
            case .nominal(let flags, _):
                return flags
            case .activeTypeParam, .newtype, .none:
                return nil
            }
        }
    }

    static func isLocalCompositeType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        resolveNominalFlagsFollowingAliases(type, env: env, unwrapLocalComposite: true)?.isLocal ?? false
    }

    private static func nonConstantGenericArgs(of type: LilaType) -> [LilaType] {
        guard case .generic(_, let args) = type else { return [] }
        return args.filter { if case .constant = $0 { return false }; return true }
    }

    private static func nominalLookupChildTypes(
        _ current: LilaType,
        info: ResolvedNominalInfo?,
        includeNominalFields: (NominalTypeFlags) -> Bool
    ) -> [LilaType] {
        var children: [LilaType] = []
        if case .generic(_, let args) = current {
            children.append(contentsOf: args)
        }
        switch info {
        case .activeTypeParam, .none:
            break
        case .alias(let aliasT):
            children.append(aliasT)
        case .newtype(_, let baseRuntimeType):
            children.append(baseRuntimeType)
        case .nominal(let flags, let fieldTypes):
            if includeNominalFields(flags) {
                children.append(contentsOf: fieldTypes)
            }
        }
        return children
    }

    static func containsLocalType(
        _ type: LilaType,
        ctx: CheckContext
    ) -> Bool {
        containsLocalType(
            type,
            source: .env(ctx.program.env),
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
    }

    private static func containsUnconditionalLocalType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        containsLocalType(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: [])
    }

    static func containsLocalType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        containsLocalType(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func containsLocalType(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        var walker = NominalCycleWalker(source: source, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let pointee):
                return kind.isLocal ? .stop(true) : .descend([pointee])
            case .localComposite:
                return .stop(true)
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                if case .custom(let name) = current, localTypeParams.contains(name) {
                    return .stop(true)
                }
                let nonConstArgs = nonConstantGenericArgs(of: current)
                switch info {
                case .activeTypeParam:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    return flags.isLocal ? .stop(true) : .descend(fieldTypes + nonConstArgs)
                case .none:
                    return nonConstArgs.isEmpty ? .skip : .descend(nonConstArgs)
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .invocation, .threadHandle,
                 .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        } ?? false
    }

    static func containsMutableLocal(
        _ type: LilaType,
        ctx: CheckContext
    ) -> Bool {
        containsMutableLocal(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
    }

    static func containsMutableLocal(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, _):
                if kind.isLocal {
                    return kind.isMutable ? .stop(true) : .skip
                }
                return .skip
            case .localComposite(let inner):
                return .descend([inner])
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                let nonConstArgs = nonConstantGenericArgs(of: current)
                switch info {
                case .activeTypeParam:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(_, let fieldTypes):
                    return .descend(fieldTypes + nonConstArgs)
                case .none:
                    return nonConstArgs.isEmpty ? .skip : .descend(nonConstArgs)
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .invocation, .threadHandle,
                 .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        } ?? false
    }

    static func containsLocalMutPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        containsMutableLocal(type, env: env, activeTypeParams: activeTypeParams)
    }

    /// Returns `true` iff `type` transitively owns a resource (`deinit`, `single (const | mut) ptr`,
    /// `Invocation`, `LiThreadHandle`, or `isolated object`), distinguishing ownership/deinit-bearing
    /// non-copyable types from borrow-only mutable local types.
    static func hasOwnershipOrDeinit(_ type: LilaType, ctx: CheckContext) -> Bool {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .invocation, .threadHandle:
                return .stop(true)
            case .pointer(let kind, _):
                switch kind {
                case .single:
                    return .stop(true)
                case .local, .multiple, .sync:
                    return .skip
                }
            case .localComposite(let inner):
                return .descend([inner])
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                switch info {
                case .activeTypeParam, .none:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized { return .skip }
                    if flags.isIsolated || flags.hasDeinit { return .stop(true) }
                    return .descend(fieldTypes)
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        } ?? false
    }

    static func isBorrowOnlyMutableLocal(_ type: LilaType, ctx: CheckContext) -> Bool {
        containsMutableLocal(type, ctx: ctx) && !hasOwnershipOrDeinit(type, ctx: ctx)
    }

    static func validateLocalTypeParamConstraints(_ typeParams: [LilaTypeParam], env: LilaTypeEnv) throws {
        for tp in typeParams where tp.allowsLocal {
            guard let constraint = tp.constraint else { continue }
            let forbiddenNames = ["NoDeinit", "Frozen", "Number"]
            for name in forbiddenNames {
                if constraintImplies(constraint, .named(name: name, typeArgs: []), env: env) {
                    throw LilaCompileError.pointerError(
                        "'<local? \(tp.name): \(constraint.descriptionName)>' cannot require '\(name)' because local instantiations do not satisfy '\(name)'; use '<\(tp.name): \(constraint.descriptionName)>' instead"
                    )
                }
            }
        }
    }

    private static func expandNominalFieldsForUnionRecursion(
        named name: String,
        env: LilaTypeEnv,
        visited: inout Set<String>,
        worklist: inout [LilaType]
    ) {
        guard visited.insert(name).inserted else { return }
        if let st = env.lookupStruct(name) {
            worklist.append(contentsOf: st.fields.map(\.type))
        } else if let obj = env.lookupObject(name), !obj.isSynchronized {
            worklist.append(contentsOf: obj.fields.map(\.type))
        } else if let u = env.lookupUnion(name) {
            worklist.append(contentsOf: u.variants.flatMap { $0.fields.map(\.type) })
        }
    }

    static func isUnionRecursive(_ unionName: String, env: LilaTypeEnv) -> Bool {
        guard let rootUnion = env.lookupUnion(unionName) else { return false }
        var visitedNominals = Set<String>()
        var worklist: [LilaType] = rootUnion.variants.flatMap { $0.fields.map(\.type) }
        while let current = worklist.popLast() {
            switch current {
            case .buffer(let elem), .localComposite(let elem):
                worklist.append(elem)
            case .custom(let name):
                if name == unionName { return true }
                if let aliasT = env.lookupTypeAlias(name) {
                    worklist.append(aliasT)
                    continue
                }
                if let nt = env.lookupNewtype(name) {
                    worklist.append(nt.immediateUnderlying)
                    continue
                }
                expandNominalFieldsForUnionRecursion(named: name, env: env, visited: &visitedNominals, worklist: &worklist)
            case .generic(let baseName, let args):
                for arg in args {
                    if case .constant = arg { continue }
                    worklist.append(arg)
                }
                if baseName == unionName { return true }
                expandNominalFieldsForUnionRecursion(named: baseName, env: env, visited: &visitedNominals, worklist: &worklist)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .pointer, .associated, .function, .invocation, .threadHandle,
                 .constant, .reflectDescriptor, .inferred:
                break
            }
        }
        return false
    }

    static func isIsolatedObjectType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        resolveNominalFlagsFollowingAliases(type, env: env, unwrapLocalComposite: false)?.isIsolated ?? false
    }

    static func containsIsolatedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var walker = NominalCycleWalker(env: env)
        return walker.search(type) { current, info in
            switch current {
            case .custom, .generic:
                switch info {
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    return flags.isIsolated ? .stop(true) : .descend(fieldTypes)
                case .activeTypeParam, .none:
                    if case .generic(_, let args) = current {
                        return .descend(args)
                    }
                    return .skip
                }
            case .buffer(let elem):
                return .descend([elem])
            case .pointer(_, let pointee):
                return .descend([pointee])
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .invocation, .threadHandle, .associated, .function,
                 .constant, .reflectDescriptor, .localComposite, .inferred:
                return .skip
            }
        } ?? false
    }

    static func containsUnwrappedIsolatedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var walker = NominalCycleWalker(env: env)
        return walker.search(type) { current, info in
            switch current {
            case .custom, .generic:
                switch info {
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    // A monitor encapsulates its NoDeinit isolated object fields; transfer is guarded by sync access.
                    if flags.isSynchronized { return .skip }
                    return flags.isIsolated ? .stop(true) : .descend(fieldTypes)
                case .activeTypeParam, .none:
                    if case .generic(_, let args) = current {
                        return .descend(args)
                    }
                    return .skip
                }
            case .buffer(let elem):
                return .descend([elem])
            case .pointer(let kind, let pointee):
                switch kind {
                case .single, .sync, .local:
                    return .skip
                case .multiple:
                    return .descend([pointee])
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .invocation, .threadHandle, .associated, .function,
                 .constant, .reflectDescriptor, .localComposite, .inferred:
                return .skip
            }
        } ?? false
    }

    static func isSynchronizedObjectType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        resolveNominalFlagsFollowingAliases(type, env: env, unwrapLocalComposite: false)?.isSynchronized ?? false
    }

    static func containsLinkPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> String? {
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                return kind.isLink ? .stop(current.descriptionName) : .descend([inner])
            case .buffer(let elem), .localComposite(let elem):
                return .descend([elem])
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return .descend([ret])
            case .function(let params, let ret, _, _):
                return .descend(params + [ret])
            case .custom, .generic:
                let children = nominalLookupChildTypes(current, info: info) { flags in
                    !flags.isSynchronized && !flags.isIsolated
                }
                return .descend(children)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        }
    }

    private static func isIdentityComparableLinkType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        var current = type
        while visited.insert(current).inserted {
            switch current {
            case .custom(let name):
                if let aliasT = env.lookupTypeAlias(name) {
                    current = aliasT
                    continue
                }
                if let nt = env.lookupNewtype(name) {
                    current = nt.baseRuntimeType
                    continue
                }
                return false
            case .pointer(.multiple(isMutable: true), _):
                return true
            case .pointer(.local(isMutable: false), let inner):
                current = inner
            case .generic("Optional", let args) where args.count == 1:
                current = args[0]
            case .pointer, .generic,
                 .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .associated, .function, .invocation, .threadHandle,
                 .constant, .reflectDescriptor, .localComposite, .inferred:
                return false
            }
        }
        return false
    }

    static func containsNonComparableLinkType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        if isIdentityComparableLinkType(type, env: env) {
            return false
        }
        return containsLinkPtr(type, env: env, activeTypeParams: activeTypeParams) != nil
    }

    static func validateLinkPtrPointee(
        pointee: LilaType,
        pointerType: LilaType,
        ctx: CheckContext
    ) throws {
        if case .pointer = pointee {
            throw LilaCompileError.pointerError(
                "pointer-to-pointer types ('\(pointerType.descriptionName)') are not permitted"
            )
        }
        if isSynchronizedObjectType(pointee, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') cannot wrap synchronized object '\(pointee.descriptionName)'"
            )
        }
        if let syncHit = containsSyncPtr(pointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') cannot contain synchronized pointer '\(syncHit)'"
            )
        }
        if containsIsolatedObject(pointee, env: ctx.program.env) {
            throw LilaCompileError.isolationError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') cannot contain nested 'isolated object'"
            )
        }
        if !satisfiesNoDeinit(
            pointee,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') requires '\(pointee.descriptionName): NoDeinit'"
            )
        }
    }

    static func containsSyncPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> String? {
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                return kind.isSync ? .stop(current.descriptionName) : .descend([inner])
            case .buffer(let elem), .localComposite(let elem):
                return .descend([elem])
            case .invocation, .threadHandle, .function:
                return .skip
            case .custom, .generic:
                return .descend(nominalLookupChildTypes(current, info: info) { !$0.isSynchronized })
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        }
    }

    static func containsSyncMutPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> String? {
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                if case .sync(isMutable: true) = kind {
                    return .stop(current.descriptionName)
                }
                return .descend([inner])
            case .buffer(let elem), .localComposite(let elem):
                return .descend([elem])
            case .invocation, .threadHandle, .function:
                return .skip
            case .custom, .generic:
                return .descend(nominalLookupChildTypes(current, info: info) { !$0.isSynchronized })
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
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
            guard isLocalCompositeType(type, env: ctx.program.env) else {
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
            try validateTakePointerType(type, ctx: ctx)
            return
        }

        switch type {
        case .pointer(let kind, let pointee):
            try validatePointerTypeKind(type, kind: kind, pointee: pointee, position: position, ctx: ctx)
        case .generic(let baseName, let args):
            try validateGenericPointerType(type, baseName: baseName, args: args, position: position, ctx: ctx)
        case .custom, .localComposite:
            try validateCustomPointerType(type, position: position, ctx: ctx)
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
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            break
        }
    }

    private static func validateTakePointerType(_ type: LilaType, ctx: CheckContext) throws {
        if let (_, optPointee) = isOptionalSinglePtr(type) {
            if case .pointer = optPointee {
                throw LilaCompileError.pointerError(
                    "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                )
            }
            if isSynchronizedObjectType(optPointee, env: ctx.program.env) {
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
                throw LilaCompileError.pointerError(
                    "'take' is not allowed on '\(type.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)')"
                )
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
        if isSynchronizedObjectType(pointee, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync mut ptr \(pointee.descriptionName)'"
            )
        }
        if !kind.isMutable, let offending = containsSyncPtr(pointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
            )
        }
        try validatePointerType(pointee, position: .other(context: "pointee of '\(type.descriptionName)'"), isTake: false, ctx: ctx)
    }

    private static func validatePointerTypeKind(
        _ type: LilaType,
        kind: LilaPointerKind,
        pointee: LilaType,
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        if case .multiple(isMutable: true) = kind {
            guard ctx.callable.allowLinkInCurrentTypeDecl else {
                throw LilaCompileError.pointerError(
                    "'\(type.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') is only permitted inside an 'isolated object'"
                )
            }
            try validateLinkPtrPointee(pointee: pointee, pointerType: type, ctx: ctx)
        }
        if case .sync(isMutable: false) = kind {
            throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported; use 'sync mut ptr'")
        }
        if case .pointer(let innerKind, _) = pointee {
            let allowedNested = kind.isLocal && (innerKind.isSingle || innerKind.isMultiple)
            if !allowedNested {
                throw LilaCompileError.pointerError(
                    "pointer-to-pointer types ('\(type.descriptionName)') are not permitted"
                )
            }
        }
        if kind.isSync {
            if !isSynchronizedObjectType(pointee, env: ctx.program.env) && ctx.callable.activeTypeParams[pointee.descriptionName] == nil {
                throw LilaCompileError.pointerError(
                    "'sync mut ptr' pointee must be a 'synchronized object', found '\(pointee.descriptionName)'"
                )
            }
            try validatePointerType(pointee, position: .syncPointee, isTake: false, ctx: ctx)
            return
        }
        if isSynchronizedObjectType(pointee, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync mut ptr \(pointee.descriptionName)'"
            )
        }
        if kind.isLocal {
            if case .custom(let tpName) = pointee, ctx.callable.localTypeParams.contains(tpName) {
                throw LilaCompileError.pointerError(
                    "cannot apply '\(kind.modifierDescription)' directly to '<local? \(tpName)>' type parameter '\(tpName)'"
                )
            }
            if let offending = containsSyncPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "cannot form '\(kind.modifierDescription)' borrow targeting synchronized type '\(offending)'"
                )
            }
            switch position {
            case .param, .localField, .localGenericArg, .returnTypeWithLifetime, .variable:
                break
            case .field, .returnType, .localPointerPointee, .syncPointee, .other:
                throw LilaCompileError.pointerError(
                    "borrow type '\(type.descriptionName)' is not allowed in \(pointerTypePositionDescription(position))"
                )
            }
        } else if case .single(let isMut) = kind {
            if !isMut, let offending = containsSyncPtr(pointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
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
        }
        let pointeePos: PointerTypePosition = kind.isLocal
            ? .localPointerPointee(context: "pointee of '\(type.descriptionName)'")
            : .other(context: "pointee of '\(type.descriptionName)'")
        try validatePointerType(pointee, position: pointeePos, isTake: false, ctx: ctx)
    }

    private static func pointerTypePositionDescription(_ position: PointerTypePosition) -> String {
        if case .other(let context) = position {
            return context
        }
        return "this position"
    }

    private static func validateSynchronizedTypeNotBareValue(
        _ type: LilaType,
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        guard isSynchronizedObjectType(type, env: ctx.program.env) else { return }
        if case .syncPointee = position {
            // Valid as direct pointee of `sync mut ptr`
            return
        }
        throw LilaCompileError.pointerError(
            "synchronized object '\(type.descriptionName)' cannot be used as a bare value type; use 'sync mut ptr \(type.descriptionName)'"
        )
    }

    private static func validateLocalTypePosition(
        _ type: LilaType,
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        guard containsLocalType(type, ctx: ctx) else { return }
        switch position {
        case .param, .localField, .localGenericArg, .variable, .returnTypeWithLifetime, .localPointerPointee:
            break
        case .field(let owner, let fieldName):
            if containsUnconditionalLocalType(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "non-local field '\(owner).\(fieldName)' cannot contain local type '\(type.descriptionName)'"
                )
            }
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

    private static func validateGenericPointerType(
        _ type: LilaType,
        baseName: String,
        args: [LilaType],
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        try validateSynchronizedTypeNotBareValue(type, position: position, ctx: ctx)
        try validateLocalTypePosition(type, position: position, ctx: ctx)
        let declTypeParams: [LilaTypeParam]? =
            ctx.program.env.lookupStruct(baseName)?.typeParams
            ?? ctx.program.env.lookupUnion(baseName)?.typeParams
            ?? ctx.program.env.lookupObject(baseName)?.typeParams
            ?? ctx.program.env.lookupGenericAlias(baseName)?.typeParams
        for (idx, arg) in args.enumerated() {
            let argPos: PointerTypePosition
            if let params = declTypeParams, idx < params.count, params[idx].allowsLocal {
                argPos = .localGenericArg(container: baseName, param: params[idx].name)
            } else {
                argPos = .other(context: "generic argument")
            }
            try validatePointerType(arg, position: argPos, isTake: false, ctx: ctx)
        }
    }

    private static func validateCustomPointerType(
        _ type: LilaType,
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        try validateSynchronizedTypeNotBareValue(type, position: position, ctx: ctx)
        try validateLocalTypePosition(type, position: position, ctx: ctx)
    }

    static func validateMultiplePtrResourceBoundary(
        pointee: LilaType,
        pointerType: LilaType,
        ctx: CheckContext
    ) throws {
        if isFrozenType(
            pointee,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            return
        }
        let reason = findResourceViolationForMultiplePtr(pointee, ctx: ctx)
            ?? "type '\(pointee.descriptionName)' does not satisfy 'Frozen'"
        throw LilaCompileError.pointerError(
            "type '\(pointee.descriptionName)' cannot be placed behind '\(pointerType.descriptionName)': \(reason)"
        )
    }

    private static func findResourceViolationForMultiplePtr(
        _ type: LilaType,
        ctx: CheckContext
    ) -> String? {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .string, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .bool, .constant:
                return .skip
            case .void, .reflectDescriptor, .localComposite, .associated, .selfType, .inferred:
                return .stop("type '\(current.descriptionName)' does not satisfy 'Frozen'")
            case .function(_, _, let effects, _):
                return effects.isEmpty ? .skip : .stop("effectful function types do not satisfy 'Frozen'")
            case .invocation:
                return .stop("contains non-copyable 'Invocation' type")
            case .threadHandle:
                return .stop("contains non-copyable 'LiThreadHandle' type")
            case .buffer(let elem):
                return .descend([elem])
            case .pointer(let kind, let inner):
                switch kind {
                case .single(isMutable: false), .multiple(isMutable: false):
                    if case .function = inner {
                        return .stop("closure pointers do not satisfy 'Frozen'")
                    }
                    return .descend([inner])
                case .single(isMutable: true):
                    return .stop("contains mutable 'single mut ptr' field of type '\(current.descriptionName)'")
                case .sync:
                    return .stop("contains 'sync mut ptr' field of type '\(current.descriptionName)'")
                case .multiple(isMutable: true), .local:
                    return .stop("contains '\(kind.modifierDescription)' field of type '\(current.descriptionName)'")
                }
            case .custom, .generic:
                if case .custom(let name) = current, case .activeTypeParam = info {
                    if let bound = ctx.callable.activeTypeParams[name] ?? nil,
                       constraintImplies(bound, .named(name: "Frozen", typeArgs: []), env: ctx.program.env) {
                        return .skip
                    }
                    return .stop("type parameter '\(name)' must conform to 'Frozen'")
                }
                if case .generic(let baseName, _) = current,
                   baseName == LilaStdlibNames.array
                    || baseName == LilaStdlibNames.fixedArray
                    || baseName == "Optional"
                    || baseName == "Result"
                    || baseName == LilaStdlibNames.range
                    || baseName == LilaStdlibNames.closedRange {
                    return .descend(nonConstantGenericArgs(of: current))
                }
                switch info {
                case .activeTypeParam, .none:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    switch flags.kind {
                    case .struct:
                        if flags.isLocal { return .stop("contains 'local struct \(flags.name)'") }
                        if flags.hasDeinit { return .stop("struct '\(flags.name)' declares 'deinit'") }
                        return .descend(fieldTypes)
                    case .object:
                        if flags.isSynchronized { return .stop("synchronized object '\(flags.name)' does not satisfy 'Frozen'") }
                        if flags.isLocal { return .stop("contains 'local object \(flags.name)'") }
                        if flags.isIsolated { return .stop("isolated object '\(flags.name)' cannot be placed behind 'multiple const ptr'") }
                        if flags.hasDeinit { return .stop("object '\(flags.name)' declares 'deinit'") }
                        return .descend(fieldTypes)
                    case .union:
                        return .descend(fieldTypes)
                    }
                }
            }
        }
    }

    static func typeHasDeinit(_ type: LilaType, ctx: CheckContext) -> Bool {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(_, let inner):
                return .descend([inner])
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                switch info {
                case .activeTypeParam:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    return flags.hasDeinit ? .stop(true) : .descend(fieldTypes)
                case .none:
                    if case .generic(_, let args) = current {
                        return .descend(args)
                    }
                    return .skip
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .invocation, .threadHandle, .associated, .function,
                 .constant, .reflectDescriptor, .localComposite, .inferred:
                return .skip
            }
        } ?? false
    }

    static func isNonCopyable(_ type: LilaType, ctx: CheckContext) -> Bool {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .invocation, .threadHandle:
                return .stop(true)
            case .pointer(let kind, _):
                switch kind {
                case .single, .local(isMutable: true):
                    return .stop(true)
                case .local(isMutable: false), .multiple, .sync:
                    return .skip
                }
            case .localComposite(let inner):
                return .descend([inner])
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                switch info {
                case .activeTypeParam, .none:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized { return .skip }
                    if flags.isIsolated || flags.hasDeinit { return .stop(true) }
                    return .descend(fieldTypes)
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        } ?? false
    }

    // MARK: - Isolation Type Queries

    static func validateIsolatedFieldType(
        _ type: LilaType,
        objectName: String,
        fieldName: String,
        isIsolatedObject: Bool = false,
        ctx: CheckContext
    ) throws {
        if let offending = containsDisallowedIsolatedFieldPtr(type, allowLink: isIsolatedObject, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "Field '\(objectName).\(fieldName)' cannot be 'isolated' because it reaches '\(offending)'."
            )
        }
    }

    private static func containsDisallowedIsolatedFieldPtr(
        _ type: LilaType,
        allowLink: Bool = false,
        ctx: CheckContext
    ) -> String? {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                if kind.isSync || (kind == .multiple(isMutable: true) && !allowLink) {
                    return .stop(current.descriptionName)
                }
                if case .local = kind {
                    return .skip
                }
                return .descend([inner])
            case .buffer(let elem):
                return .descend([elem])
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return .descend([ret])
            case .custom, .generic:
                let children = nominalLookupChildTypes(current, info: info) { flags in
                    !(flags.kind == .object && flags.isSynchronized)
                }
                return .descend(children)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .constant, .reflectDescriptor,
                 .localComposite, .inferred:
                return .skip
            }
        }
    }

    private static func isPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, _):
                return kind == .multiple(isMutable: false) ? .skip : .stop(false)
            case .invocation, .threadHandle, .localComposite:
                return .stop(false)
            case .buffer(let elem):
                return .descend([elem])
            case .custom, .generic:
                var children: [LilaType] = []
                if case .generic(let baseName, let args) = current,
                   (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
                   let elem = args.first {
                    children.append(elem)
                }
                switch info {
                case .activeTypeParam, .none:
                    // Unresolved generic information cannot account for its arguments
                    // through nominal field types, so descend them directly.
                    if case .generic = current {
                        return .descend(nonConstantGenericArgs(of: current))
                    }
                    return .descend(children)
                case .alias(let aliasT):
                    children.append(aliasT)
                    return .descend(children)
                case .newtype(_, let baseRuntimeType):
                    children.append(baseRuntimeType)
                    return .descend(children)
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized { return .descend(children) }
                    if flags.isIsolated || flags.isLocal { return .stop(false) }
                    children.append(contentsOf: fieldTypes)
                    return .descend(children)
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .associated, .function, .constant, .reflectDescriptor, .inferred:
                return .skip
            }
        } ?? true
    }

    static func isCopyableAndPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        !isNonCopyable(type, ctx: ctx) && isPointerFree(type, ctx: ctx)
    }

}
