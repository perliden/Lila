// GenericMethods.swift
//
// Tier 1 generic instance methods on objects and unions: call-site type
// inference, concrete method specialization, and lowered declaration injection.

import Foundation

extension LilaTypeChecker {
    enum GenericMethodOwnerKind {
        case object(CheckedObjectDef)
        case union(CheckedUnionDef)
    }

    struct GenericMethodCallPreparation {
        let method: LilaObjectMethod
        let abstractTypeArgs: [LilaType]?
        let preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]?
        let preCheckedProvenances: [TwoComponentProvenance]?
    }

    static func specializedGenericMethodName(methodName: String, typeArgs: [LilaType]) -> String {
        "\(methodName)__mono<\(typeArgs.map(\.mangledName).joined(separator: ","))>"
    }

    /// Infers/resolves a generic method's type arguments and either specializes
    /// the method immediately (concrete target + concrete arguments) or returns a
    /// substituted template for symbolic `.genericMethodCall` emission in an
    /// enclosing generic body.
    static func prepareGenericMethodCall(
        method: LilaObjectMethod,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ownerType: LilaType,
        owner: GenericMethodOwnerKind,
        explicitTypeArgs: [LilaType]?,
        ctx: inout CheckContext
    ) throws -> GenericMethodCallPreparation {
        let displayOwner = ownerType.descriptionName
        let displayName = "\(displayOwner).\(methodName)"
        let pseudoSig = CheckedFunctionSig(
            annotations: method.annotations,
            canonicalName: displayName,
            typeParams: method.typeParams,
            params: method.params,
            returnType: method.returnType
        )
        let slots = try resolveCallArguments(
            args: args,
            params: method.params,
            callableName: displayName,
            ctx: ctx
        )
        let explicitSlots = slots.filter { $0.sourceArgIndex != nil }

        var bindings: [String: LilaType] = [:]
        var sourcePreChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil
        var sourceProvenances: [TwoComponentProvenance]? = nil
        if let explicit = explicitTypeArgs {
            guard explicit.count <= method.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: displayName,
                    expected: method.typeParams.count,
                    actual: explicit.count
                )
            }
            for (tp, arg) in zip(method.typeParams.prefix(explicit.count), explicit) {
                bindings[tp.name] = arg
            }
        }
        let needsInference = explicitTypeArgs == nil
            || (explicitTypeArgs?.count ?? 0) < method.typeParams.count
        if needsInference {
            let (inferred, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
                targetName: displayName,
                typeParams: method.typeParams,
                explicitTypeArgs: nil,
                paramTypes: explicitSlots.map { $0.param.type },
                argExprs: explicitSlots.map { $0.arg.expr },
                returnPattern: method.returnType,
                expectedReturnType: expectedType,
                initialBindings: bindings,
                ctx: &ctx
            )
            bindings = inferred
            var preSource: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] =
                Array(repeating: nil, count: args.count)
            var provSource: [TwoComponentProvenance] =
                Array(repeating: .empty, count: args.count)
            for (pos, slot) in explicitSlots.enumerated() {
                guard let src = slot.sourceArgIndex, src >= 0, src < args.count else { continue }
                preSource[src] = preChecked[pos]
                provSource[src] = invMeta[pos].provenance
            }
            sourcePreChecked = preSource
            sourceProvenances = provSource
        }

        let typeArgs: [LilaType] = try method.typeParams.map { tp in
            if let bound = bindings[tp.name] {
                return bound
            }
            if tp.isComptime {
                throw LilaCompileError.comptimeArgumentRequired(param: tp.name, target: displayName)
            }
            throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: displayName)
        }
        try validateGenericTypeArguments(sig: pseudoSig, typeArgs: typeArgs, selfType: ownerType, ctx: &ctx)

        let map = withComptimeValueTypes(bindings, typeParams: method.typeParams)
        let subParams: [LilaParam] = try method.params.map { p in
            LilaParam(
                name: p.name,
                type: try substituteType(p.type, map: map, selfType: ownerType, ctx: ctx),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: try p.defaultValue.map {
                    try substituteExpr($0, map: map, selfType: ownerType, ctx: ctx)
                },
                isGenericTake: p.isTake && (containsAnyTypeParam(p.type, Set(bindings.keys)) || isAbstractType(p.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(method.returnType, map: map, selfType: ownerType, ctx: ctx)

        let abstractContext = !isConcreteType(ownerType, ctx: ctx)
            || !typeArgs.allSatisfy { isConcreteType($0, ctx: ctx) }
        if abstractContext {
            let template = LilaObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                receiverKind: method.receiverKind,
                name: methodName,
                params: subParams,
                returnType: subRet,
                isSingleExprBody: method.isSingleExprBody,
                body: method.body,
                whereDecls: method.whereDecls,
                docComment: method.docComment,
                isStatic: false,
                isStaticConstant: false,
                typeParams: []
            )
            return GenericMethodCallPreparation(
                method: template,
                abstractTypeArgs: typeArgs,
                preCheckedArgs: sourcePreChecked,
                preCheckedProvenances: sourceProvenances
            )
        }

        let specName = specializedGenericMethodName(methodName: methodName, typeArgs: typeArgs)
        let semantic = LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            receiverKind: method.receiverKind,
            name: specName,
            params: subParams,
            returnType: subRet,
            isSingleExprBody: method.isSingleExprBody,
            body: method.body,
            whereDecls: method.whereDecls,
            docComment: method.docComment,
            isStatic: false,
            isStaticConstant: false,
            typeParams: []
        )
        let specialized = try ensureGenericMethodSpecialized(
            originalMethodName: methodName,
            templateMethod: method,
            semanticMethod: semantic,
            ownerType: ownerType,
            owner: owner,
            bindings: map,
            ctx: &ctx
        )
        let ownerCallGraphID: String
        switch owner {
        case .object(let def): ownerCallGraphID = def.callGraphID
        case .union(let def): ownerCallGraphID = def.callGraphID
        }
        try verifySpecializedGenericMethodExplicitContracts(
            specializedMethod: specialized,
            originalMethodName: methodName,
            methodTypeParamCount: method.typeParams.count,
            ownerType: ownerType,
            ownerCallGraphID: ownerCallGraphID,
            ctx: ctx
        )
        return GenericMethodCallPreparation(
            method: specialized,
            abstractTypeArgs: nil,
            preCheckedArgs: sourcePreChecked,
            preCheckedProvenances: sourceProvenances
        )
    }

    private static func ensureGenericMethodSpecialized(
        originalMethodName: String,
        templateMethod: LilaObjectMethod,
        semanticMethod: LilaObjectMethod,
        ownerType: LilaType,
        owner: GenericMethodOwnerKind,
        bindings: [String: LilaType],
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod {
        let ownerName: String
        let ownerCallGraphID: String
        let definingScopeDepth: Int
        switch owner {
        case .object(let def):
            ownerName = def.name
            ownerCallGraphID = def.callGraphID
            definingScopeDepth = def.definingScopeDepth
        case .union(let def):
            ownerName = def.name
            ownerCallGraphID = def.callGraphID
            definingScopeDepth = def.definingScopeDepth
        }
        let specName = semanticMethod.name
        let methodKey = "method:\(ownerCallGraphID).\(specName)"
        let activeKey = "gmethod:\(methodKey)"
        if let cached = ctx.program.genericMethodSemanticCache[methodKey] {
            return cached
        }
        // Register semantic metadata before checking the body so recursive calls
        // (including polymorphic recursion until the depth guard trips) terminate.
        ctx.program.genericMethodSemanticCache[methodKey] = semanticMethod
        if ctx.program.genericMethodLoweredByOwner[ownerName]?[specName] != nil {
            return semanticMethod
        }
        if ctx.program.activeMonoKeys.contains(activeKey) {
            return semanticMethod
        }
        let display = "\(ownerType.descriptionName).\(originalMethodName)"
        guard ctx.program.activeMonoKeys.count < 32 else {
            throw LilaCompileError.genericRecursionLimitExceeded(display)
        }
        let baseOwnerName: String
        var ownerArgs: [LilaType] = []
        if case .generic(let base, let args) = ownerType {
            baseOwnerName = base
            ownerArgs = args
        } else {
            baseOwnerName = ownerName
        }
        ctx.program.activeMonoKeys.append(activeKey)
        defer { ctx.program.activeMonoKeys.removeLast() }
        let lowered = try checkGenericMethodSpecializationBody(
            originalMethodName: originalMethodName,
            templateMethod: templateMethod,
            semanticMethod: semanticMethod,
            ownerType: ownerType,
            owner: owner,
            ownerName: ownerName,
            ownerCallGraphID: ownerCallGraphID,
            baseOwnerName: baseOwnerName,
            ownerArgs: ownerArgs,
            definingScopeDepth: definingScopeDepth,
            methodKey: methodKey,
            bindings: bindings,
            ctx: &ctx
        )
        ctx.program.genericMethodLoweredByOwner[ownerName, default: [:]][specName] = lowered
        stampSpecializedMethodIntoOwnerDeclarations(lowered, ownerName: ownerName, ctx: &ctx)
        if case .generic = ownerType {
            stampSpecializedMethodIntoInstantiatedOwner(
                lowered,
                ownerType: ownerType,
                ctx: &ctx
            )
        }
        return semanticMethod
    }

    private static func checkGenericMethodSpecializationBody(
        originalMethodName: String,
        templateMethod: LilaObjectMethod,
        semanticMethod: LilaObjectMethod,
        ownerType: LilaType,
        owner: GenericMethodOwnerKind,
        ownerName: String,
        ownerCallGraphID: String,
        baseOwnerName: String,
        ownerArgs: [LilaType],
        definingScopeDepth: Int,
        methodKey: String,
        bindings: [String: LilaType],
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod {
        let rawBody = try templateMethod.body.map {
            try substituteStmt($0, map: bindings, selfType: ownerType, ctx: ctx)
        }
        let rawWhere = try templateMethod.whereDecls.map {
            try substituteStmt($0, map: bindings, selfType: ownerType, ctx: ctx)
        }
        let oldPrefix = "\(ownerName).\(originalMethodName).where"
        let newPrefix = "\(ownerName).\(semanticMethod.name).where"
        var subBody = rewriteWherePrefix(in: rawBody, from: oldPrefix, to: newPrefix)
        var subWhere = rewriteWherePrefix(in: rawWhere, from: oldPrefix, to: newPrefix)
        let localNominalNames = collectLocalNominalNames(in: subBody + subWhere)
        if !localNominalNames.isEmpty {
            var renamer = LocalNominalRenamer(
                prefix: "\(ownerName).\(semanticMethod.name)",
                localNames: localNominalNames
            )
            subBody = try renamer.rewriteStmts(subBody)
            subWhere = try renamer.rewriteStmts(subWhere)
        }

        let methodDisplay = "\(ownerType.descriptionName).\(originalMethodName)"
        let isDeferred = containsComptimeControlFlow(subBody) || containsComptimeControlFlow(subWhere)
        let whereOwners: [String]
        let associatedTypes: [String: LilaType]
        let ownerAnnotations: LilaAnnotations
        let ownerIsPure: Bool
        let ownerDefault: LilaEffectSet
        let isObject: Bool
        let isObjectSynchronized: Bool
        let isObjectIsolated: Bool
        let isUnionIsolatedWhereType: Bool
        let ownerConformances: [LilaTypespecRef]
        switch owner {
        case .object(let def):
            var owners = [baseOwnerName]
            owners.append(contentsOf: collectObjectWhereOwners(in: ownerArgs).filter { $0 != baseOwnerName })
            whereOwners = owners
            associatedTypes = def.associatedTypes
            ownerAnnotations = def.annotations
            ownerIsPure = def.annotations.isPure
            ownerDefault = def.annotations.effectiveEffects(
                default: def.isSynchronized ? .contained : .unannotatedDefault
            )
            isObject = true
            isObjectSynchronized = def.isSynchronized
            isObjectIsolated = def.isIsolated
            isUnionIsolatedWhereType = false
            ownerConformances = def.conformances
        case .union(let def):
            whereOwners = collectObjectWhereOwners(in: ownerArgs)
            associatedTypes = def.associatedTypes
            ownerAnnotations = def.annotations
            ownerIsPure = def.annotations.isPure
            ownerDefault = def.annotations.effectiveEffects(default: .unannotatedDefault)
            isObject = false
            isObjectSynchronized = false
            isObjectIsolated = false
            isUnionIsolatedWhereType = def.isIsolatedWhereType
            ownerConformances = def.conformances
        }

        if !isObject, containsSyncPtr(ownerType, ctx: ctx) != nil {
            let sources = effectiveLifetimeSources(
                explicit: semanticMethod.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: false,
                returnType: semanticMethod.returnType,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            )
            if sources?.contains(where: { $0.paramName == "self" }) == true {
                throw LilaCompileError.pointerError(
                    "union method '\(ownerType.descriptionName).\(originalMethodName)' with sync-bearing union cannot declare or derive '@lifetime(self)'"
                )
            }
        }

        let isComptimeOnlyMono = containsComptimeOnlyType(ownerType)
        let linkBearingContainer = {
            if isObject {
                return ctx.program.env.stdlibCanonicalNames.contains(baseOwnerName)
                    && ownerArgs.contains {
                        containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
                    }
            }
            return (isUnionIsolatedWhereType
                || ctx.program.env.stdlibCanonicalNames.contains(baseOwnerName)
                || baseOwnerName == "Optional"
                || baseOwnerName == "Result")
                && ownerArgs.contains {
                    containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
                }
        }()

        return try withScopedWhereOwners(
            owners: whereOwners,
            definingScopeDepth: definingScopeDepth,
            ctx: &ctx
        ) { ctx in
            try ctx.withMonomorphizedBody { ctx in
                ctx.bindTypeParams([], clearExisting: true)
                ctx.callable.associatedTypes = associatedTypes
                ctx.callable.isInComptimeContext = isComptimeOnlyMono
                ctx.callable.enclosingLocalSelfContext = false
                ctx.callable.structDeinitFields = []
                ctx.callable.structDeinitFieldScopeDepth = nil
                ctx.callable.strictness = ctx.program.declStrictness[baseOwnerName] ?? ctx.program.entryStrictness
                ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[baseOwnerName] ?? .empty)
                    .union(ownerAnnotations.allowedWarnings)
                if ctx.program.env.stdlibCanonicalNames.contains(baseOwnerName) {
                    ctx.callable.isInsideStdlib = true
                }
                if baseOwnerName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                    ctx.callable.isInsideStdThreadsModule = true
                }
                if baseOwnerName.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                    ctx.callable.isInsideStdParallelPipeModule = true
                }
                if LilaStdlibNames.isDirectStdParallelSymbol(baseOwnerName) {
                    ctx.callable.isInsideStdParallelModule = true
                }
                let isolated = isObject ? (isObjectIsolated || linkBearingContainer)
                    : (isUnionIsolatedWhereType || linkBearingContainer)
                ctx.callable.isInsideIsolatedObject = isolated
                ctx.callable.allowLinkInCurrentTypeDecl = isolated

                return try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> LilaObjectMethod in
                    ctx.callable.key = methodKey
                    ctx.callable.isInsideSyncContext = isObjectSynchronized
                    ctx.callable.syncObjectName = isObjectSynchronized ? ownerName : nil
                    if isObjectSynchronized {
                        try validateSynchronizedMethodNoBorrows(
                            objectName: ownerType.descriptionName,
                            method: semanticMethod,
                            ctx: ctx
                        )
                    }
                    ctx.callable.returnType = semanticMethod.returnType
                    ctx.callable.objectType = ownerName
                    ctx.callable.selfType = ownerType
                    if isObject {
                        ctx.callable.selfMode = semanticMethod.isConsuming
                            ? .consuming
                            : (semanticMethod.isMutating ? .mutating : .readOnly)
                    } else {
                        ctx.callable.selfMode = semanticMethod.isConsuming ? .consuming : .readOnly
                    }
                    ctx.callable.currentMethodVisibility = semanticMethod.visibility
                    ctx.flow.resetForCallable()
                    ctx.lastExprProvenance = .empty
                    ctx.callable.lifetime = effectiveLifetimeSources(
                        explicit: semanticMethod.annotations.lifetime,
                        isMethod: true,
                        isMutatingMethod: semanticMethod.isMutating,
                        returnType: semanticMethod.returnType,
                        env: ctx.program.env,
                        activeTypeParams: ctx.callable.activeTypeParams,
                        localTypeParams: ctx.callable.localTypeParams
                    )
                    ctx.callable.isInStructDeinit = false
                    ctx.callable.isInComptimeBlockOrExpr = false
                    ctx.callable.allowImmediateCompileError = false
                    ctx.callable.allowedEffects = ownerIsPure
                        ? .pure
                        : semanticMethod.annotations.effectiveEffects(default: ownerDefault)
                    if !isObject && semanticMethod.isConsuming {
                        let dropEff = builtInOptionalOrResultDropEffects(
                            unionType: ownerType,
                            methodName: originalMethodName,
                            ctx: ctx
                        )
                        ctx.callable.allowedEffects.formUnion(dropEff)
                        if ctx.callable.allowedEffects.isPure && !satisfiesPureDeinit(ownerType, ctx: ctx) {
                            ctx.callable.allowedEffects = .all
                        }
                    }
                    let adaptsBase = ownerIsPure
                        ? .pure
                        : semanticMethod.annotations.effectiveEffects(default: ownerDefault)
                    let adaptsCollector = semanticMethod.annotations.adaptsEffects
                        ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                        : nil
                    if let adaptsCollector {
                        registerAdaptsCollectorForRecipe(
                            key: methodKey,
                            baseEffects: adaptsBase,
                            params: semanticMethod.params,
                            selfIsMutatingOrConsuming: semanticMethod.isMutating || semanticMethod.isConsuming,
                            collector: adaptsCollector,
                            ctx: ctx
                        )
                    }
                    ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
                    ctx.callable.usedEffects = .pure
                    ctx.callable.invokedEffectAgnosticRequirement = false
                    ctx.callable.violatesPurity = (isObject ? semanticMethod.isMutating : false)
                        || paramsHavePurityViolation(
                            semanticMethod.params,
                            env: ctx.program.env,
                            activeTypeParams: ctx.callable.activeTypeParams
                        )
                    configureAdaptsCallableContext(
                        annotations: semanticMethod.annotations,
                        baseEffects: adaptsBase,
                        collector: adaptsCollector,
                        ctx: &ctx
                    )
                    if semanticMethod.annotations.adaptsEffects {
                        ctx.callable.allowedEffects = .all
                    }
                    try ensureTypeReady(semanticMethod.returnType, ctx: &ctx)
                    if ctx.callable.isAdaptsScope {
                        ctx.callable.isCheckingAdaptsDefaultExpression = true
                    }
                    try checkCallableParamDefaults(
                        params: semanticMethod.params,
                        displayName: methodDisplay,
                        allowObjectWhereScope: (isObject && semanticMethod.visibility == .isolated) ? baseOwnerName : nil,
                        ctx: &ctx
                    )
                    ctx.callable.isCheckingAdaptsDefaultExpression = false
                    let (body, _) = try checkCallableBody(
                        body: subBody,
                        whereDecls: subWhere,
                        displayName: methodDisplay,
                        params: semanticMethod.params,
                        returnType: semanticMethod.returnType,
                        selfMode: ctx.callable.selfMode,
                        ensureParamTypesReady: true,
                        registerStrictnessParams: isDeferred,
                        definiteReturnDisplayName: methodDisplay,
                        ctx: &ctx
                    )
                    if let collector = adaptsCollector {
                        let summary = computeAdaptsSummary(
                            baseEffects: adaptsBase,
                            collector: collector,
                            params: semanticMethod.params,
                            selfIsMutatingOrConsuming: isObject
                                ? (semanticMethod.isMutating || semanticMethod.isConsuming)
                                : semanticMethod.isConsuming,
                            ctx: ctx
                        )
                        finalizeAdaptsSummary(key: methodKey, summary: summary, ctx: ctx)
                    }
                    if isDeferred {
                        let reqMut = isObject && semanticMethod.isMutating
                            && typespecRequiresMutatingMethod(
                                conformances: ownerConformances,
                                methodName: originalMethodName,
                                selfType: ownerType,
                                assocMap: allAssociatedTypes(for: ownerType, ctx: ctx),
                                ctx: ctx
                            )
                        recordTemplateSpecializationStrictness(
                            templateKey: isObject
                                ? "objMethod:\(baseOwnerName).\(originalMethodName)"
                                : "unionMethod:\(baseOwnerName).\(originalMethodName)",
                            displayName: "\(baseOwnerName).\(originalMethodName)",
                            annotations: semanticMethod.annotations,
                            level: ctx.callable.strictness,
                            isSingleExprBody: false,
                            isExempt: false,
                            params: semanticMethod.params,
                            paramUsage: ctx.callable.lastSpecializationParamUsage,
                            isMutatingMethod: isObject ? semanticMethod.isMutating : false,
                            objectName: isObject ? baseOwnerName : nil,
                            requiresMutatingViaTypespec: reqMut,
                            ctx: ctx
                        )
                    }
                    let erasedParams = eraseParamTypes(semanticMethod.params, env: ctx.program.env)
                    return LilaObjectMethod(
                        annotations: semanticMethod.annotations,
                        visibility: semanticMethod.visibility,
                        receiverKind: MethodReceiverKind.from(isMutating: isObject && semanticMethod.isMutating, isConsuming: semanticMethod.isConsuming),
                        name: semanticMethod.name,
                        params: erasedParams,
                        returnType: ctx.program.env.eraseToRuntimeType(semanticMethod.returnType),
                        body: body
                    )
                }
            }
        }
    }
}

extension LilaTypeChecker {
    /// Keeps cached owner declarations in sync so compile-time VM lowering and
    /// on-demand elaboration observe already-specialized generic methods.
    private static func stampSpecializedMethodIntoOwnerDeclarations(
        _ specialized: LilaObjectMethod,
        ownerName: String,
        ctx: inout CheckContext
    ) {
        func appending(_ stmt: LilaStmt) -> LilaStmt {
            switch stmt {
            case .objectDecl(
                let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
                let name, let typeParams, let conformances, let associatedTypes, let fields,
                let initializer, let deinitDecl, let methods, let operators, let whereDecls
            ) where name == ownerName:
                guard !methods.contains(where: { $0.name == specialized.name }) else { return stmt }
                return .objectDecl(
                    visibility: visibility,
                    annotations: annotations,
                    isSynchronized: isSynchronized,
                    isIsolated: isIsolated,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: associatedTypes,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods + [specialized],
                    operators: operators,
                    whereDecls: whereDecls
                )
            case .unionDecl(
                let visibility, let annotations, let name, let typeParams, let conformances,
                let variants, let associatedTypes, let methods, let operators
            ) where name == ownerName:
                guard !methods.contains(where: { $0.name == specialized.name }) else { return stmt }
                return .unionDecl(
                    visibility: visibility,
                    annotations: annotations,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants,
                    associatedTypes: associatedTypes,
                    methods: methods + [specialized],
                    operators: operators
                )
            default:
                return stmt
            }
        }
        if let cached = ctx.program.env.cachedMonoDecls[ownerName] {
            ctx.program.env.cachedMonoDecls[ownerName] = appending(cached)
        }
        if let lowered = ctx.program.loweredTypeDeclsByCanonical[ownerName] {
            ctx.program.loweredTypeDeclsByCanonical[ownerName] = appending(lowered)
        }
    }

    /// Keeps an already-instantiated generic owner in sync when one of its
    /// generic methods is specialized after the owner was monomorphized.
    private static func stampSpecializedMethodIntoInstantiatedOwner(
        _ specialized: LilaObjectMethod,
        ownerType: LilaType,
        ctx: inout CheckContext
    ) {
        let mangled = ctx.program.env.eraseToRuntimeType(ownerType).mangledName
        if var obj = ctx.program.env.instantiatedObjects[mangled] {
            if obj.methods[specialized.name] == nil {
                obj.methods[specialized.name] = specialized
                obj.rawMethods.append(specialized)
                ctx.program.env.instantiatedObjects[mangled] = obj
            }
        }
        if var u = ctx.program.env.instantiatedUnions[mangled] {
            if u.methods[specialized.name] == nil {
                u.methods[specialized.name] = specialized
                u.rawMethods.append(specialized)
                ctx.program.env.instantiatedUnions[mangled] = u
            }
        }
        func appending(_ stmt: LilaStmt) -> LilaStmt {
            switch stmt {
            case .objectDecl(
                let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
                let name, let typeParams, let conformances, let associatedTypes, let fields,
                let initializer, let deinitDecl, let methods, let operators, let whereDecls
            ) where name == mangled:
                guard !methods.contains(where: { $0.name == specialized.name }) else { return stmt }
                return .objectDecl(
                    visibility: visibility,
                    annotations: annotations,
                    isSynchronized: isSynchronized,
                    isIsolated: isIsolated,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: associatedTypes,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods + [specialized],
                    operators: operators,
                    whereDecls: whereDecls
                )
            case .unionDecl(
                let visibility, let annotations, let name, let typeParams, let conformances,
                let variants, let associatedTypes, let methods, let operators
            ) where name == mangled:
                guard !methods.contains(where: { $0.name == specialized.name }) else { return stmt }
                return .unionDecl(
                    visibility: visibility,
                    annotations: annotations,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants,
                    associatedTypes: associatedTypes,
                    methods: methods + [specialized],
                    operators: operators
                )
            default:
                return stmt
            }
        }
        if let cached = ctx.program.env.cachedMonoDecls[mangled] {
            ctx.program.env.cachedMonoDecls[mangled] = appending(cached)
        }
        if let lowered = ctx.program.loweredTypeDeclsByCanonical[mangled] {
            ctx.program.loweredTypeDeclsByCanonical[mangled] = appending(lowered)
        }
    }

    /// Appends lowered concrete generic-method specializations to their owning
    /// object/union declarations (including nested local type declarations).
    static func injectGenericMethodSpecializations(
        into statements: [LilaStmt],
        program: ProgramCheckState
    ) throws -> [LilaStmt] {
        var byOwner = program.genericMethodLoweredByOwner
        // Specialized generic methods can also arrive through replayed cache
        // deltas (where only the instantiated owner is restored and the
        // transient per-compilation injection map is empty). Pick up any
        // specialized methods carried by instantiated owners so their bodies
        // are present in the lowered program.
        for (ownerName, def) in program.env.instantiatedObjects {
            for (methodName, method) in def.methods where methodName.contains("__mono<") {
                if byOwner[ownerName]?[methodName] == nil {
                    byOwner[ownerName, default: [:]][methodName] = method
                }
            }
        }
        for (ownerName, def) in program.env.instantiatedUnions {
            for (methodName, method) in def.methods where methodName.contains("__mono<") {
                if byOwner[ownerName]?[methodName] == nil {
                    byOwner[ownerName, default: [:]][methodName] = method
                }
            }
        }
        guard !byOwner.isEmpty else { return statements }
        var rewriter = GenericMethodSpecializationInjector(byOwner: byOwner)
        return try rewriter.rewriteStmts(statements)
    }
}

private struct GenericMethodSpecializationInjector: LilaASTRewriter {
    let byOwner: [String: [String: LilaObjectMethod]]

    mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
        switch stmt {
        case .objectDecl(
            let visibility,
            let annotations,
            let isSynchronized,
            let isIsolated,
            let isLocal,
            let name,
            let typeParams,
            let conformances,
            let associatedTypes,
            let fields,
            let initializer,
            let deinitDecl,
            let methods,
            let operators,
            let whereDecls
        ):
            if let extras = byOwner[name] {
                let existing = Set(methods.map(\.name))
                let additions = extras.keys.sorted().compactMap { specName -> LilaObjectMethod? in
                    guard !existing.contains(specName) else { return nil }
                    return extras[specName]
                }
                if !additions.isEmpty {
                    let rebuilt = LilaStmt.objectDecl(
                        visibility: visibility,
                        annotations: annotations,
                        isSynchronized: isSynchronized,
                        isIsolated: isIsolated,
                        isLocal: isLocal,
                        name: name,
                        typeParams: typeParams,
                        conformances: conformances,
                        associatedTypes: associatedTypes,
                        fields: fields,
                        initializer: initializer,
                        deinitDecl: deinitDecl,
                        methods: methods + additions,
                        operators: operators,
                        whereDecls: whereDecls
                    )
                    return try rebuilt.mapChildrenRemovable(&self)
                }
            }
            return try stmt.mapChildrenRemovable(&self)

        case .unionDecl(
            let visibility,
            let annotations,
            let name,
            let typeParams,
            let conformances,
            let variants,
            let associatedTypes,
            let methods,
            let operators
        ):
            if let extras = byOwner[name] {
                let existing = Set(methods.map(\.name))
                let additions = extras.keys.sorted().compactMap { specName -> LilaObjectMethod? in
                    guard !existing.contains(specName) else { return nil }
                    return extras[specName]
                }
                if !additions.isEmpty {
                    let rebuilt = LilaStmt.unionDecl(
                        visibility: visibility,
                        annotations: annotations,
                        name: name,
                        typeParams: typeParams,
                        conformances: conformances,
                        variants: variants,
                        associatedTypes: associatedTypes,
                        methods: methods + additions,
                        operators: operators
                    )
                    return try rebuilt.mapChildrenRemovable(&self)
                }
            }
            return try stmt.mapChildrenRemovable(&self)

        default:
            return try stmt.mapChildrenRemovable(&self)
        }
    }
}
