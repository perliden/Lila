// TypeDeclChecking.swift
//
// Union and object declaration checking, object operator-to-method lowering,
// and `Contiguous` conformance verification for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    static func checkUnionDeclStmt(
        visibility vis: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        originalMethods: [LilaObjectMethod],
        originalOperators: [LilaOperatorDecl],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.env.scopes.count - 1
        guard let def = ctx.env.scopes[scopeIdx].unions[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let unionDefault = annotations.effectiveEffects(default: LilaEffectSet.none)
        let unionIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
            if ctx.env.stdlibCanonicalNames.contains(name) {
                ctx.isInsideStdlib = true
            }
            if !def.typeParams.isEmpty {
                for tp in def.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.currentAssociatedTypes = def.associatedTypes
            ctx.isInComptimeContext = false

            ctx.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.env.scopes.count - 1, ctx: &ctx)

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.currentCallableKey = methodKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                ctx.currentReturnType = methodDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .readOnly
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: false,
                    returnType: methodDef.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = methodDef.annotations.isPure || unionIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : methodDef.annotations.effectiveEffects(default: unionDefault)
                ctx.currentMethodMutatedSelf = false
                let loweredBody: [LilaStmt]
                if !methodDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: methodDef.whereDecls,
                        body: methodDef.body,
                        enclosingDisplayName: "\(name).\(methodDef.name)",
                        enclosingParams: methodDef.params,
                        enclosingReturnType: methodDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: ctx.selfMode,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = mScopeIdx
                    ctx.currentParamNames = Set(methodDef.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in methodDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: mScopeIdx,
                            name: param.name,
                            callable: "\(name).\(methodDef.name)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: methodDef.returnType, callableName: "\(name).\(methodDef.name)")
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredMethods.append(LilaObjectMethod(
                    annotations: methodDef.annotations,
                    visibility: methodDef.visibility,
                    isMutating: false,
                    name: methodDef.name,
                    params: erasedParams,
                    returnType: ctx.env.eraseToRuntimeType(methodDef.returnType),
                    body: loweredBody
                ))
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
                guard let opDef = def.operators[key] else { continue }
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.currentCallableKey = opKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.currentReturnType = opDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = nil
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = opDef.annotations.isPure || unionIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDef.annotations.effectiveEffects(default: unionDefault)
                let loweredBody: [LilaStmt]
                if !opDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: opDef.whereDecls,
                        body: opDef.body,
                        enclosingDisplayName: "\(name).operator \(opDef.op.rawValue)",
                        enclosingParams: opDef.params,
                        enclosingReturnType: opDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = oScopeIdx
                    ctx.currentParamNames = Set(opDef.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: oScopeIdx,
                            name: param.name,
                            callable: "\(name).operator \(opDef.op.rawValue)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(opDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: opDef.returnType, callableName: "\(name).operator \(opDef.op.rawValue)")
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.env, checkedBody: loweredBody))
                }
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            let erasedVariants = def.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                )
            }
            return .unionDecl(
                visibility: vis,
                annotations: annotations,
                name: name,
                typeParams: [],
                conformances: [],
                variants: erasedVariants,
                associatedTypes: [],
                methods: loweredMethods + loweredOpMethods,
                operators: []
            )
        }
    }

    static func checkObjectDeclStmt(
        visibility vis: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        name: String,
        originalMethods: [LilaObjectMethod],
        originalOperators: [LilaOperatorDecl],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.env.scopes.count - 1
        guard let def = ctx.env.scopes[scopeIdx].objects[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let objDefault = annotations.effectiveEffects(default: LilaEffectSet.none)
        let objIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
            if ctx.env.stdlibCanonicalNames.contains(name) {
                ctx.isInsideStdlib = true
            }
            if name.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.isInsideStdThreadsModule = true
            }
            if !def.typeParams.isEmpty {
                for tp in def.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.currentAssociatedTypes = def.associatedTypes
            ctx.isInComptimeContext = false

            var pushedObjWhere = false
            var objWhereScopeIdx = -1
            if !def.whereDecls.isEmpty {
                ctx.env.pushScope()
                pushedObjWhere = true
                objWhereScopeIdx = ctx.env.scopes.count - 1
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: name,
                    enclosingAllowedEffects: objDefault,
                    enclosingIsPure: objIsPure
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: objWhereScopeIdx,
                    enclosingDisplayName: name
                )
                let savedTPs = ctx.activeTypeParams
                ctx.activeTypeParams = [:]
                let loweredWhere = try checkStatementListWithDeclarations(
                    def.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &ctx
                )
                ctx.activeTypeParams = savedTPs
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
                let whereInternalMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx) ?? []
                ctx.env.objectWhereScopes[name] = ctx.env.scopes[objWhereScopeIdx]
                persistWhereScopeSymbols(
                    scopeIdx: objWhereScopeIdx,
                    whereInternalMonos: whereInternalMonos,
                    loweredWhereDecls: loweredWhere,
                    ctx: &ctx
                )
            }
            defer {
                if pushedObjWhere {
                    _ = ctx.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx)
                    ctx.popScope()
                }
            }

            ctx.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.env.scopes.count - 1, ctx: &ctx)

            var loweredFields: [LilaObjectField] = []
            for field in def.fields {
                var loweredDefault: LilaExpr? = nil
                if let defaultExpr = field.defaultValue {
                    let fieldInitKey = "fieldInit:\(def.callGraphID).\(field.name)"
                    ctx.currentCallableKey = fieldInitKey
                    ctx.isInsideSyncContext = def.isSynchronized
                    ctx.currentSyncObjectName = nil
                    if def.isSynchronized {
                        ctx.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(name).\(field.name)")
                    } else {
                        ctx.env.syncCallGraph.setDisplayName("\(name).\(field.name)", for: fieldInitKey)
                    }
                    ctx.currentObjectType = nil
                    ctx.currentSelfType = nil
                    ctx.selfMode = nil
                    ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                    ctx.isInIsolatedMutableContext = def.isIsolated
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                    ctx.isInStructDeinit = false
                    ctx.currentAllowedEffects = .none
                    ctx.currentIsPure = !def.isSynchronized
                    let expectedDefaultType = field.type.pointeeType ?? field.type
                    let (checkedDefault, defaultType, defaultIsolation) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                    if let origin = defaultIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be used as default initializer for field '\(name).\(field.name)'"
                        )
                    }
                    let (finalDefault, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: defaultExpr,
                        loweredValue: checkedDefault,
                        inferredType: defaultType,
                        targetType: field.type,
                        isMutableBinding: field.isMutable,
                        contextDesc: "default initializer for field '\(name).\(field.name)'",
                        ctx: &ctx
                    )
                    loweredDefault = finalDefault
                }
                loweredFields.append(LilaObjectField(
                    visibility: field.visibility,
                    isMutable: field.isMutable,
                    name: field.name,
                    type: ctx.env.eraseToRuntimeType(field.type),
                    defaultValue: loweredDefault
                ))
            }

            var loweredInit: LilaObjectInit? = nil
            if let initDef = def.initializer {
                let initKey = "init:\(def.callGraphID)"
                ctx.currentCallableKey = initKey
                ctx.isInsideSyncContext = def.isSynchronized
                ctx.currentSyncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(name).init")
                } else {
                    ctx.env.syncCallGraph.setDisplayName("\(name).init", for: initKey)
                }
                ctx.currentReturnType = .void
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .initializing
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                let defaultInitFields = Set(def.fields.filter { $0.defaultValue != nil }.map(\.name))
                let initStateVal = InitDefiniteState(
                    objectName: name,
                    allFieldNames: def.fields.map(\.name),
                    letFieldNames: Set(def.fields.filter { !$0.isMutable }.map(\.name)),
                    definitelyInitialized: defaultInitFields,
                    maybeAssignedLetFields: []
                )
                let loweredInitBody: [LilaStmt]
                let finalInitState: InitDefiniteState?
                if !initDef.whereDecls.isEmpty {
                    (loweredInitBody, finalInitState) = try checkCallableBodyWithWhere(
                        whereDecls: initDef.whereDecls,
                        body: initDef.body,
                        enclosingDisplayName: "\(name).init",
                        enclosingParams: initDef.params,
                        enclosingReturnType: .void,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingInitState: initStateVal,
                        enclosingSelfMode: .initializing,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                } else {
                    ctx.initState = initStateVal
                    ctx.activeLoopInitCheck = nil
                    ctx.env.pushScope()
                    defer {
                        ctx.popScope()
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                    }
                    let initScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = initScopeIdx
                    ctx.currentParamNames = Set(initDef.params.map(\.name))
                    ctx.currentParamScopeDepth = initScopeIdx
                    for param in initDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: initScopeIdx,
                            name: param.name,
                            callable: "\(name).init",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredInitBody = try checkStatementList(initDef.body, ctx: &ctx)
                    finalInitState = ctx.initState
                }
                if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: name, field: missing)
                }
                let erasedInitParams = initDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredInit = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: erasedInitParams,
                    body: loweredInitBody
                )
            }

            var loweredDeinit: LilaObjectDeinit? = nil
            if let deinitDef = def.deinitDecl {
                let deinitKey = "deinit:\(def.callGraphID)"
                ctx.currentCallableKey = deinitKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                ctx.currentReturnType = .void
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .deinitializing
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.enclosingLocalSelfContext = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = deinitDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                let loweredDeinitBody: [LilaStmt]
                if !deinitDef.whereDecls.isEmpty {
                    (loweredDeinitBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: deinitDef.whereDecls,
                        body: deinitDef.body,
                        enclosingDisplayName: "\(name).deinit",
                        enclosingParams: [],
                        enclosingReturnType: .void,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: .deinitializing,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let dScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = dScopeIdx
                    ctx.currentParamNames = []
                    ctx.currentParamScopeDepth = dScopeIdx
                    loweredDeinitBody = try checkStatementList(deinitDef.body, ctx: &ctx)
                }
                loweredDeinit = LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
            }

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.currentCallableKey = methodKey
                ctx.isInsideSyncContext = def.isSynchronized
                ctx.currentSyncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(name).\(methodDef.name)")
                } else {
                    ctx.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                }
                ctx.currentReturnType = methodDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = methodDef.isMutating ? .mutating : .readOnly
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated && methodDef.isMutating
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: methodDef.isMutating,
                    returnType: methodDef.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = methodDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : methodDef.annotations.effectiveEffects(default: objDefault)
                ctx.currentMethodMutatedSelf = false
                let loweredBody: [LilaStmt]
                if !methodDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: methodDef.whereDecls,
                        body: methodDef.body,
                        enclosingDisplayName: "\(name).\(methodDef.name)",
                        enclosingParams: methodDef.params,
                        enclosingReturnType: methodDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: ctx.selfMode,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = mScopeIdx
                    ctx.currentParamNames = Set(methodDef.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in methodDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: mScopeIdx,
                            name: param.name,
                            callable: "\(name).\(methodDef.name)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: methodDef.returnType, callableName: "\(name).\(methodDef.name)")
                if methodDef.isMutating {
                    let reqMut = typespecRequiresMutatingMethod(
                        conformances: def.conformances,
                        methodName: methodDef.name,
                        selfType: selfType,
                        assocMap: allAssociatedTypes(for: selfType, ctx: ctx),
                        ctx: ctx
                    )
                    ctx.strictness.checkMutatingMethodSelfUsage(
                        methodName: methodDef.name,
                        objectName: name,
                        didMutateSelf: ctx.currentMethodMutatedSelf,
                        requiresMutatingViaTypespec: reqMut,
                        level: ctx.currentStrictness,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                }
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredMethods.append(LilaObjectMethod(
                    annotations: methodDef.annotations,
                    visibility: methodDef.visibility,
                    isMutating: methodDef.isMutating,
                    name: methodDef.name,
                    params: erasedParams,
                    returnType: ctx.env.eraseToRuntimeType(methodDef.returnType),
                    body: loweredBody
                ))
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
                guard let opDef = def.operators[key] else { continue }
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.currentCallableKey = opKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.currentReturnType = opDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = nil
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = opDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDef.annotations.effectiveEffects(default: objDefault)
                let loweredBody: [LilaStmt]
                if !opDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: opDef.whereDecls,
                        body: opDef.body,
                        enclosingDisplayName: "\(name).operator \(opDef.op.rawValue)",
                        enclosingParams: opDef.params,
                        enclosingReturnType: opDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = oScopeIdx
                    ctx.currentParamNames = Set(opDef.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: oScopeIdx,
                            name: param.name,
                            callable: "\(name).operator \(opDef.op.rawValue)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(opDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: opDef.returnType, callableName: "\(name).operator \(opDef.op.rawValue)")
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.env, checkedBody: loweredBody))
                }
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            return .objectDecl(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: def.isLocal,
                name: name,
                typeParams: [],
                conformances: [],
                associatedTypes: [],
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods + loweredOpMethods,
                operators: [],
                whereDecls: []
            )
        }
    }

    static func lowerObjectOperatorToMethod(
        _ opDef: LilaOperatorDecl,
        selfType: LilaType,
        env: LilaTypeEnv,
        checkedBody: [LilaStmt]
    ) -> LilaObjectMethod {
        let erasedSelf = env.eraseToRuntimeType(selfType)
        let erasedRet = env.eraseToRuntimeType(opDef.returnType)
        let methodName = objectOperatorMethodName(op: opDef.op, arity: opDef.params.count)
        if opDef.params.count == 1 {
            let p0 = opDef.params[0]
            let prefix: LilaStmt = .varDecl(name: p0.name, type: erasedSelf, value: .selfRef)
            return LilaObjectMethod(
                annotations: opDef.annotations,
                visibility: opDef.visibility,
                isMutating: false,
                name: methodName,
                params: [],
                returnType: erasedRet,
                body: [prefix] + checkedBody
            )
        } else {
            let selfIdx = (opDef.params[0].type == selfType) ? 0 : 1
            let otherIdx = 1 - selfIdx
            let selfParam = opDef.params[selfIdx]
            let otherParam = opDef.params[otherIdx]
            let prefix: LilaStmt = .varDecl(name: selfParam.name, type: erasedSelf, value: .selfRef)
            return LilaObjectMethod(
                annotations: opDef.annotations,
                visibility: opDef.visibility,
                isMutating: false,
                name: methodName,
                params: [LilaParam(name: otherParam.name, type: env.eraseToRuntimeType(otherParam.type))],
                returnType: erasedRet,
                body: [prefix] + checkedBody
            )
        }
    }

    static func objectOperatorMethodName(op: LilaOperatorSymbol, arity: Int) -> String {
        "__op_\(op.mangledName)_\(arity)"
    }

    static func conformsToContiguous(_ type: LilaType, mutable: Bool, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
            return false
        }
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        let targetSpec = mutable ? LilaStdlibNames.mutContiguous : LilaStdlibNames.contiguous
        if case .custom(let name) = base, let boundOpt = ctx.activeTypeParams[name], let bound = boundOpt {
            func exprImplies(_ expr: LilaTypespecExpr) -> Bool {
                switch expr {
                case .named(let sName, _):
                    if sName == targetSpec { return true }
                    if let def = ctx.env.lookupTypespec(sName), let body = def.body {
                        return exprImplies(body)
                    }
                    return false
                case .intersection(let l, let r):
                    return exprImplies(l) || exprImplies(r)
                default:
                    return false
                }
            }
            return exprImplies(bound)
        }
        return !findConformanceTypeArgs(of: base, to: targetSpec, ctx: ctx).isEmpty
    }

}
