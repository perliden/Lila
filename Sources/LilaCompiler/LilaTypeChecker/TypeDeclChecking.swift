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
        let scopeIdx = ctx.program.env.scopes.count - 1
        guard let def = ctx.program.env.scopes[scopeIdx].unions[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let unionDefault = annotations.effectiveEffects(default: LilaEffectSet.outside)
        let unionIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                ctx.callable.isInsideStdlib = true
            }
            if !def.typeParams.isEmpty {
                ctx.bindTypeParams(def.typeParams)
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.callable.associatedTypes = def.associatedTypes
            ctx.callable.isInComptimeContext = false

            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.program.env.scopes.count - 1, ctx: &ctx)

            ctx.program.strictness.checkRedundantSideEffects(
                annotations: annotations,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
            var combinedUsedEffects: LilaEffectSet = .none
            var combinedViolatesPurity = false

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.callable.key = methodKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.program.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                ctx.callable.returnType = methodDef.returnType
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = .readOnly
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: false,
                    returnType: methodDef.returnType,
                    env: ctx.program.env,
                    activeTypeParams: ctx.callable.activeTypeParams,
                    localTypeParams: ctx.callable.localTypeParams
                )
                ctx.callable.isInStructDeinit = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = methodDef.annotations.isPure || unionIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : methodDef.annotations.effectiveEffects(default: unionDefault)
                ctx.callable.methodMutatedSelf = false
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = methodDef.params.contains {
                    $0.isMutable || ($0.type.pointerKind?.isMutable == true)
                }
                let (loweredBody, _) = try checkCallableBody(
                    body: methodDef.body,
                    whereDecls: methodDef.whereDecls,
                    displayName: "\(name).\(methodDef.name)",
                    params: methodDef.params,
                    returnType: methodDef.returnType,
                    selfMode: ctx.callable.selfMode,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: methodDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).\(methodDef.name)",
                    annotations: methodDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: ctx.callable.violatesPurity,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredMethods.append(LilaObjectMethod(
                    annotations: methodDef.annotations,
                    visibility: methodDef.visibility,
                    isMutating: false,
                    name: methodDef.name,
                    params: erasedParams,
                    returnType: ctx.program.env.eraseToRuntimeType(methodDef.returnType),
                    body: loweredBody
                ))
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
                guard let opDef = def.operators[key] else { continue }
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.callable.key = opKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.program.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.callable.returnType = opDef.returnType
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = nil
                ctx.callable.isInsideIsolatedObject = def.isIsolatedWhereType
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolatedWhereType
                ctx.callable.currentMethodVisibility = nil
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = nil
                ctx.callable.isInStructDeinit = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = opDef.annotations.isPure || unionIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : opDef.annotations.effectiveEffects(default: unionDefault)
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = opDef.params.contains {
                    $0.isMutable || ($0.type.pointerKind?.isMutable == true)
                }
                let (loweredBody, _) = try checkCallableBody(
                    body: opDef.body,
                    whereDecls: opDef.whereDecls,
                    displayName: "\(name).operator \(opDef.op.rawValue)",
                    params: opDef.params,
                    returnType: opDef.returnType,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: opDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).operator \(opDef.op.rawValue)",
                    annotations: opDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: ctx.callable.violatesPurity,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.program.env, checkedBody: loweredBody))
                }
            }

            if !originalMethods.isEmpty || !originalOperators.isEmpty {
                if !annotations.hasExplicitEffectAnnotation {
                    ctx.program.strictness.checkCallableSideEffectStrictness(
                        name: name,
                        annotations: annotations,
                        usedEffects: combinedUsedEffects,
                        violatesPurity: combinedViolatesPurity,
                        isSingleExprBody: false,
                        isExempt: false,
                        level: ctx.callable.strictness,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
                } else {
                    ctx.program.strictness.checkBroadOutsideWarning(
                        name: name,
                        annotations: annotations,
                        usedEffects: combinedUsedEffects,
                        violatesPurity: combinedViolatesPurity,
                        level: ctx.callable.strictness,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
                }
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            let erasedVariants = def.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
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
        let scopeIdx = ctx.program.env.scopes.count - 1
        guard let def = ctx.program.env.scopes[scopeIdx].objects[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let objDefault = annotations.effectiveEffects(default: isSynchronized ? LilaEffectSet.none : LilaEffectSet.outside)
        let objIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                ctx.callable.isInsideStdlib = true
            }
            if name.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.callable.isInsideStdThreadsModule = true
            }
            if !def.typeParams.isEmpty {
                ctx.bindTypeParams(def.typeParams)
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.callable.associatedTypes = def.associatedTypes
            ctx.callable.isInComptimeContext = false

            var pushedObjWhere = false
            var objWhereScopeIdx = -1
            if !def.whereDecls.isEmpty {
                ctx.program.env.pushScope()
                pushedObjWhere = true
                objWhereScopeIdx = ctx.program.env.scopes.count - 1
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: name,
                    enclosingAllowedEffects: objDefault,
                    enclosingIsPure: objIsPure,
                    isInsideIsolatedObject: def.isIsolated
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: objWhereScopeIdx,
                    enclosingDisplayName: name
                )
                let savedTPs = ctx.callable.activeTypeParams
                let savedLocalTPs = ctx.callable.localTypeParams
                ctx.bindTypeParams([], clearExisting: true)
                let loweredWhere = try checkStatementListWithDeclarations(
                    def.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &ctx
                )
                ctx.callable.activeTypeParams = savedTPs
                ctx.callable.localTypeParams = savedLocalTPs
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
                let whereInternalMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx) ?? []
                ctx.program.env.objectWhereScopes[name] = ctx.program.env.scopes[objWhereScopeIdx]
                persistWhereScopeSymbols(
                    scopeIdx: objWhereScopeIdx,
                    whereInternalMonos: whereInternalMonos,
                    loweredWhereDecls: loweredWhere,
                    ctx: &ctx
                )
            }
            defer {
                if pushedObjWhere {
                    _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx)
                    ctx.popScope()
                }
            }

            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.program.env.scopes.count - 1, ctx: &ctx)

            ctx.program.strictness.checkRedundantSideEffects(
                annotations: annotations,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
            var combinedUsedEffects: LilaEffectSet = .none
            var combinedViolatesPurity = false

            var loweredFields: [LilaObjectField] = []
            for field in def.fields {
                var loweredDefault: LilaExpr? = nil
                if let defaultExpr = field.defaultValue {
                    let fieldInitKey = "fieldInit:\(def.callGraphID).\(field.name)"
                    ctx.callable.key = fieldInitKey
                    ctx.callable.isInsideSyncContext = def.isSynchronized
                    ctx.callable.syncObjectName = nil
                    if def.isSynchronized {
                        ctx.program.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(name).\(field.name)")
                    } else {
                        ctx.program.env.syncCallGraph.setDisplayName("\(name).\(field.name)", for: fieldInitKey)
                    }
                    ctx.callable.objectType = nil
                    ctx.callable.selfType = nil
                    ctx.callable.selfMode = def.isIsolated ? .initializing : nil
                    ctx.callable.isInsideIsolatedObject = def.isIsolated
                    ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                    ctx.callable.currentMethodVisibility = nil
                    ctx.flow.initState = nil
                    ctx.flow.activeLoopInitCheck = nil
                    ctx.callable.isInStructDeinit = false
                    ctx.callable.allowedEffects = .none
                    ctx.callable.isPure = !def.isSynchronized
                    let expectedDefaultType = field.type.pointeeType ?? field.type
                    let (checkedDefault, defaultType, defaultIsolation) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                    if let origin = defaultIsolation {
                        throw DiagnosticBuilder.isolatedEscape(
                            origin: origin,
                            action: "cannot be used as default initializer for field '\(name).\(field.name)'"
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
                    type: ctx.program.env.eraseToRuntimeType(field.type),
                    defaultValue: loweredDefault
                ))
            }

            var loweredInit: LilaObjectInit? = nil
            if let initDef = def.initializer {
                let initKey = "init:\(def.callGraphID)"
                ctx.callable.key = initKey
                ctx.callable.isInsideSyncContext = def.isSynchronized
                ctx.callable.syncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.program.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(name).init")
                } else {
                    ctx.program.env.syncCallGraph.setDisplayName("\(name).init", for: initKey)
                }
                ctx.callable.returnType = .void
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = .initializing
                ctx.callable.isInsideIsolatedObject = def.isIsolated
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                ctx.callable.currentMethodVisibility = nil
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = nil
                ctx.callable.isInStructDeinit = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = initDef.annotations.isPure || objIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = initDef.params.contains {
                    $0.isMutable || ($0.type.pointerKind?.isMutable == true)
                }
                let defaultInitFields = Set(def.fields.filter { $0.defaultValue != nil }.map(\.name))
                let initStateVal = InitDefiniteState(
                    objectName: name,
                    allFieldNames: def.fields.map(\.name),
                    letFieldNames: Set(def.fields.filter { !$0.isMutable }.map(\.name)),
                    definitelyInitialized: defaultInitFields,
                    maybeAssignedLetFields: []
                )
                let (loweredInitBody, finalInitState) = try checkCallableBody(
                    body: initDef.body,
                    whereDecls: initDef.whereDecls,
                    displayName: "\(name).init",
                    params: initDef.params,
                    returnType: .void,
                    initState: initStateVal,
                    selfMode: .initializing,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    enforceReturn: false,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: initDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).init",
                    annotations: initDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: ctx.callable.violatesPurity,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: name, field: missing)
                }
                let erasedInitParams = initDef.params.map {
                    LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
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
                ctx.callable.key = deinitKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.program.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                ctx.callable.returnType = .void
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = .deinitializing
                ctx.callable.isInsideIsolatedObject = def.isIsolated
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                ctx.callable.currentMethodVisibility = nil
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = nil
                ctx.callable.isInStructDeinit = false
                ctx.callable.enclosingLocalSelfContext = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = deinitDef.annotations.isPure || objIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = true
                let (loweredDeinitBody, _) = try checkCallableBody(
                    body: deinitDef.body,
                    whereDecls: deinitDef.whereDecls,
                    displayName: "\(name).deinit",
                    params: [],
                    returnType: .void,
                    selfMode: .deinitializing,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    enforceReturn: false,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = true
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: deinitDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).deinit",
                    annotations: deinitDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: true,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                loweredDeinit = LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
            }

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.callable.key = methodKey
                ctx.callable.isInsideSyncContext = def.isSynchronized
                ctx.callable.syncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.program.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(name).\(methodDef.name)")
                } else {
                    ctx.program.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                }
                ctx.callable.returnType = methodDef.returnType
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = methodDef.isMutating ? .mutating : .readOnly
                ctx.callable.isInsideIsolatedObject = def.isIsolated
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                ctx.callable.currentMethodVisibility = methodDef.visibility
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: methodDef.isMutating,
                    returnType: methodDef.returnType,
                    env: ctx.program.env,
                    activeTypeParams: ctx.callable.activeTypeParams,
                    localTypeParams: ctx.callable.localTypeParams
                )
                ctx.callable.isInStructDeinit = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = methodDef.annotations.isPure || objIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : methodDef.annotations.effectiveEffects(default: objDefault)
                ctx.callable.methodMutatedSelf = false
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = methodDef.isMutating || methodDef.params.contains {
                    $0.isMutable || ($0.type.pointerKind?.isMutable == true)
                }
                let (loweredBody, _) = try checkCallableBody(
                    body: methodDef.body,
                    whereDecls: methodDef.whereDecls,
                    displayName: "\(name).\(methodDef.name)",
                    params: methodDef.params,
                    returnType: methodDef.returnType,
                    selfMode: ctx.callable.selfMode,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: methodDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).\(methodDef.name)",
                    annotations: methodDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: ctx.callable.violatesPurity,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                if methodDef.isMutating {
                    let reqMut = typespecRequiresMutatingMethod(
                        conformances: def.conformances,
                        methodName: methodDef.name,
                        selfType: selfType,
                        assocMap: allAssociatedTypes(for: selfType, ctx: ctx),
                        ctx: ctx
                    )
                    ctx.program.strictness.checkMutatingMethodSelfUsage(
                        methodName: methodDef.name,
                        objectName: name,
                        didMutateSelf: ctx.callable.methodMutatedSelf,
                        requiresMutatingViaTypespec: reqMut,
                        level: ctx.callable.strictness,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
                }
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredMethods.append(LilaObjectMethod(
                    annotations: methodDef.annotations,
                    visibility: methodDef.visibility,
                    isMutating: methodDef.isMutating,
                    name: methodDef.name,
                    params: erasedParams,
                    returnType: ctx.program.env.eraseToRuntimeType(methodDef.returnType),
                    body: loweredBody
                ))
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
                guard let opDef = def.operators[key] else { continue }
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.callable.key = opKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.program.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.callable.returnType = opDef.returnType
                ctx.callable.objectType = name
                ctx.callable.selfType = selfType
                ctx.callable.selfMode = nil
                ctx.callable.isInsideIsolatedObject = def.isIsolated
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                ctx.callable.currentMethodVisibility = nil
                ctx.flow.resetForCallable()
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = nil
                ctx.callable.isInStructDeinit = false
                ctx.callable.isInComptimeBlockOrExpr = false
                ctx.callable.isPure = opDef.annotations.isPure || objIsPure
                ctx.callable.allowedEffects = ctx.callable.isPure ? .none : opDef.annotations.effectiveEffects(default: objDefault)
                ctx.callable.usedEffects = .none
                ctx.callable.violatesPurity = opDef.params.contains {
                    $0.isMutable || ($0.type.pointerKind?.isMutable == true)
                }
                let (loweredBody, _) = try checkCallableBody(
                    body: opDef.body,
                    whereDecls: opDef.whereDecls,
                    displayName: "\(name).operator \(opDef.op.rawValue)",
                    params: opDef.params,
                    returnType: opDef.returnType,
                    discardEmittedWhereDecls: !def.typeParams.isEmpty,
                    ctx: &ctx
                )
                combinedUsedEffects.formUnion(ctx.callable.usedEffects)
                combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
                ctx.program.strictness.checkRedundantSideEffects(
                    annotations: opDef.annotations,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.checkBroadOutsideWarning(
                    name: "\(name).operator \(opDef.op.rawValue)",
                    annotations: opDef.annotations,
                    usedEffects: ctx.callable.usedEffects,
                    violatesPurity: ctx.callable.violatesPurity,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.program.env, checkedBody: loweredBody))
                }
            }

            let hasExecutableMembers = (def.initializer != nil) || (def.deinitDecl != nil) || !originalMethods.isEmpty || !originalOperators.isEmpty
            if hasExecutableMembers {
                if !annotations.hasExplicitEffectAnnotation {
                    ctx.program.strictness.checkCallableSideEffectStrictness(
                        name: name,
                        annotations: annotations,
                        usedEffects: combinedUsedEffects,
                        violatesPurity: combinedViolatesPurity,
                        isSingleExprBody: false,
                        isExempt: isSynchronized,
                        level: ctx.callable.strictness,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
                } else {
                    ctx.program.strictness.checkBroadOutsideWarning(
                        name: name,
                        annotations: annotations,
                        usedEffects: combinedUsedEffects,
                        violatesPurity: combinedViolatesPurity,
                        level: ctx.callable.strictness,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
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
        if containsSyncPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            return false
        }
        return conformsToContiguousIgnoringSync(type, mutable: mutable, ctx: ctx)
    }

    static func conformsToContiguousIgnoringSync(_ type: LilaType, mutable: Bool, ctx: CheckContext) -> Bool {
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        let targetSpec = mutable ? LilaStdlibNames.mutContiguous : LilaStdlibNames.contiguous
        if case .custom(let name) = base, let boundOpt = ctx.callable.activeTypeParams[name], let bound = boundOpt {
            func exprImplies(_ expr: LilaTypespecExpr) -> Bool {
                switch expr {
                case .named(let sName, _):
                    if sName == targetSpec { return true }
                    if let def = ctx.program.env.lookupTypespec(sName), let body = def.body {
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

    static func iteratorItemType(for type: LilaType, ctx: CheckContext) -> LilaType? {
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        while case .custom(let aliasName) = base, let resolved = ctx.program.env.lookupTypeAlias(aliasName) {
            base = unwrapPointerPointee(resolved)
            while case .localComposite(let inner) = base { base = inner }
        }
        if case .custom(let name) = base, let boundOpt = ctx.callable.activeTypeParams[name], let bound = boundOpt {
            func extractItem(from expr: LilaTypespecExpr, visited: Set<String>) -> LilaType? {
                switch expr {
                case .named(let sName, let sArgs):
                    if sName == LilaStdlibNames.iterator {
                        return sArgs.first
                    }
                    let visitKey = "\(sName)<\(sArgs.map(mangleType).joined(separator: ","))>"
                    guard !visited.contains(visitKey),
                          let def = ctx.program.env.lookupTypespec(sName),
                          let body = def.body else {
                        return nil
                    }
                    var nextVisited = visited
                    nextVisited.insert(visitKey)
                    let subMap = typeParamSubstitutionMap(def.typeParams, args: sArgs)
                    let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: nil)
                    return extractItem(from: subBody, visited: nextVisited)
                case .intersection(let l, let r):
                    return extractItem(from: l, visited: visited) ?? extractItem(from: r, visited: visited)
                default:
                    return nil
                }
            }
            return extractItem(from: bound, visited: [])
        }
        return findConformanceTypeArgs(of: base, to: LilaStdlibNames.iterator, ctx: ctx).first?.first
    }

    static func hasStructuralCountAndGet(_ type: LilaType, ctx: inout CheckContext) -> Bool {
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        while case .custom(let aliasName) = base, let resolved = ctx.program.env.lookupTypeAlias(aliasName) {
            base = unwrapPointerPointee(resolved)
            while case .localComposite(let inner) = base { base = inner }
        }
        func matchesCountSig(params: [LilaParam], returnType: LilaType) -> Bool {
            params.isEmpty && returnType == .int64
        }
        func matchesGetSig(params: [LilaParam], returnType: LilaType) -> Bool {
            params.count == 1 && params[0].type == .int64 && returnType != .void
        }
        if isAbstractType(base, ctx: ctx) {
            let caps = capabilities(for: base, ctx: ctx)
            let hasCount = caps.methods["count"]?.contains(where: { matchesCountSig(params: $0.params, returnType: $0.returnType) }) ?? false
            let hasGet = caps.methods["get"]?.contains(where: { matchesGetSig(params: $0.params, returnType: $0.returnType) }) ?? false
            return hasCount && hasGet
        }
        if let objDef = try? lookupCheckedObject(for: base, ctx: &ctx) {
            let countAccessible = objDef.methods["count"].map {
                ($0.visibility != .private || ctx.callable.objectType == objDef.name)
                    && matchesCountSig(params: $0.params, returnType: $0.returnType)
            } ?? false
            let getAccessible = objDef.methods["get"].map {
                ($0.visibility != .private || ctx.callable.objectType == objDef.name)
                    && matchesGetSig(params: $0.params, returnType: $0.returnType)
            } ?? false
            return countAccessible && getAccessible
        }
        if let uInfo = try? lookupCheckedUnionInfo(for: base, ctx: &ctx) {
            let countAccessible = uInfo.def.methods["count"].map {
                ($0.visibility != .private || ctx.callable.objectType == uInfo.def.name)
                    && matchesCountSig(params: $0.params, returnType: $0.returnType)
            } ?? false
            let getAccessible = uInfo.def.methods["get"].map {
                ($0.visibility != .private || ctx.callable.objectType == uInfo.def.name)
                    && matchesGetSig(params: $0.params, returnType: $0.returnType)
            } ?? false
            return countAccessible && getAccessible
        }
        return false
    }

}
