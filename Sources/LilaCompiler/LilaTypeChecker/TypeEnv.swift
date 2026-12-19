import Foundation

// MARK: - Type Checker Symbol Tables

public struct OperatorKey: Equatable, Hashable, Sendable {
    public let op: LilaOperatorSymbol
    public let arity: Int

    public init(op: LilaOperatorSymbol, arity: Int) {
        self.op = op
        self.arity = arity
    }
}

public struct IsolationOrigin: Equatable, Hashable, Sendable {
    public let objectName: String
    public let fieldName: String
    public let pathDescription: String

    public init(objectName: String, fieldName: String, pathDescription: String) {
        self.objectName = objectName
        self.fieldName = fieldName
        self.pathDescription = pathDescription
    }
}

public struct InvocationArgDescriptor: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType
    public let access: String
    public let isMutable: Bool
    public let isTransferred: Bool

    public init(
        name: String,
        type: LilaType,
        access: String,
        isMutable: Bool,
        isTransferred: Bool
    ) {
        self.name = name
        self.type = type
        self.access = access
        self.isMutable = isMutable
        self.isTransferred = isTransferred
    }
}

public struct InvocationDescriptor: Equatable, Hashable, Sendable {
    public let targetCanonicalName: String
    public let targetDisplayName: String
    public let args: [InvocationArgDescriptor]
    public let returnType: LilaType
    public let annotations: LilaAnnotations
    public let effectiveEffects: LilaEffectSet
    public let isPure: Bool
    public let containsLocalAccess: Bool

    public init(
        targetCanonicalName: String,
        targetDisplayName: String,
        args: [InvocationArgDescriptor],
        returnType: LilaType,
        annotations: LilaAnnotations,
        effectiveEffects: LilaEffectSet,
        isPure: Bool,
        containsLocalAccess: Bool
    ) {
        self.targetCanonicalName = targetCanonicalName
        self.targetDisplayName = targetDisplayName
        self.args = args
        self.returnType = returnType
        self.annotations = annotations
        self.effectiveEffects = effectiveEffects
        self.isPure = isPure
        self.containsLocalAccess = containsLocalAccess
    }

    public var fingerprint: String {
        let argStr = args.map {
            "\($0.name):\(LilaTypeChecker.mangleType($0.type)):\($0.access):\($0.isMutable):\($0.isTransferred)"
        }.joined(separator: ",")
        let effStr =
            isPure
            ? "@pure"
            : (effectiveEffects == .none ? "" : "@\(effectiveEffects.names.joined(separator: "+"))")
        return
            "\(targetCanonicalName)(\(argStr))->\(LilaTypeChecker.mangleType(returnType))\(effStr)"
    }
}

public enum InvocationOrigin: Equatable, Hashable, Sendable {
    case unique(InvocationDescriptor)
    case unknown(reason: String)
}

public struct CheckedVarBinding: Equatable, Sendable {
    public let type: LilaType
    public let isMutable: Bool
    /// Origin path for borrowed / local-access bindings (used by `local multiple ptr` today
    /// and positioned for future tied return borrows `-> borrow T` and local `borrow` aliases).
    public let localOrigin: LilaTypeChecker.AccessPath?
    public let localProvenance: LilaTypeChecker.TwoComponentProvenance
    public let isolationOrigin: IsolationOrigin?
    public let invocationOrigin: InvocationOrigin?
    public let containsLocalAccess: Bool
    public let derivedThroughLink: Bool
    public let isAbstractComptimeInvocation: Bool
    public let isTakeParam: Bool

    public init(
        type: LilaType,
        isMutable: Bool,
        localOrigin: LilaTypeChecker.AccessPath? = nil,
        localProvenance: LilaTypeChecker.TwoComponentProvenance = .empty,
        isolationOrigin: IsolationOrigin? = nil,
        invocationOrigin: InvocationOrigin? = nil,
        containsLocalAccess: Bool = false,
        derivedThroughLink: Bool = false,
        isAbstractComptimeInvocation: Bool = false,
        isTakeParam: Bool = false
    ) {
        self.type = type
        self.isMutable = isMutable
        self.localOrigin = localOrigin
        self.localProvenance = localProvenance
        self.isolationOrigin = isolationOrigin
        self.invocationOrigin = invocationOrigin
        self.containsLocalAccess = containsLocalAccess
        self.derivedThroughLink = derivedThroughLink
        self.isAbstractComptimeInvocation = isAbstractComptimeInvocation
        self.isTakeParam = isTakeParam
    }

    public func withInvocationState(
        origin: InvocationOrigin?,
        containsLocal: Bool
    ) -> CheckedVarBinding {
        CheckedVarBinding(
            type: type,
            isMutable: isMutable,
            localOrigin: localOrigin,
            localProvenance: localProvenance,
            isolationOrigin: isolationOrigin,
            invocationOrigin: origin,
            containsLocalAccess: containsLocal,
            derivedThroughLink: derivedThroughLink,
            isAbstractComptimeInvocation: isAbstractComptimeInvocation,
            isTakeParam: isTakeParam
        )
    }

    /// Central factory for callable parameter bindings (immutable by default,
    /// unified borrow/local provenance for `view` and `mut` borrows).
    public static func parameterBinding(
        for param: LilaParam,
        invocationOrigin: InvocationOrigin? = nil,
        containsLocalAccess: Bool? = nil,
        isAbstractComptimeInvocation: Bool = false
    ) -> CheckedVarBinding {
        let hasLocalBorrow = containsLocalAccess ?? (param.type.pointerKind?.borrowKind != nil)
        return CheckedVarBinding(
            type: param.type,
            isMutable: param.isMutable,
            invocationOrigin: invocationOrigin,
            containsLocalAccess: hasLocalBorrow,
            isAbstractComptimeInvocation: isAbstractComptimeInvocation,
            isTakeParam: param.isTake
        )
    }
}

public struct CheckedFunctionSig: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let isComptime: Bool
    public let canonicalName: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let params: [LilaParam]
    public let returnType: LilaType
    public let isSingleExprBody: Bool
    public let isUnannotatedWhereHelper: Bool
    public let rawBody: [LilaStmt]?
    public let rawWhereDecls: [LilaStmt]?
    public let comptimeBody: [LilaStmt]?
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        isComptime: Bool = false,
        canonicalName: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool = false,
        isUnannotatedWhereHelper: Bool = false,
        rawBody: [LilaStmt]? = nil,
        rawWhereDecls: [LilaStmt]? = nil,
        comptimeBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.isComptime = isComptime
        self.canonicalName = canonicalName
        self.callGraphID = callGraphID ?? canonicalName
        self.typeParams = typeParams
        self.params = params
        self.returnType = returnType
        self.isSingleExprBody = isSingleExprBody
        self.isUnannotatedWhereHelper = isUnannotatedWhereHelper
        self.rawBody = rawBody
        self.rawWhereDecls = rawWhereDecls
        self.comptimeBody = comptimeBody
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedStructDef: Equatable, Sendable {
    public let isLocal: Bool
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let fields: [LilaStructField]
    public let deinitBody: [LilaStmt]?
    public let definingScopeDepth: Int
    public let isIsolatedWhereType: Bool

    public init(
        isLocal: Bool = false,
        name: String,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0,
        isIsolatedWhereType: Bool = false
    ) {
        self.isLocal = isLocal
        self.name = name
        self.typeParams = typeParams
        self.conformances = conformances
        self.fields = fields
        self.deinitBody = deinitBody
        self.definingScopeDepth = definingScopeDepth
        self.isIsolatedWhereType = isIsolatedWhereType
    }
}

public struct CheckedUnionDef: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let name: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let variants: [LilaUnionVariant]
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let definingScopeDepth: Int
    public let isBuiltIn: Bool
    public let isIsolatedWhereType: Bool

    public init(
        annotations: LilaAnnotations = .empty,
        name: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        associatedTypes: [String: LilaType] = [:],
        variants: [LilaUnionVariant],
        methods: [String: LilaObjectMethod] = [:],
        operators: [OperatorKey: LilaOperatorDecl] = [:],
        rawMethods: [LilaObjectMethod] = [],
        rawOperators: [LilaOperatorDecl] = [],
        definingScopeDepth: Int = 0,
        isBuiltIn: Bool = false,
        isIsolatedWhereType: Bool = false
    ) {
        self.annotations = annotations
        self.name = name
        self.callGraphID = callGraphID ?? name
        self.typeParams = typeParams
        self.conformances = conformances
        self.associatedTypes = associatedTypes
        self.variants = variants
        self.methods = methods
        self.operators = operators
        self.rawMethods = rawMethods
        self.rawOperators = rawOperators
        self.definingScopeDepth = definingScopeDepth
        self.isBuiltIn = isBuiltIn
        self.isIsolatedWhereType = isIsolatedWhereType
    }
}

public struct CheckedObjectDef: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let isLocal: Bool
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public let name: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let fields: [LilaObjectField]
    public let initializer: LilaObjectInit?
    public let deinitDecl: LilaObjectDeinit?
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let whereDecls: [LilaStmt]
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        isLocal: Bool = false,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        name: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        associatedTypes: [String: LilaType] = [:],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [String: LilaObjectMethod],
        operators: [OperatorKey: LilaOperatorDecl] = [:],
        rawMethods: [LilaObjectMethod] = [],
        rawOperators: [LilaOperatorDecl] = [],
        whereDecls: [LilaStmt] = [],
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.isLocal = isLocal
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.name = name
        self.callGraphID = callGraphID ?? name
        self.typeParams = typeParams
        self.conformances = conformances
        self.associatedTypes = associatedTypes
        self.fields = fields
        self.initializer = initializer
        self.deinitDecl = deinitDecl
        self.methods = methods
        self.operators = operators
        self.rawMethods = rawMethods
        self.rawOperators = rawOperators
        self.whereDecls = whereDecls
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct SyncCallGraphTracker: Equatable, Sendable {
    public var syncContextNodes: Set<String> = []
    public var directViolations: [String: String] = [:]
    public var edges: [String: Set<String>] = [:]
    public var displayNames: [String: String] = [:]

    public init() {}

    public mutating func registerSyncContextNode(_ key: String, displayName: String) {
        syncContextNodes.insert(key)
        if displayNames[key] == nil {
            displayNames[key] = displayName
        }
    }

    public mutating func setDisplayName(_ displayName: String, for key: String) {
        if displayNames[key] == nil {
            displayNames[key] = displayName
        }
    }

    public mutating func recordDirectViolation(from callerKey: String?, reason: String) {
        guard let callerKey else { return }
        if directViolations[callerKey] == nil {
            directViolations[callerKey] = reason
        }
    }

    public mutating func recordEdge(from callerKey: String?, to calleeKey: String) {
        guard let callerKey else { return }
        edges[callerKey, default: []].insert(calleeKey)
    }
}

public struct CheckedNewtypeDef: Equatable, Sendable {
    public let name: String
    public let immediateUnderlying: LilaType
    public let baseRuntimeType: LilaType
    public let conformances: [LilaTypespecRef]

    public init(
        name: String,
        immediateUnderlying: LilaType,
        baseRuntimeType: LilaType,
        conformances: [LilaTypespecRef] = []
    ) {
        self.name = name
        self.immediateUnderlying = immediateUnderlying
        self.baseRuntimeType = baseRuntimeType
        self.conformances = conformances
    }
}

public struct CheckedTypespecDef: Equatable, Sendable {
    public let name: String
    public let isBuiltIn: Bool
    public let isSealed: Bool
    public let typeParams: [LilaTypeParam]
    public let permittedTypes: Set<String>?
    public let body: LilaTypespecExpr?

    public init(
        name: String,
        isBuiltIn: Bool = false,
        isSealed: Bool = false,
        typeParams: [LilaTypeParam] = [],
        permittedTypes: Set<String>? = nil,
        body: LilaTypespecExpr? = nil
    ) {
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isSealed = isSealed
        self.typeParams = typeParams
        self.permittedTypes = permittedTypes
        self.body = body
    }
}

/// A resolved generic alias: `alias PairOf<T> = Pair<T, T>`. The target is already resolved
/// and refers to the alias parameters as `.custom(name)`.
public struct CheckedGenericAlias: Equatable, Sendable {
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let target: LilaType
}

public struct CheckedGenericFunctionAlias: Equatable, Sendable {
    public let name: String
    public let canonicalName: String
    public let aliasTypeParams: [LilaTypeParam]
    public let targetFunction: CheckedFunctionSig
    public let targetTypeArgs: [LilaType]
}

extension LilaTypeParam {
    /// Marker used in `activeTypeParams` for compile-time parameters; its single type argument
    /// is the declared type of the parameter.
    static let comptimeMarker = "#comptime"

    /// Entry stored in `CheckContext.activeTypeParams` for this parameter.
    var activeEntry: LilaTypespecExpr? {
        if let t = comptimeType { return .named(name: Self.comptimeMarker, typeArgs: [t]) }
        return constraint
    }
}

public struct LilaTypeScope: Equatable, Sendable {
    public var variables: [String: CheckedVarBinding] = [:]
    public var functions: [String: CheckedFunctionSig] = [:]
    public var functionAliases: [String: CheckedFunctionSig] = [:]
    public var structs: [String: CheckedStructDef] = [:]
    public var unions: [String: CheckedUnionDef] = [:]
    public var objects: [String: CheckedObjectDef] = [:]
    public var newtypes: [String: CheckedNewtypeDef] = [:]
    public var typeAliases: [String: LilaType] = [:]
    public var typespecs: [String: CheckedTypespecDef] = [:]
    public var typespecAliases: [String: String] = [:]
    public var genericAliases: [String: CheckedGenericAlias] = [:]
    public var genericFunctionAliases: [String: CheckedGenericFunctionAlias] = [:]

    public init() {}

    func hasDeclarationNamed(_ name: String) -> Bool {
        functions[name] != nil || functionAliases[name] != nil || structs[name] != nil
            || unions[name] != nil || objects[name] != nil || newtypes[name] != nil
            || typeAliases[name] != nil || typespecs[name] != nil || typespecAliases[name] != nil
            || genericAliases[name] != nil || genericFunctionAliases[name] != nil
    }
}

/// Persistent type-checking environment supporting nested lexical scopes,
/// built-in sealed typespecs, monomorphized instantiations, and REPL state.
public struct LilaTypeEnv: Equatable, Sendable {
    public static let builtInTypespecs: [String: CheckedTypespecDef] = [
        "SignedInt": CheckedTypespecDef(
            name: "SignedInt",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["Int16", "Int32", "Int64"],
            body: nil
        ),
        "UnsignedInt": CheckedTypespecDef(
            name: "UnsignedInt",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["UInt16", "UInt32", "UInt64"],
            body: nil
        ),
        "Integer": CheckedTypespecDef(
            name: "Integer",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: .union(
                .named(name: "SignedInt", typeArgs: []), .named(name: "UnsignedInt", typeArgs: []))
        ),
        "FloatingPoint": CheckedTypespecDef(
            name: "FloatingPoint",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["Float32", "Float64"],
            body: nil
        ),
        "Number": CheckedTypespecDef(
            name: "Number",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: .union(
                .named(name: "Integer", typeArgs: []), .named(name: "FloatingPoint", typeArgs: []))
        ),
        "Equatable": CheckedTypespecDef(
            name: "Equatable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .operatorReq(
                    annotations: LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: false),
                    op: .equal,
                    params: [
                        LilaParam(name: "a", type: .selfType),
                        LilaParam(name: "b", type: .selfType),
                    ],
                    returnType: .bool
                ),
                .operatorReq(
                    annotations: LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: false),
                    op: .notEqual,
                    params: [
                        LilaParam(name: "a", type: .selfType),
                        LilaParam(name: "b", type: .selfType),
                    ],
                    returnType: .bool
                ),
            ])
        ),
        "Comparable": CheckedTypespecDef(
            name: "Comparable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .method(
                    annotations: LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: false),
                    isMutating: false,
                    name: "compare",
                    params: [LilaParam(name: "other", type: .selfType)],
                    returnType: .int64
                )
            ])
        ),
        "Hashable": CheckedTypespecDef(
            name: "Hashable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .method(
                    annotations: LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: false),
                    isMutating: false,
                    name: "hash",
                    params: [],
                    returnType: .uint64
                )
            ])
        ),
        "NoDeinit": CheckedTypespecDef(
            name: "NoDeinit",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: nil
        ),
        "Frozen": CheckedTypespecDef(
            name: "Frozen",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: nil
        ),
    ]

    /// Lexical scopes from outermost to innermost; index 0 (built-ins) is never popped.
    public var scopes: [LilaTypeScope]
    public var nextUniqueID: Int
    public var instantiatedStructs: [String: CheckedStructDef] = [:]
    public var instantiatedUnions: [String: CheckedUnionDef] = [:]
    public var instantiatedObjects: [String: CheckedObjectDef] = [:]
    /// Cached lowered declarations of monomorphized structs/unions/objects (reused by `comptime` across REPL turns).
    public var cachedMonoDecls: [String: LilaStmt] = [:]
    public var persistedNewtypes: [String: CheckedNewtypeDef] = [:]
    public var instantiatedFunctions: [String: CheckedFunctionSig] = [:]
    /// Functions referenced by compile-time function arguments, keyed by canonical name, so that
    /// monomorphization can find them even after scopes have been truncated.
    public var comptimeFunctions: [String: CheckedFunctionSig] = [:]
    /// Specialized `takes comptime` invocation descriptors keyed by specialized function canonical name -> [paramName: desc].
    public var specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:]
    /// Specialized caller allowed side effects keyed by specialized function canonical name.
    public var specializedCallerEffects: [String: LilaEffectSet] = [:]
    /// Specialized caller purity flag keyed by specialized function canonical name.
    public var specializedCallerIsPure: [String: Bool] = [:]
    /// Static invocation descriptors referenced directly in `reflect.*` calls inside `comptime` blocks.
    public var comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    public var moduleTree: LilaModuleTree? = nil
    public var symbolIndex: ProgramSymbolIndex? = nil
    public var stdlibCanonicalNames: Set<String> = []
    public var cachedComptimeDecls: [LilaStmt] = []
    public var syncCallGraph = SyncCallGraphTracker()
    public var objectWhereScopes: [String: LilaTypeScope] = [:]

    public init() {
        var rootScope = LilaTypeScope()
        let pureAnn = LilaAnnotations(sideEffects: nil, isPure: true)
        rootScope.unions["Result"] = Self.makeBuiltInResultUnion(annotations: pureAnn)
        rootScope.unions["Optional"] = Self.makeBuiltInOptionalUnion(annotations: pureAnn)
        rootScope.unions["ReflectPointerAccess"] = Self.makeBuiltInReflectPointerAccessUnion(
            annotations: pureAnn)
        rootScope.unions["ReflectSideEffect"] = Self.makeBuiltInReflectSideEffectUnion(
            annotations: pureAnn)
        self.scopes = [rootScope]
        self.nextUniqueID = 1
    }

    private static func makeBuiltInResultUnion(annotations: LilaAnnotations) -> CheckedUnionDef {
        let localPureEToT = LilaType.pointer(
            .local(isMutable: false),
            .function(
                params: [.custom("E")], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let optTType = LilaType.generic(name: "Optional", args: [.custom("T")])
        let optEType = LilaType.generic(name: "Optional", args: [.custom("E")])

        let resultMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "isOk",
                params: [], returnType: .bool,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(true))]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(false))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "isErr",
                params: [], returnType: .bool,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(false))]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(true))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "unwrapOr",
                params: [LilaParam(name: "fallback", type: .custom("T"))], returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.wildcard]),
                                body: [.returnStmt(.variable("fallback"))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false,
                name: "unwrapOrElse",
                params: [LilaParam(name: "f", type: localPureEToT)], returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.identifier("e")]),
                                body: [
                                    .returnStmt(
                                        .call(name: "f", args: [LilaCallArg(expr: .variable("e"))]))
                                ]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "expect",
                params: [LilaParam(name: "message", type: .string)], returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.wildcard]),
                                body: [
                                    .expr(
                                        .call(
                                            name: "__trap",
                                            args: [LilaCallArg(expr: .variable("message"))]))
                                ]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "ok",
                params: [], returnType: optTType,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.identifier("v")]),
                                body: [
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("T")],
                                            variant: "Some",
                                            args: [LilaCallArg(expr: .variable("v"))]))
                                ]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.wildcard]),
                                body: [
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("T")],
                                            variant: "None", args: nil))
                                ]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "err",
                params: [], returnType: optEType,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Ok", subpatterns: [.wildcard]),
                                body: [
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("E")],
                                            variant: "None", args: nil))
                                ]),
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Err", subpatterns: [.identifier("e")]),
                                body: [
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("E")],
                                            variant: "Some",
                                            args: [LilaCallArg(expr: .variable("e"))]))
                                ]),
                        ])
                ]
            ),
        ]
        return CheckedUnionDef(
            annotations: annotations,
            name: "Result",
            typeParams: [
                LilaTypeParam(name: "T", allowsLocal: true),
                LilaTypeParam(name: "E", allowsLocal: true),
            ],
            conformances: [],
            variants: [
                LilaUnionVariant(
                    name: "Ok", fields: [LilaStructField(name: "value", type: .custom("T"))]),
                LilaUnionVariant(
                    name: "Err", fields: [LilaStructField(name: "error", type: .custom("E"))]),
            ],
            methods: Dictionary(uniqueKeysWithValues: resultMethodsList.map { ($0.name, $0) }),
            rawMethods: resultMethodsList,
            definingScopeDepth: 0,
            isBuiltIn: true
        )
    }

    private static func makeBuiltInOptionalUnion(annotations: LilaAnnotations) -> CheckedUnionDef {
        let localPureVoidToT = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let localPureTToBool = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [.custom("T")], returnType: .bool, effects: .none, isPure: true)
        )
        let optTType = LilaType.generic(name: "Optional", args: [.custom("T")])

        let optionalMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "isSome",
                params: [], returnType: .bool,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(true))]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [.returnStmt(.boolean(false))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "isNone",
                params: [], returnType: .bool,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.wildcard]),
                                body: [.returnStmt(.boolean(false))]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [.returnStmt(.boolean(true))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "unwrapOr",
                params: [LilaParam(name: "fallback", type: .custom("T"))], returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [.returnStmt(.variable("fallback"))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false,
                name: "unwrapOrElse",
                params: [LilaParam(name: "fallbackFn", type: localPureVoidToT)],
                returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [.returnStmt(.call(name: "fallbackFn", args: []))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "expect",
                params: [LilaParam(name: "message", type: .string)], returnType: .custom("T"),
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.identifier("v")]),
                                body: [.returnStmt(.variable("v"))]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [
                                    .expr(
                                        .call(
                                            name: "__trap",
                                            args: [LilaCallArg(expr: .variable("message"))]))
                                ]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "orElse",
                params: [LilaParam(name: "alt", type: optTType)], returnType: optTType,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.wildcard]),
                                body: [.returnStmt(.selfRef)]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [.returnStmt(.variable("alt"))]),
                        ])
                ]
            ),
            LilaObjectMethod(
                annotations: annotations, visibility: .public, isMutating: false, name: "filter",
                params: [LilaParam(name: "pred", type: localPureTToBool)], returnType: optTType,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.identifier("v")]),
                                body: [
                                    .letDecl(
                                        name: "$__keep",
                                        type: .bool,
                                        value: .call(name: "pred", args: [LilaCallArg(expr: .variable("v"))])),
                                    .ifElse(
                                        cond: .variable("$__keep"),
                                        thenBranch: [.returnStmt(.selfRef)], elseBranch: nil),
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("T")],
                                            variant: "None", args: nil)),
                                ]),
                            LilaMatchArm(
                                pattern: .variant(typeName: nil, name: "None", subpatterns: []),
                                body: [
                                    .returnStmt(
                                        .qualifiedVariant(
                                            typeName: "Optional", typeArgs: [.custom("T")],
                                            variant: "None", args: nil))
                                ]),
                        ])
                ]
            ),
        ]
        return CheckedUnionDef(
            annotations: annotations,
            name: "Optional",
            typeParams: [
                LilaTypeParam(name: "T", allowsLocal: true)
            ],
            conformances: [],
            variants: [
                LilaUnionVariant(
                    name: "Some", fields: [LilaStructField(name: "value", type: .custom("T"))]),
                LilaUnionVariant(name: "None", fields: []),
            ],
            methods: Dictionary(uniqueKeysWithValues: optionalMethodsList.map { ($0.name, $0) }),
            rawMethods: optionalMethodsList,
            definingScopeDepth: 0,
            isBuiltIn: true
        )
    }

    private static func makeBuiltInReflectPointerAccessUnion(annotations: LilaAnnotations)
        -> CheckedUnionDef
    {
        return CheckedUnionDef(
            annotations: annotations,
            name: "ReflectPointerAccess",
            typeParams: [],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Single", fields: []),
                LilaUnionVariant(name: "Multiple", fields: []),
                LilaUnionVariant(name: "Sync", fields: []),
                LilaUnionVariant(name: "Isolated", fields: []),
                LilaUnionVariant(name: "Local", fields: []),
                LilaUnionVariant(name: "NotAPointer", fields: []),
            ],
            methods: [:],
            definingScopeDepth: 0,
            isBuiltIn: true
        )
    }

    private static func makeBuiltInReflectSideEffectUnion(annotations: LilaAnnotations)
        -> CheckedUnionDef
    {
        return CheckedUnionDef(
            annotations: annotations,
            name: "ReflectSideEffect",
            typeParams: [],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Pure", fields: []),
                LilaUnionVariant(name: "NoneEffect", fields: []),
                LilaUnionVariant(name: "Outside", fields: []),
                LilaUnionVariant(name: "IO", fields: []),
                LilaUnionVariant(name: "IOConsole", fields: []),
                LilaUnionVariant(name: "IOFileSystem", fields: []),
                LilaUnionVariant(name: "IONetwork", fields: []),
                LilaUnionVariant(name: "Environment", fields: []),
                LilaUnionVariant(name: "Time", fields: []),
                LilaUnionVariant(name: "Random", fields: []),
                LilaUnionVariant(name: "Globals", fields: []),
                LilaUnionVariant(name: "GlobalsRead", fields: []),
                LilaUnionVariant(name: "GlobalsWrite", fields: []),
            ],
            methods: [:],
            definingScopeDepth: 0,
            isBuiltIn: true
        )
    }

    mutating func pushScope() {
        scopes.append(LilaTypeScope())
    }

    mutating func popScope() {
        if scopes.count > 1 {
            scopes.removeLast()
        }
    }

    mutating func freshCanonicalName(for name: String) -> String {
        let id = nextUniqueID
        nextUniqueID += 1
        return "\(name)#\(id)"
    }

    var currentDepth: Int {
        scopes.count - 1
    }

    func lookupVariable(_ name: String) -> CheckedVarBinding? {
        for scope in scopes.reversed() {
            if let v = scope.variables[name] { return v }
        }
        return nil
    }

    func lookupVariableWithDepth(_ name: String) -> (binding: CheckedVarBinding, depth: Int)? {
        for idx in stride(from: scopes.count - 1, through: 0, by: -1) {
            if let v = scopes[idx].variables[name] {
                return (v, idx)
            }
        }
        return nil
    }

    func lookupFunctionOrAlias(_ name: String) -> CheckedFunctionSig? {
        for scope in scopes.reversed() {
            if let fn = scope.functions[name] { return fn }
            if let alias = scope.functionAliases[name] { return alias }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupGenericAlias(_ name: String) -> CheckedGenericAlias? {
        for scope in scopes.reversed() {
            if let ga = scope.genericAliases[name] { return ga }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupGenericFunctionAlias(_ name: String) -> CheckedGenericFunctionAlias? {
        for scope in scopes.reversed() {
            if let gfa = scope.genericFunctionAliases[name] { return gfa }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    /// Finds a function by canonical name (or source name at its declaration).
    func lookupFunctionByCanonical(_ name: String) -> CheckedFunctionSig? {
        if let f = instantiatedFunctions[name] { return f }
        if let f = comptimeFunctions[name] { return f }
        for scope in scopes.reversed() {
            if let f = scope.functions[name] { return f }
            if let f = scope.functionAliases[name] { return f }
        }
        for scope in scopes.reversed() {
            for key in scope.functions.keys.sorted() {
                if let f = scope.functions[key], f.canonicalName == name {
                    return f
                }
            }
        }
        return nil
    }

    /// Looks up a function that a bare name refers to in generic-argument position
    /// (nil when the name denotes a type, typespec, or nothing).
    func lookupFunctionForConstant(_ name: String) -> CheckedFunctionSig? {
        for scope in scopes.reversed() {
            if let fn = scope.functions[name] { return fn }
            if let fn = scope.functionAliases[name] { return fn }
            if scope.hasDeclarationNamed(name) || scope.variables[name] != nil { return nil }
        }
        return nil
    }

    /// Resolves one generic argument: a type, a compile-time constant, or a bare function name.
    func resolveGenericArg(
        _ type: LilaType,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        allowInternalBuffer: Bool = false
    ) throws -> LilaType {
        var provider = CommittedScopeLookup(env: self)
        let options = TypeResolutionOptions(
            typeParamNames: Set(activeTypeParams.keys),
            allowSelf: true,
            allowUnappliedGeneric: false,
            allowInternalBuffer: allowInternalBuffer
        )
        return try LilaTypeResolver.resolveGenericArg(type, options: options, lookup: &provider)
    }

    /// Substitutes `args` for the alias parameters and returns the aliased type.
    static func expandGenericAlias(_ alias: CheckedGenericAlias, args: [LilaType]) throws
        -> LilaType
    {
        guard args.count == alias.typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: alias.name, expected: alias.typeParams.count, actual: args.count)
        }
        var map: [String: LilaType] = [:]
        for (tp, arg) in zip(alias.typeParams, args) {
            try validateGenericAliasArg(arg, for: tp)
            map[tp.name] = arg
        }
        return LilaTypeChecker.substituteTypeRaw(alias.target, map: map, selfType: nil)
    }

    private static func validateGenericAliasArg(_ arg: LilaType, for tp: LilaTypeParam) throws {
        switch tp.kind {
        case .type:
            if case .constant = arg {
                throw LilaCompileError.invalidComptimeArgument(
                    param: tp.name, expected: "a type", actual: arg.descriptionName)
            }
        case .comptimeValue(let declared):
            try validateComptimeValueAliasArg(arg, param: tp.name, declared: declared)
        case .comptimeFunction(let declared):
            if case .constant(.function) = arg { return }
            if case .custom = arg { return }
            throw LilaCompileError.invalidComptimeArgument(
                param: tp.name, expected: "a function of type \(declared.descriptionName)",
                actual: arg.descriptionName)
        }
    }

    private static func validateComptimeValueAliasArg(
        _ arg: LilaType,
        param: String,
        declared: LilaType
    ) throws {
        func mismatch() -> LilaCompileError {
            LilaCompileError.invalidComptimeArgument(
                param: param,
                expected: "a compile-time \(declared.descriptionName) value",
                actual: arg.descriptionName)
        }
        if case .constant(.int(let v)) = arg {
            guard LilaTypeChecker.integerConstant(v, fitsIn: declared) else { throw mismatch() }
            return
        }
        if case .constant(.bool) = arg {
            guard declared == .bool else { throw mismatch() }
            return
        }
        if case .constant(.string) = arg {
            guard declared == .string else { throw mismatch() }
            return
        }
        if case .custom = arg { return }
        throw mismatch()
    }

    private func objectWhereOwner(for canonicalName: String) -> String? {
        guard let r = canonicalName.range(of: ".where.") else { return nil }
        return String(canonicalName[..<r.lowerBound])
    }

    /// Innermost-first lexical lookup for `table`, stopping at any declaration that shadows `name`.
    private func lookupInScopes<T>(
        _ name: String,
        _ table: KeyPath<LilaTypeScope, [String: T]>
    ) -> T? {
        for scope in scopes.reversed() {
            if let value = scope[keyPath: table][name] { return value }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    /// Lexical lookup, then fall back to the owning object's `where` scope for `*.where.*` canonical names.
    private func lookupInScopesOrObjectWhere<T>(
        _ name: String,
        _ table: KeyPath<LilaTypeScope, [String: T]>
    ) -> T? {
        for scope in scopes.reversed() {
            if let value = scope[keyPath: table][name] { return value }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        if let owner = objectWhereOwner(for: name),
           let whereScope = objectWhereScopes[owner],
           let value = whereScope[keyPath: table][name] {
            return value
        }
        return nil
    }

    func lookupStruct(_ name: String) -> CheckedStructDef? {
        if let mono = instantiatedStructs[name] { return mono }
        return lookupInScopesOrObjectWhere(name, \.structs)
    }

    func lookupUnion(_ name: String) -> CheckedUnionDef? {
        if let mono = instantiatedUnions[name] { return mono }
        return lookupInScopesOrObjectWhere(name, \.unions)
    }

    func lookupVariants(named variantName: String) -> [(
        union: CheckedUnionDef, variant: LilaUnionVariant
    )] {
        var results: [(union: CheckedUnionDef, variant: LilaUnionVariant)] = []
        // Scopes are visited innermost-first; names declared in an inner scope shadow outer variants.
        // Sorted union names keep candidate order deterministic.
        var shadowed = Set<String>()
        for idx in stride(from: scopes.count - 1, through: 0, by: -1) {
            let scope = scopes[idx]
            for uName in scope.unions.keys.sorted() where !shadowed.contains(uName) {
                if idx == 0 && moduleTree != nil && uName.contains(".") {
                    continue
                }
                if let uDef = scope.unions[uName],
                    let v = uDef.variants.first(where: { $0.name == variantName })
                {
                    results.append((uDef, v))
                }
            }
            shadowed.formUnion(scope.unions.keys)
            shadowed.formUnion(scope.structs.keys)
            shadowed.formUnion(scope.objects.keys)
            shadowed.formUnion(scope.newtypes.keys)
            shadowed.formUnion(scope.typeAliases.keys)
            shadowed.formUnion(scope.typespecs.keys)
            shadowed.formUnion(scope.typespecAliases.keys)
            shadowed.formUnion(scope.genericAliases.keys)
            shadowed.formUnion(scope.functions.keys)
            shadowed.formUnion(scope.functionAliases.keys)
        }
        return results
    }

    func lookupObject(_ name: String) -> CheckedObjectDef? {
        if let mono = instantiatedObjects[name] { return mono }
        return lookupInScopesOrObjectWhere(name, \.objects)
    }

    func lookupNewtype(_ name: String) -> CheckedNewtypeDef? {
        if let persisted = persistedNewtypes[name] { return persisted }
        return lookupInScopes(name, \.newtypes)
    }

    func lookupTypeAlias(_ name: String) -> LilaType? {
        return lookupInScopesOrObjectWhere(name, \.typeAliases)
    }

    func lookupTypespec(_ name: String) -> CheckedTypespecDef? {
        for scope in scopes.reversed() {
            if let resolvedName = scope.typespecAliases[name] {
                return lookupTypespec(resolvedName)
            }
            if let ts = scope.typespecs[name] { return ts }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return Self.builtInTypespecs[name]
    }

    func resolveTypespecName(_ name: String) -> String? {
        for scope in scopes.reversed() {
            if let resolvedName = scope.typespecAliases[name] {
                return resolvedName
            }
            if scope.typespecs[name] != nil {
                return name
            }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        if Self.builtInTypespecs[name] != nil {
            return name
        }
        return nil
    }

    func hasFunctionInAnyOuterScope(_ name: String) -> Bool {
        guard scopes.count > 1 else { return false }
        for scope in scopes.dropLast().reversed() {
            if scope.functions[name] != nil || scope.functionAliases[name] != nil {
                return true
            }
        }
        return false
    }

    /// Resolves type aliases to their canonical nominal type, rejecting typespecs used as value types.
    func resolveType(
        _ type: LilaType,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        allowInternalBuffer: Bool = false,
        assocNames: Set<String> = [],
        boundAssociatedTypes: [String: LilaType] = [:]
    ) throws -> LilaType {
        var provider = CommittedScopeLookup(env: self)
        let options = TypeResolutionOptions(
            typeParamNames: Set(activeTypeParams.keys),
            assocNames: assocNames,
            boundAssociatedTypes: boundAssociatedTypes,
            allowSelf: true,
            allowUnappliedGeneric: false,
            allowInternalBuffer: allowInternalBuffer
        )
        return try LilaTypeResolver.resolve(type, options: options, lookup: &provider)
    }

    /// Erases a resolved nominal type (newtypes and monomorphized generic instances) down to its runtime representation.
    func eraseToRuntimeType(_ type: LilaType) -> LilaType {
        switch type {
        case .custom(let name):
            if let nt = lookupNewtype(name) {
                return eraseToRuntimeType(nt.baseRuntimeType)
            }
            return type
        case .generic:
            return .custom(LilaTypeChecker.mangleType(type))
        case .buffer(let elem):
            return .buffer(eraseToRuntimeType(elem))
        case .pointer(let kind, let pointee):
            return .pointer(kind, eraseToRuntimeType(pointee))
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: eraseToRuntimeType(returnType), effects: effects, isPure: isPure)
        case .threadHandle(let returnType):
            return .threadHandle(returnType: eraseToRuntimeType(returnType))
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
            .float32, .float64, .string, .bool, .void, .selfType,
            .associated, .function, .constant, .reflectDescriptor, .localComposite, .inferred:
            return type
        }
    }

    /// Returns `true` if `candidate` is a newtype whose underlying chain contains `ancestor`.
    func isNewtypeDescendant(_ candidate: LilaType, of ancestor: LilaType) -> Bool {
        var current = candidate
        var visited = Set<String>()
        while case .custom(let name) = current, let nt = lookupNewtype(name) {
            if visited.contains(name) { break }
            visited.insert(name)
            if nt.immediateUnderlying == ancestor {
                return true
            }
            current = nt.immediateUnderlying
        }
        return false
    }

    /// Returns the immediate underlying type when `type` is a nominal `newtype`, or `nil` otherwise.
    func immediateNewtypeUnderlying(_ type: LilaType) -> LilaType? {
        guard case .custom(let name) = type, let nt = lookupNewtype(name) else {
            return nil
        }
        return nt.immediateUnderlying
    }

    /// Returns `true` when `actual` and `expected` differ and one is a `newtype`
    /// whose immediate underlying type is compatible with the other.
    /// Unrelated newtypes and multi-step nested newtype chains return `false`.
    func isImmediateNewtypeConversion(from actual: LilaType, to expected: LilaType) -> Bool {
        guard actual != expected else { return false }
        if case .custom(let targetName) = expected,
            let nt = lookupNewtype(targetName),
            LilaTypeChecker.isTypeAssignable(actual, to: nt.immediateUnderlying)
        {
            return true
        }
        if case .custom(let sourceName) = actual,
            let nt = lookupNewtype(sourceName),
            LilaTypeChecker.isTypeAssignable(nt.immediateUnderlying, to: expected)
        {
            return true
        }
        return false
    }
}
