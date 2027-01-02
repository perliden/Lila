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
        /// Lexical borrow locks held by a moved `!Copyable` local composite stay
        /// active until the binding's enclosing block exits (no NLL early unlock).
        public let keepOnMove: Bool

        public var roots: [ProvenanceRoot] {
            provenance.allRoots
        }

        public init(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            provenance: TwoComponentProvenance,
            keepOnMove: Bool = false
        ) {
            self.ownerScopeDepth = ownerScopeDepth
            self.ownerVarName = ownerVarName
            self.ownerPath = ownerPath
            self.provenance = provenance
            self.keepOnMove = keepOnMove
        }

        public init(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            roots: [ProvenanceRoot],
            keepOnMove: Bool = false
        ) {
            self.init(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: TwoComponentProvenance(inherited: roots, cursorLocks: []),
                keepOnMove: keepOnMove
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
        case functionTypeParam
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
        case syncConstPtr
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
        /// Persistent shared handle (`multiple const ptr`, `sync (const | mut) ptr`).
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
        /// Moving an Invocation handle transfers its captured borrow locks without
        /// making shared captures exclusive.
        let preservesProvenanceModes: Bool

        init(
            capability: BorrowCapability,
            path: AccessPath?,
            rootKey: VarKey? = nil,
            provenance: TwoComponentProvenance,
            isExclusive: Bool,
            isTemp: Bool,
            takeVar: VarKey?,
            preservesProvenanceModes: Bool = false
        ) {
            self.capability = capability
            self.path = path
            self.rootKey = rootKey
            self.provenance = provenance
            self.isExclusive = isExclusive
            self.isTemp = isTemp
            self.takeVar = takeVar
            self.preservesProvenanceModes = preservesProvenanceModes
        }
    }

    enum ParamAccessMode {
        case view
        case mut
        case localMutableView
        case multipleConstPtr
        case linkPtr
        case syncConstPtr
        case syncMutPtr
        case takeSingleConstPtr
        case takeSingleMutPtr
        case takeOptionalSinglePtr
        case takeValue
        case borrowed
        case byValue

        var borrowCapability: BorrowCapability {
            switch self {
            case .view: return .sharedBorrow(isExplicitLocal: true)
            case .mut, .localMutableView: return .exclusiveBorrow
            case .multipleConstPtr, .syncConstPtr, .syncMutPtr: return .persistentShared(isMutable: false)
            case .linkPtr: return .valueCopy
            case .takeSingleConstPtr, .takeOptionalSinglePtr, .takeValue: return .ownedTransfer(isMutable: false)
            case .takeSingleMutPtr: return .ownedTransfer(isMutable: true)
            case .borrowed: return .sharedBorrow(isExplicitLocal: false)
            case .byValue: return .valueCopy
            }
        }

        var expectedMarker: LilaArgMarker {
            switch self {
            case .mut: return .mut
            case .takeSingleConstPtr, .takeSingleMutPtr, .takeOptionalSinglePtr, .takeValue: return .take
            case .view, .localMutableView, .multipleConstPtr, .linkPtr, .syncConstPtr, .syncMutPtr, .borrowed, .byValue: return .none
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
            case .syncConstPtr: return { .pointer(.sync(isMutable: false), $0) }
            case .syncMutPtr: return { .pointer(.sync(isMutable: true), $0) }
            case .takeSingleConstPtr: return { .pointer(.single(isMutable: false), $0) }
            case .takeSingleMutPtr: return { .pointer(.single(isMutable: true), $0) }
            case .takeOptionalSinglePtr, .takeValue, .localMutableView, .borrowed, .byValue: return { $0 }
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
        let isUnboxedCallable: Bool
        let callableTier: CallableTier
        let hasAmbientCallableEffects: Bool

        init(
            kind: NominalKind,
            name: String,
            isLocal: Bool,
            isIsolated: Bool,
            isSynchronized: Bool,
            hasDeinit: Bool,
            isUnboxedCallable: Bool = false,
            callableTier: CallableTier = .call,
            hasAmbientCallableEffects: Bool = false
        ) {
            self.kind = kind
            self.name = name
            self.isLocal = isLocal
            self.isIsolated = isIsolated
            self.isSynchronized = isSynchronized
            self.hasDeinit = hasDeinit
            self.isUnboxedCallable = isUnboxedCallable
            self.callableTier = callableTier
            self.hasAmbientCallableEffects = hasAmbientCallableEffects
        }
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
                        info = LilaTypeChecker.resolveNominalInfo(
                            current,
                            source: source,
                            activeTypeParams: activeTypeParams,
                            includeFields: includeFields
                        )
                    }
                case .tuple:
                    info = nil
                case .int8, .int16, .int32, .int64,
                     .uint8, .uint16, .uint32, .uint64,
                     .float32, .float64, .string, .bool, .void,
                     .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure,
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

    /// Which side-bearing `LilaType` forms a predicate walker descends into.
    ///
    /// Every `NominalCycleWalker` walker still handles `.pointer` kinds and
    /// `.custom`/`.generic` nominal resolution itself; this policy centralizes the
    /// remaining composite forms whose children were previously skipped ad hoc.
    struct CompositeChildPolicy {
        let descendsFunctionSignatures: Bool
        let descendsInvocationResults: Bool
        let descendsThreadHandleResults: Bool
        let descendsAssociatedBases: Bool
        let descendsLocalComposites: Bool

        /// Structural containment: every embedded type expression participates,
        /// including function signatures, result payloads, associated bases, and
        /// `local ...` wrappers.
        static let full = CompositeChildPolicy(
            descendsFunctionSignatures: true,
            descendsInvocationResults: true,
            descendsThreadHandleResults: true,
            descendsAssociatedBases: true,
            descendsLocalComposites: true
        )

        /// Resource/ownership payloads: result payloads, associated bases, and
        /// `local ...` wrappers participate, while function signatures are treated
        /// as metadata (a function value does not own its parameter/return types).
        static let payload = CompositeChildPolicy(
            descendsFunctionSignatures: false,
            descendsInvocationResults: true,
            descendsThreadHandleResults: true,
            descendsAssociatedBases: true,
            descendsLocalComposites: true
        )

        /// Value shape (copyability/pointer-freeness): only stored value structure
        /// and `local ...` wrappers participate; function signatures and associated
        /// projections do not change the value's own shape.
        static let value = CompositeChildPolicy(
            descendsFunctionSignatures: false,
            descendsInvocationResults: false,
            descendsThreadHandleResults: false,
            descendsAssociatedBases: false,
            descendsLocalComposites: true
        )

        /// Capability walkers classify boundary forms explicitly; only buffer
        /// elements are enumerated through the shared helper.
        static let noBoundary = CompositeChildPolicy(
            descendsFunctionSignatures: false,
            descendsInvocationResults: false,
            descendsThreadHandleResults: false,
            descendsAssociatedBases: false,
            descendsLocalComposites: false
        )
    }

    static func forEachCompositeChild(
        of type: LilaType,
        policy: CompositeChildPolicy,
        _ body: (LilaType) -> Void
    ) {
        switch type {
        case .buffer(let elem), .moveRoot(let elem):
            body(elem)
        case .localComposite(let inner):
            if policy.descendsLocalComposites { body(inner) }
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            guard policy.descendsFunctionSignatures else { return }
            for param in params { body(param.type) }
            body(returnType)
        case .invocation(let returnType, _):
            if policy.descendsInvocationResults { body(returnType) }
        case .threadHandle(let returnType):
            if policy.descendsThreadHandleResults { body(returnType) }
        case .associated(let base, _):
            if policy.descendsAssociatedBases { body(base) }
        case .tuple(let elements):
            for element in elements { body(element) }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .generic, .pointer, .constant,
             .channelHandle, .pipeControlHandle, .pendingHandle, .reflectDescriptor, .inferred:
            break
        }
    }

    static func compositeChildren(
        of type: LilaType,
        policy: CompositeChildPolicy
    ) -> [LilaType] {
        var children: [LilaType] = []
        forEachCompositeChild(of: type, policy: policy) { children.append($0) }
        return children
    }

    private struct NominalDeclDescriptor {
        let kind: NominalKind
        let name: String
        let isLocal: Bool
        let isIsolated: Bool
        let isSynchronized: Bool
        let hasDeinit: Bool
        let isUnboxedCallable: Bool
        let callableTier: CallableTier
        let hasAmbientCallableEffects: Bool
        let typeParams: [LilaTypeParam]
        let fieldTypes: [LilaType]

        init(
            kind: NominalKind,
            name: String,
            isLocal: Bool,
            isIsolated: Bool,
            isSynchronized: Bool,
            hasDeinit: Bool,
            isUnboxedCallable: Bool = false,
            callableTier: CallableTier = .call,
            hasAmbientCallableEffects: Bool = false,
            typeParams: [LilaTypeParam],
            fieldTypes: [LilaType]
        ) {
            self.kind = kind
            self.name = name
            self.isLocal = isLocal
            self.isIsolated = isIsolated
            self.isSynchronized = isSynchronized
            self.hasDeinit = hasDeinit
            self.isUnboxedCallable = isUnboxedCallable
            self.callableTier = callableTier
            self.hasAmbientCallableEffects = hasAmbientCallableEffects
            self.typeParams = typeParams
            self.fieldTypes = fieldTypes
        }
    }

    private struct NominalLookupTables {
        let alias: (String) -> LilaType?
        let newtype: (String) -> (immediate: LilaType, base: LilaType)?
        let object: (String) -> NominalDeclDescriptor?
        let structure: (String) -> NominalDeclDescriptor?
        let union: (String) -> NominalDeclDescriptor?
        let instantiatedObject: (String) -> NominalDeclDescriptor?
        let instantiatedStruct: (String) -> NominalDeclDescriptor?
        let instantiatedUnion: (String) -> NominalDeclDescriptor?
    }

    private static func objectDescriptor(_ obj: CheckedObjectDef) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .object,
            name: obj.name,
            isLocal: obj.isLocal,
            isIsolated: obj.isIsolated,
            isSynchronized: obj.isSynchronized,
            hasDeinit: obj.deinitDecl != nil,
            typeParams: obj.typeParams,
            fieldTypes: obj.fields.map(\.type)
        )
    }

    private static func structDescriptor(_ st: CheckedStructDef) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .struct,
            name: st.name,
            isLocal: st.isLocal,
            isIsolated: false,
            isSynchronized: false,
            hasDeinit: st.deinitBody != nil,
            isUnboxedCallable: st.callableInfo != nil,
            callableTier: st.callableInfo?.tier ?? .call,
            hasAmbientCallableEffects: st.callableInfo?.effects.hasAmbientEffects == true,
            typeParams: st.typeParams,
            fieldTypes: st.fields.map(\.type)
        )
    }

    private static func unionDescriptor(_ u: CheckedUnionDef) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .union,
            name: u.name,
            isLocal: false,
            isIsolated: false,
            isSynchronized: false,
            hasDeinit: false,
            typeParams: u.typeParams,
            fieldTypes: u.variants.flatMap { $0.fields.map(\.type) }
        )
    }

    private static func reflectObjectDescriptor(_ obj: ReflectObjectMeta) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .object,
            name: obj.name,
            isLocal: obj.isLocal,
            isIsolated: obj.isIsolated,
            isSynchronized: obj.isSynchronized,
            hasDeinit: obj.hasDeinit,
            typeParams: obj.typeParams,
            fieldTypes: obj.fields.map(\.type)
        )
    }

    private static func reflectStructDescriptor(_ st: ReflectStructMeta) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .struct,
            name: st.name,
            isLocal: st.isLocal,
            isIsolated: false,
            isSynchronized: false,
            hasDeinit: st.hasDeinit,
            isUnboxedCallable: st.callableInfo != nil,
            callableTier: st.callableInfo?.tier ?? .call,
            hasAmbientCallableEffects: st.callableInfo?.effects.hasAmbientEffects == true,
            typeParams: st.typeParams,
            fieldTypes: st.fields.map(\.type)
        )
    }

    private static func reflectUnionDescriptor(_ u: ReflectUnionMeta) -> NominalDeclDescriptor {
        NominalDeclDescriptor(
            kind: .union,
            name: u.name,
            isLocal: false,
            isIsolated: false,
            isSynchronized: false,
            hasDeinit: false,
            typeParams: u.typeParams,
            fieldTypes: u.variants.flatMap { $0.fields.map(\.type) }
        )
    }

    private static func nominalLookupTables(for source: NominalLookupSource) -> NominalLookupTables {
        switch source {
        case .env(let env):
            return NominalLookupTables(
                alias: { env.lookupTypeAlias($0) },
                newtype: { name in
                    env.lookupNewtype(name).map { ($0.immediateUnderlying, $0.baseRuntimeType) }
                },
                object: { name in env.lookupObject(name).map(objectDescriptor) },
                structure: { name in env.lookupStruct(name).map(structDescriptor) },
                union: { name in env.lookupUnion(name).map(unionDescriptor) },
                instantiatedObject: { name in env.instantiatedObjects[name].map(objectDescriptor) },
                instantiatedStruct: { name in env.instantiatedStructs[name].map(structDescriptor) },
                instantiatedUnion: { name in env.instantiatedUnions[name].map(unionDescriptor) }
            )
        case .reflect(let metadata):
            return NominalLookupTables(
                alias: { metadata.typeAliases[$0] },
                newtype: { name in
                    metadata.newtypes[name].map { ($0.immediateUnderlying, $0.baseRuntimeType) }
                },
                object: { name in metadata.objects[name].map(reflectObjectDescriptor) },
                structure: { name in metadata.structs[name].map(reflectStructDescriptor) },
                union: { name in metadata.unions[name].map(reflectUnionDescriptor) },
                instantiatedObject: { name in metadata.objects[name].map(reflectObjectDescriptor) },
                instantiatedStruct: { name in metadata.structs[name].map(reflectStructDescriptor) },
                instantiatedUnion: { name in metadata.unions[name].map(reflectUnionDescriptor) }
            )
        }
    }

    private static func nominalInfo(
        from decl: NominalDeclDescriptor,
        name: String,
        fieldTypes: [LilaType]
    ) -> ResolvedNominalInfo {
        .nominal(
            flags: NominalTypeFlags(
                kind: decl.kind,
                name: name,
                isLocal: decl.isLocal,
                isIsolated: decl.isIsolated,
                isSynchronized: decl.isSynchronized,
                hasDeinit: decl.hasDeinit,
                isUnboxedCallable: decl.isUnboxedCallable,
                callableTier: decl.callableTier,
                hasAmbientCallableEffects: decl.hasAmbientCallableEffects
            ),
            fieldTypes: fieldTypes
        )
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
        resolveNominalInfo(
            type,
            source: .env(env),
            activeTypeParams: activeTypeParams,
            includeFields: includeFields
        )
    }

    static func resolveNominalInfo(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        includeFields: Bool = true
    ) -> ResolvedNominalInfo? {
        let tables = nominalLookupTables(for: source)
        switch type {
        case .custom(let name):
            if activeTypeParams[name] != nil {
                return .activeTypeParam
            }
            if let aliasT = tables.alias(name) {
                return .alias(aliasT)
            }
            if let nt = tables.newtype(name) {
                return .newtype(immediateUnderlying: nt.immediate, baseRuntimeType: nt.base)
            }
            if let obj = tables.object(name) {
                return nominalInfo(
                    from: obj,
                    name: name,
                    fieldTypes: includeFields ? obj.fieldTypes : []
                )
            }
            if let st = tables.structure(name) {
                return nominalInfo(
                    from: st,
                    name: name,
                    fieldTypes: includeFields ? st.fieldTypes : []
                )
            }
            if let u = tables.union(name) {
                return nominalInfo(
                    from: u,
                    name: name,
                    fieldTypes: includeFields ? u.fieldTypes : []
                )
            }
            return nil

        case .generic(let baseName, let args):
            let selfType = type
            if let obj = tables.object(baseName) {
                let fields = substitutedFieldTypes(
                    obj.fieldTypes,
                    typeParams: obj.typeParams,
                    args: args,
                    selfType: selfType,
                    includeFields: includeFields
                )
                return nominalInfo(from: obj, name: baseName, fieldTypes: fields)
            }
            if let st = tables.structure(baseName) {
                let fields = substitutedFieldTypes(
                    st.fieldTypes,
                    typeParams: st.typeParams,
                    args: args,
                    selfType: selfType,
                    includeFields: includeFields
                )
                return nominalInfo(from: st, name: baseName, fieldTypes: fields)
            }
            if let u = tables.union(baseName) {
                let fields = substitutedFieldTypes(
                    u.fieldTypes,
                    typeParams: u.typeParams,
                    args: args,
                    selfType: selfType,
                    includeFields: includeFields
                )
                return nominalInfo(from: u, name: baseName, fieldTypes: fields)
            }
            let mangled = mangleType(type)
            if let obj = tables.instantiatedObject(mangled) {
                return nominalInfo(
                    from: obj,
                    name: baseName,
                    fieldTypes: includeFields ? obj.fieldTypes : []
                )
            }
            if let st = tables.instantiatedStruct(mangled) {
                return nominalInfo(
                    from: st,
                    name: baseName,
                    fieldTypes: includeFields ? st.fieldTypes : []
                )
            }
            if let u = tables.instantiatedUnion(mangled) {
                return nominalInfo(
                    from: u,
                    name: baseName,
                    fieldTypes: includeFields ? u.fieldTypes : []
                )
            }
            return nil

        case .tuple:
            return nil
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure,
             .invocation, .threadHandle, .constant, .reflectDescriptor,
             .localComposite, .inferred:
            return nil
        }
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
        if resolveNominalFlagsFollowingAliases(type, env: env, unwrapLocalComposite: true)?.isLocal == true {
            return true
        }
        if case .tuple = type {
            return containsLocalType(type, env: env)
        }
        return false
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
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .localComposite:
            return true
        case .pointer(let kind, _):
            if kind.isLocal { return true }
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 1, type: type, ctx: ctx) {
            containsLocalType(
                type,
                source: .env(ctx.program.env),
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            )
        }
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
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .localComposite:
            return true
        case .custom(let name):
            if localTypeParams.contains(name) { return true }
        case .pointer(let kind, _):
            if kind.isLocal { return true }
        default:
            break
        }
        let childPolicy = CompositeChildPolicy.payload
        var walker = NominalCycleWalker(source: source, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let pointee):
                return kind.isLocal ? .stop(true) : .descend([pointee])
            case .localComposite:
                return .stop(true)
            case .tuple(let elements):
                return .descend(elements)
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
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .erasedClosure, .invocation, .threadHandle,
                 .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        } ?? false
    }

    static func containsMutableLocal(
        _ type: LilaType,
        ctx: CheckContext
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .pointer(let kind, _):
            return kind.isLocal && kind.isMutable
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 2, type: type, ctx: ctx) {
            containsMutableLocal(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        }
    }

    static func containsMutableLocal(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .pointer(let kind, _):
            return kind.isLocal && kind.isMutable
        default:
            break
        }
        let childPolicy = CompositeChildPolicy.payload
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, _):
                if kind.isLocal {
                    return kind.isMutable ? .stop(true) : .skip
                }
                return .skip
            case .tuple(let elements):
                return .descend(elements)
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
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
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
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .invocation, .threadHandle:
            return true
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 3, type: type, ctx: ctx) {
            computeHasOwnershipOrDeinit(type, ctx: ctx)
        }
    }

    private static func computeHasOwnershipOrDeinit(_ type: LilaType, ctx: CheckContext) -> Bool {
        let childPolicy = CompositeChildPolicy.value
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
            case .tuple(let elements):
                return .descend(elements)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .associated,
                 .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        } ?? false
    }

    static func isBorrowOnlyMutableLocal(_ type: LilaType, ctx: CheckContext) -> Bool {
        guard containsSyncPtr(type, ctx: ctx) == nil else { return false }
        return containsMutableLocal(type, ctx: ctx) && !hasOwnershipOrDeinit(type, ctx: ctx)
    }

    static func validateLocalTypeParamConstraints(_ typeParams: [LilaTypeParam], env: LilaTypeEnv) throws {
        let escapableExpr = LilaTypespecExpr.named(name: "Escapable", typeArgs: [])
        for tp in typeParams where tp.allowsLocal {
            guard let constraint = tp.constraint else { continue }
            if constraintImplies(constraint, escapableExpr, env: env) {
                throw LilaCompileError.pointerError(
                    "'<local? \(tp.name): \(constraint.descriptionName)>' cannot require '\(constraint.descriptionName)' because it implies 'Escapable'; remove 'local?' and use '<\(tp.name): \(constraint.descriptionName)>' instead"
                )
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
            case .buffer(let elem), .moveRoot(let elem), .localComposite(let elem):
                worklist.append(elem)
            case .tuple(let elements):
                worklist.append(contentsOf: elements)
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
                 .selfType, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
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
        let childPolicy = CompositeChildPolicy.full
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
            case .pointer(_, let pointee):
                return .descend([pointee])
            case .tuple(let elements):
                return .descend(elements)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        } ?? false
    }

    static func containsUnwrappedIsolatedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        let childPolicy = CompositeChildPolicy.full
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
            case .pointer(let kind, let pointee):
                switch kind {
                case .single, .sync, .local:
                    return .skip
                case .multiple:
                    return .descend([pointee])
                }
            case .tuple(let elements):
                return .descend(elements)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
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
        let childPolicy = CompositeChildPolicy.full
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                return kind.isLink ? .stop(current.descriptionName) : .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
            case .custom, .generic:
                let children = nominalLookupChildTypes(current, info: info) { flags in
                    !flags.isSynchronized && !flags.isIsolated
                }
                return .descend(children)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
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
            case .pointer, .generic, .tuple,
                 .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .associated, .function, .erasedClosure, .invocation, .threadHandle,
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
        if let syncHit = containsSyncPtr(pointee, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') cannot contain synchronized pointer '\(syncHit)'"
            )
        }
        if containsIsolatedObject(pointee, env: ctx.program.env) {
            throw LilaCompileError.isolationError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') cannot contain nested 'isolated object'"
            )
        }
        if !satisfiesEscapable(
            pointee,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') requires '\(pointee.descriptionName): Escapable'"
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

    /// Container borrow/iterator APIs gated when the element type contains sync state.
    static let syncGatedContainerBorrowMethods: Set<String> = [
        "at", "atMut", "tryAt", "tryAtMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
        "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut", "iter", "iterMut", "consumeEachView"
    ]

    /// Single storage-only structural containment walker shared by sync-handle
    /// diagnostics, closure capture classification, and synchronized-object checks.
    static func containsSyncWitness(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        matchSyncPointers: Bool = true,
        matchBareSynchronizedObject: Bool = false
    ) -> String? {
        // Sync-pointer containment describes stored/shareable value structure.
        // Invocation/thread-handle result payloads, function signatures, and
        // associated projections are transient metadata: e.g. `single const ptr
        // Invocation<sync (const | mut) ptr T>` and `LiThreadHandle<sync (const | mut) ptr T>` are valid
        // worker transfer types.
        let childPolicy = CompositeChildPolicy.value
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                if kind.isSync {
                    return matchSyncPointers ? .stop(current.descriptionName) : .skip
                }
                return .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
            case .custom, .generic:
                switch info {
                case .activeTypeParam:
                    return .skip
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(_, let baseRuntimeType):
                    return .descend([baseRuntimeType])
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized {
                        return matchBareSynchronizedObject ? .stop(current.descriptionName) : .skip
                    }
                    return .descend(fieldTypes)
                case .none:
                    // Unknown generic nominals keep a conservative argument fallback;
                    // resolved nominals use their substituted stored fields only.
                    if case .generic(_, let args) = current {
                        return .descend(args)
                    }
                    return .skip
                }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        }
    }

    static func containsSyncPtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> String? {
        containsSyncWitness(type, env: env, activeTypeParams: activeTypeParams)
    }

    static func containsSyncPtr(
        _ type: LilaType,
        ctx: CheckContext
    ) -> String? {
        ctx.program.typeQueryMemo.syncPtr(type: type, ctx: ctx) {
            containsSyncPtr(
                type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams
            )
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

    static func optionalNonCopyableEscapablePayload(_ type: LilaType, ctx: CheckContext) -> LilaType? {
        guard case .generic(let baseName, let args) = type,
              baseName == "Optional", args.count == 1 else {
            return nil
        }
        let payload = args[0]
        guard isNonCopyable(payload, ctx: ctx),
              !containsLocalType(payload, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) else {
            return nil
        }
        return payload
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
            try validateTakePointerType(type, position: position, ctx: ctx)
            return
        }

        switch type {
        case .pointer(let kind, let pointee):
            try validatePointerTypeKind(type, kind: kind, pointee: pointee, position: position, ctx: ctx)
        case .generic(let baseName, let args):
            try validateGenericPointerType(type, baseName: baseName, args: args, position: position, ctx: ctx)
        case .custom, .localComposite:
            try validateCustomPointerType(type, position: position, ctx: ctx)
        case .tuple(let elements):
            try validateLocalTypePosition(type, position: position, ctx: ctx)
            var elementPosition = position
            if case .localPointerPointee = position {
                elementPosition = .variable(name: "tuple element")
            }
            for element in elements {
                try validatePointerType(element, position: elementPosition, isTake: false, ctx: ctx)
            }
        case .buffer(let elem):
            try validatePointerType(elem, position: .other(context: "buffer element"), isTake: false, ctx: ctx)
        case .moveRoot(let elem):
            try validatePointerType(elem, position: .other(context: "move root element"), isTake: false, ctx: ctx)
        case .function(let params, let ret, _),
             .erasedClosure(let params, let ret, _):
            for p in params {
                try validatePointerType(p.type, position: .functionTypeParam, isTake: p.isTake, ctx: ctx)
            }
            try validatePointerType(ret, position: .other(context: "function return type"), isTake: false, ctx: ctx)
        case .invocation(let ret, _):
            try validatePointerType(ret, position: .other(context: "invocation return type"), isTake: false, ctx: ctx)
        case .threadHandle(let ret):
            try validatePointerType(ret, position: .other(context: "thread handle return type"), isTake: false, ctx: ctx)
        case .associated(let base, _):
            try validatePointerType(base, position: .other(context: "associated base"), isTake: false, ctx: ctx)
        case .channelHandle, .pipeControlHandle, .pendingHandle, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            break
        }
    }

    private static func validateTakePointerType(_ type: LilaType, position: PointerTypePosition, ctx: CheckContext) throws {
        if case .pointer(let kind, let pointee) = type {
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
                    "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync (const | mut) ptr \(pointee.descriptionName)'"
                )
            }
            if !kind.isMutable, let offending = containsSyncPtr(pointee, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                )
            }
            try validatePointerType(pointee, position: .other(context: "pointee of '\(type.descriptionName)'"), isTake: false, ctx: ctx)
            return
        }
        if isSynchronizedObjectType(type, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "synchronized object '\(type.descriptionName)' cannot be passed via 'take'; use 'sync (const | mut) ptr \(type.descriptionName)'"
            )
        }
        try validatePointerType(type, position: position, isTake: false, ctx: ctx)
        if containsAbstractTypeParam(type, ctx: ctx) || isNonCopyable(type, ctx: ctx) {
            return
        }
        throw LilaCompileError.pointerError(
            "'take' parameter modifier requires a non-copyable or generic type, found copyable type '\(type.descriptionName)'"
        )
    }

    static func containsAbstractTypeParam(_ type: LilaType, ctx: CheckContext) -> Bool {
        if isAbstractType(type, ctx: ctx) { return true }
        return type.anyChild { containsAbstractTypeParam($0, ctx: ctx) }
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
                    "'\(kind.modifierDescription)' pointee must be a 'synchronized object', found '\(pointee.descriptionName)'"
                )
            }
            try validatePointerType(pointee, position: .syncPointee, isTake: false, ctx: ctx)
            return
        }
        if isSynchronizedObjectType(pointee, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "synchronized object '\(pointee.descriptionName)' cannot be wrapped in '\(kind.modifierDescription)'; use 'sync (const | mut) ptr \(pointee.descriptionName)'"
            )
        }
        if kind.isLocal {
            if case .custom(let tpName) = pointee, ctx.callable.localTypeParams.contains(tpName) {
                throw LilaCompileError.pointerError(
                    "cannot apply '\(kind.modifierDescription)' directly to '<local? \(tpName)>' type parameter '\(tpName)'"
                )
            }
            if let offending = containsSyncPtr(type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot form '\(kind.modifierDescription)' borrow targeting synchronized type '\(offending)'"
                )
            }
            switch position {
            case .param, .functionTypeParam, .localField, .localGenericArg, .returnTypeWithLifetime, .variable:
                break
            case .field, .returnType, .localPointerPointee, .syncPointee, .other:
                throw LilaCompileError.pointerError(
                    "borrow type '\(type.descriptionName)' is not allowed in \(pointerTypePositionDescription(position))"
                )
            }
        } else if case .single(let isMut) = kind {
            if !isMut, let offending = containsSyncPtr(pointee, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                )
            }
            if case .param(let callable, let pName) = position {
                throw LilaCompileError.pointerError(
                    "parameter '\(pName)' of '\(callable)' has type '\(type.descriptionName)' and must use 'take'"
                )
            }
            if case .functionTypeParam = position {
                throw LilaCompileError.pointerError(
                    "single-pointer parameter type '\(type.descriptionName)' in a function type or 'Callable' bound must use 'take' (or write 'view \(pointee.descriptionName)' to borrow)"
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
            // Valid as direct pointee of `sync (const | mut) ptr`
            return
        }
        throw LilaCompileError.pointerError(
            "synchronized object '\(type.descriptionName)' cannot be used as a bare value type; use 'sync (const | mut) ptr \(type.descriptionName)'"
        )
    }

    private static func validateLocalTypePosition(
        _ type: LilaType,
        position: PointerTypePosition,
        ctx: CheckContext
    ) throws {
        guard containsLocalType(type, ctx: ctx) else { return }
        switch position {
        case .param, .functionTypeParam, .localField, .localGenericArg, .variable, .returnTypeWithLifetime, .localPointerPointee:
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
                "local type '\(type.descriptionName)' cannot be used as a 'sync (const | mut) ptr' pointee"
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
            case .function(_, _, let effects):
                return !effects.hasAmbientEffects ? .skip : .stop("effectful function types do not satisfy 'Frozen'")
            case .erasedClosure:
                return .stop("erased closure types do not satisfy 'Frozen'")
            case .invocation:
                return .stop("contains non-copyable 'Invocation' type")
            case .threadHandle:
                return .stop("contains non-copyable 'LiThreadHandle' type")
            case .channelHandle:
                return .stop("contains non-copyable channel handle type '\(current.descriptionName)'")
            case .moveRoot:
                return .stop("contains non-copyable move root handle type '\(current.descriptionName)'")
            case .pipeControlHandle, .pendingHandle:
                return .stop("contains pipeline control handle type '\(current.descriptionName)'")
            case .tuple(let elements):
                return .descend(elements)
            case .buffer(let elem):
                return .descend([elem])
            case .pointer(let kind, let inner):
                switch kind {
                case .multiple(isMutable: false):
                    if case .erasedClosure = inner {
                        return .stop("closure pointers do not satisfy 'Frozen'")
                    }
                    return .descend([inner])
                case .single(isMutable: false):
                    return .stop("contains non-copyable 'single const ptr' field of type '\(current.descriptionName)'")
                case .single(isMutable: true):
                    return .stop("contains mutable 'single mut ptr' field of type '\(current.descriptionName)'")
                case .sync:
                    return .stop("contains '\(kind.modifierDescription)' field of type '\(current.descriptionName)'")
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
                if case .generic(let baseName, let args) = current,
                   baseName == LilaStdlibNames.array
                    || baseName == LilaStdlibNames.fixedArray
                    || baseName == "Optional"
                    || baseName == "Result"
                    || baseName == LilaStdlibNames.range
                    || baseName == LilaStdlibNames.closedRange {
                    let elemArgs = args.enumerated().compactMap { idx, arg -> LilaType? in
                        if case .constant = arg { return nil }
                        if baseName == "Result", idx == 0, arg == .void { return nil }
                        return arg
                    }
                    return .descend(elemArgs)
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
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 8, type: type, ctx: ctx) {
            computeTypeHasDeinit(type, ctx: ctx)
        }
    }

    private static func computeTypeHasDeinit(_ type: LilaType, ctx: CheckContext) -> Bool {
        let childPolicy = CompositeChildPolicy.payload
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(_, let inner):
                return .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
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
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        } ?? false
    }

    static func isNonCopyable(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .invocation, .threadHandle:
            return true
        case .pointer(let kind, _):
            switch kind {
            case .single, .local(isMutable: true): return true
            case .local(isMutable: false), .multiple, .sync: return false
            }
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 4, type: type, ctx: ctx) {
            isNonCopyable(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        }
    }

    static func isNonCopyable(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return false
        case .invocation, .threadHandle:
            return true
        case .pointer(let kind, _):
            switch kind {
            case .single, .local(isMutable: true): return true
            case .local(isMutable: false), .multiple, .sync: return false
            }
        default:
            break
        }
        let childPolicy = CompositeChildPolicy.value
        var walker = NominalCycleWalker(env: env, activeTypeParams: activeTypeParams)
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
                    if flags.isIsolated || flags.hasDeinit
                        || (flags.isUnboxedCallable && flags.callableTier != .call) {
                        return .stop(true)
                    }
                    return .descend(fieldTypes)
                }
            case .moveRoot:
                return .skip
            case .tuple(let elements):
                return .descend(elements)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .associated,
                 .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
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
        if let offending = containsDisallowedIsolatedFieldPtr(type, checkLink: false, skipIsolatedObjects: false, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "Field '\(objectName).\(fieldName)' cannot be 'isolated' because it reaches '\(offending)'."
            )
        }
        // An isolated object's internal `link` graph is sealed and permitted in isolated fields;
        // unsealed `link` pointers remain forbidden outside `isolated object`.
        if !isIsolatedObject,
           let linkHit = containsDisallowedIsolatedFieldPtr(type, checkLink: true, skipIsolatedObjects: true, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "Field '\(objectName).\(fieldName)' cannot be 'isolated' because it reaches '\(linkHit)'."
            )
        }
    }

    private static func containsDisallowedIsolatedFieldPtr(
        _ type: LilaType,
        checkLink: Bool,
        skipIsolatedObjects: Bool,
        ctx: CheckContext
    ) -> String? {
        let childPolicy = CompositeChildPolicy.full
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, let inner):
                if !checkLink && kind.isSync {
                    return .stop(current.descriptionName)
                }
                if checkLink && kind == .multiple(isMutable: true) {
                    return .stop(current.descriptionName)
                }
                if case .local = kind {
                    return .skip
                }
                return .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
            case .custom, .generic:
                let children = nominalLookupChildTypes(current, info: info) { flags in
                    let isSyncObj = flags.kind == .object && flags.isSynchronized
                    let isSkippedIso = skipIsolatedObjects && flags.kind == .object && flags.isIsolated
                    return !isSyncObj && !isSkippedIso
                }
                return .descend(children)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .localComposite, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .constant, .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        }
    }

    private static func isPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return true
        case .invocation, .threadHandle, .localComposite:
            return false
        case .pointer(let kind, _):
            return kind == .multiple(isMutable: false)
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 6, type: type, ctx: ctx) {
            computeIsPointerFree(type, ctx: ctx)
        }
    }

    private static func computeIsPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        let childPolicy = CompositeChildPolicy.value
        var walker = NominalCycleWalker(env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .pointer(let kind, _):
                return kind == .multiple(isMutable: false) ? .skip : .stop(false)
            case .erasedClosure, .invocation, .threadHandle, .localComposite:
                return .stop(false)
            case .tuple(let elements):
                return .descend(elements)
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
                 .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .associated, .constant,
                 .reflectDescriptor, .inferred:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            }
        } ?? true
    }

    static func isCopyableAndPointerFree(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred:
            return true
        case .invocation, .threadHandle, .localComposite:
            return false
        default:
            break
        }
        return ctx.program.typeQueryMemo.bool(kind: 7, type: type, ctx: ctx) {
            !isNonCopyable(type, ctx: ctx) && isPointerFree(type, ctx: ctx)
        }
    }

}
