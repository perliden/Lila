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
    public let localProvenance: [LilaTypeChecker.ProvenanceRoot]
    public let isolationOrigin: IsolationOrigin?
    public let invocationOrigin: InvocationOrigin?
    public let containsLocalAccess: Bool
    public let isAbstractComptimeInvocation: Bool
    public let isTakeParam: Bool

    public init(
        type: LilaType,
        isMutable: Bool,
        localOrigin: LilaTypeChecker.AccessPath? = nil,
        localProvenance: [LilaTypeChecker.ProvenanceRoot] = [],
        isolationOrigin: IsolationOrigin? = nil,
        invocationOrigin: InvocationOrigin? = nil,
        containsLocalAccess: Bool = false,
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

    public init(
        isLocal: Bool = false,
        name: String,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.isLocal = isLocal
        self.name = name
        self.typeParams = typeParams
        self.conformances = conformances
        self.fields = fields
        self.deinitBody = deinitBody
        self.definingScopeDepth = definingScopeDepth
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
        isBuiltIn: Bool = false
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
                    op: .equal,
                    params: [
                        LilaParam(name: "a", type: .selfType),
                        LilaParam(name: "b", type: .selfType),
                    ],
                    returnType: .bool
                ),
                .operatorReq(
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
    /// Static invocation descriptors referenced directly in `reflect.*` calls inside `comptime` blocks.
    public var comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    public var moduleTree: LilaModuleTree? = nil
    public var stdlibCanonicalNames: Set<String> = []
    public var cachedComptimeDecls: [LilaStmt] = []
    public var syncCallGraph = SyncCallGraphTracker()
    public var objectWhereScopes: [String: LilaTypeScope] = [:]

    static let emptyPlaceholder = LilaTypeEnv(emptyPlaceholder: ())

    private init(emptyPlaceholder: ()) {
        self.scopes = []
        self.nextUniqueID = 0
    }

    public init() {
        var rootScope = LilaTypeScope()
        let pureAnn = LilaAnnotations(sideEffects: nil, isPure: true)
        let localPureVoidToT = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let localPureEToT = LilaType.pointer(
            .local(isMutable: false),
            .function(
                params: [.custom("E")], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let localPureTToBool = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [.custom("T")], returnType: .bool, effects: .none, isPure: true)
        )
        let optTType = LilaType.generic(name: "Optional", args: [.custom("T")])
        let optEType = LilaType.generic(name: "Optional", args: [.custom("E")])

        let resultMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isOk",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isErr",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOr",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOrElse",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "expect",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "ok",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "err",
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
        rootScope.unions["Result"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "Result",
            typeParams: [
                LilaTypeParam(name: "T"),
                LilaTypeParam(name: "E"),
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

        let optionalMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isSome",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isNone",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOr",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOrElse",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "expect",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "orElse",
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
                annotations: pureAnn, visibility: .public, isMutating: false, name: "filter",
                params: [LilaParam(name: "pred", type: localPureTToBool)], returnType: optTType,
                body: [
                    .matchStmt(
                        subject: .selfRef,
                        arms: [
                            LilaMatchArm(
                                pattern: .variant(
                                    typeName: nil, name: "Some", subpatterns: [.identifier("v")]),
                                body: [
                                    .ifElse(
                                        cond: .call(
                                            name: "pred", args: [LilaCallArg(expr: .variable("v"))]),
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
        rootScope.unions["Optional"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "Optional",
            typeParams: [
                LilaTypeParam(name: "T")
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
        rootScope.unions["ReflectPointerAccess"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "ReflectPointerAccess",
            typeParams: [],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Single", fields: []),
                LilaUnionVariant(name: "Multiple", fields: []),
                LilaUnionVariant(name: "Sync", fields: []),
                LilaUnionVariant(name: "Local", fields: []),
                LilaUnionVariant(name: "NotAPointer", fields: []),
                LilaUnionVariant(name: "Isolated", fields: []),
            ],
            methods: [:],
            definingScopeDepth: 0,
            isBuiltIn: true
        )
        self.scopes = [rootScope]
        self.nextUniqueID = 1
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
            if let f = scope.functions.values.first(where: { $0.canonicalName == name }) {
                return f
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
        allowImplicitArray: Bool = false,
        allowInternalBuffer: Bool = false
    ) throws -> LilaType {
        if case .custom(let name) = type, activeTypeParams[name] == nil,
            let fn = lookupFunctionForConstant(name)
        {
            guard fn.typeParams.isEmpty else {
                throw LilaCompileError.invalidComptimeArgument(
                    param: name,
                    expected: "a non-generic function",
                    actual: "generic function '\(name)'"
                )
            }
            return .constant(.function(fn.canonicalName))
        }
        return try resolveType(
            type, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray,
            allowInternalBuffer: allowInternalBuffer)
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
        for (i, tp) in alias.typeParams.enumerated() {
            switch tp.kind {
            case .type:
                if case .constant = args[i] {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name, expected: "a type", actual: args[i].descriptionName)
                }
            case .comptimeValue(let declared):
                switch args[i] {
                case .constant(.int(let v)):
                    guard LilaTypeChecker.integerConstant(v, fitsIn: declared) else {
                        throw LilaCompileError.invalidComptimeArgument(
                            param: tp.name,
                            expected: "a compile-time \(declared.descriptionName) value",
                            actual: args[i].descriptionName)
                    }
                case .constant(.bool):
                    guard declared == .bool else {
                        throw LilaCompileError.invalidComptimeArgument(
                            param: tp.name,
                            expected: "a compile-time \(declared.descriptionName) value",
                            actual: args[i].descriptionName)
                    }
                case .constant(.string):
                    guard declared == .string else {
                        throw LilaCompileError.invalidComptimeArgument(
                            param: tp.name,
                            expected: "a compile-time \(declared.descriptionName) value",
                            actual: args[i].descriptionName)
                    }
                case .custom: break
                default:
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name,
                        expected: "a compile-time \(declared.descriptionName) value",
                        actual: args[i].descriptionName)
                }
            case .comptimeFunction(let declared):
                switch args[i] {
                case .constant(.function), .custom: break
                default:
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name, expected: "a function of type \(declared.descriptionName)",
                        actual: args[i].descriptionName)
                }
            }
            map[tp.name] = args[i]
        }
        return LilaTypeChecker.substituteTypeRaw(alias.target, map: map, selfType: nil)
    }

    func lookupStruct(_ name: String) -> CheckedStructDef? {
        if let mono = instantiatedStructs[name] { return mono }
        for scope in scopes.reversed() {
            if let s = scope.structs[name] { return s }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupUnion(_ name: String) -> CheckedUnionDef? {
        if let mono = instantiatedUnions[name] { return mono }
        for scope in scopes.reversed() {
            if let u = scope.unions[name] { return u }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupVariants(named variantName: String) -> [(
        union: CheckedUnionDef, variant: LilaUnionVariant
    )] {
        var results: [(union: CheckedUnionDef, variant: LilaUnionVariant)] = []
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
            for k in scope.unions.keys { shadowed.insert(k) }
            for k in scope.structs.keys { shadowed.insert(k) }
            for k in scope.objects.keys { shadowed.insert(k) }
            for k in scope.newtypes.keys { shadowed.insert(k) }
            for k in scope.typeAliases.keys { shadowed.insert(k) }
            for k in scope.typespecs.keys { shadowed.insert(k) }
            for k in scope.typespecAliases.keys { shadowed.insert(k) }
            for k in scope.genericAliases.keys { shadowed.insert(k) }
            for k in scope.functions.keys { shadowed.insert(k) }
            for k in scope.functionAliases.keys { shadowed.insert(k) }
        }
        return results
    }

    func lookupObject(_ name: String) -> CheckedObjectDef? {
        if let mono = instantiatedObjects[name] { return mono }
        for scope in scopes.reversed() {
            if let o = scope.objects[name] { return o }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupNewtype(_ name: String) -> CheckedNewtypeDef? {
        if let persisted = persistedNewtypes[name] { return persisted }
        for scope in scopes.reversed() {
            if let n = scope.newtypes[name] { return n }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupTypeAlias(_ name: String) -> LilaType? {
        for scope in scopes.reversed() {
            if let t = scope.typeAliases[name] { return t }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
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
        allowImplicitArray: Bool = false,
        allowInternalBuffer: Bool = false
    ) throws -> LilaType {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64,
            .string, .bool, .void, .selfType:
            return type
        case .constant:
            return type
        case .buffer(let elem):
            guard allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
            }
            return .buffer(
                try resolveType(
                    elem, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                ))
        case .pointer(let kind, let pointee):
            return .pointer(
                kind,
                try resolveType(
                    pointee, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                ))
        case .localComposite(let inner):
            let resolvedInner = try resolveType(
                inner, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray,
                allowInternalBuffer: allowInternalBuffer)
            switch resolvedInner {
            case .selfType:
                return .localComposite(.selfType)
            case .custom(let name):
                let isLocal =
                    instantiatedObjects[name]?.isLocal == true
                    || instantiatedStructs[name]?.isLocal == true
                    || lookupObject(name)?.isLocal == true
                    || lookupStruct(name)?.isLocal == true
                guard isLocal else {
                    throw LilaCompileError.pointerError(
                        "'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }
                return resolvedInner
            case .generic(let baseName, _):
                let mangled = LilaTypeChecker.mangleType(resolvedInner)
                let isLocal =
                    instantiatedObjects[mangled]?.isLocal == true
                    || instantiatedStructs[mangled]?.isLocal == true
                    || lookupObject(baseName)?.isLocal == true
                    || lookupStruct(baseName)?.isLocal == true
                guard isLocal else {
                    throw LilaCompileError.pointerError(
                        "'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }
                return resolvedInner
            default:
                throw LilaCompileError.pointerError(
                    "'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                )
            }
        case .custom(let name):
            if activeTypeParams.keys.contains(name) {
                return .custom(name)
            }
            for scope in scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: ga.typeParams.count, actual: 0)
                }
                if let resolvedAlias = scope.typeAliases[name] {
                    return resolvedAlias
                }
                if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                    throw LilaCompileError.typespecUsedAsConcreteType(name)
                }
                if scope.newtypes[name] != nil {
                    return .custom(name)
                }
                if let st = scope.structs[name] {
                    if !st.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: st.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if let obj = scope.objects[name] {
                    if !obj.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: obj.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if let u = scope.unions[name] {
                    if !u.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: u.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if scope.functions[name] != nil || scope.functionAliases[name] != nil
                    || scope.variables[name] != nil
                {
                    throw LilaCompileError.undefinedType(name)
                }
            }
            if Self.builtInTypespecs[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            throw LilaCompileError.undefinedType(name)
        case .generic(let name, let args):
            let resolvedArgs = try args.map {
                try resolveGenericArg(
                    $0, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray,
                    allowInternalBuffer: allowInternalBuffer)
            }
            if name == "__Buffer" {
                guard allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                }
                guard resolvedArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: "__Buffer", expected: 1, actual: resolvedArgs.count)
                }
                if resolvedArgs[0] == .void {
                    throw LilaCompileError.voidVariable("__Buffer element")
                }
                return .buffer(resolvedArgs[0])
            }
            for scope in scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    return try Self.expandGenericAlias(ga, args: resolvedArgs)
                }
                if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                    throw LilaCompileError.typespecUsedAsConcreteType(name)
                }
                if scope.structs[name] != nil || scope.objects[name] != nil
                    || scope.unions[name] != nil
                {
                    return .generic(name: name, args: resolvedArgs)
                }
                if scope.typeAliases[name] != nil || scope.newtypes[name] != nil {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: 0, actual: args.count)
                }
                if scope.hasDeclarationNamed(name) {
                    throw LilaCompileError.undefinedType(name)
                }
            }
            if Self.builtInTypespecs[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            throw LilaCompileError.undefinedType(name)
        case .associated(let base, let member):
            return .associated(
                base: try resolveType(
                    base, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                ),
                member: member
            )
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map {
                    try resolveType(
                        $0, activeTypeParams: activeTypeParams,
                        allowImplicitArray: allowImplicitArray,
                        allowInternalBuffer: allowInternalBuffer)
                },
                returnType: try resolveType(
                    returnType, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                ),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: try resolveType(
                    returnType, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                ),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(
                returnType: try resolveType(
                    returnType, activeTypeParams: activeTypeParams,
                    allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer
                )
            )
        case .reflectDescriptor, .inferred:
            return type
        }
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
        default:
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
