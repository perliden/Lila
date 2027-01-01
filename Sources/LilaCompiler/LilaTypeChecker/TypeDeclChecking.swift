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
        let unionDefault = annotations.effectiveEffects(default: .unannotatedDefault)
        let unionIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
            ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[name] ?? ctx.callable.allowedWarnings).union(annotations.allowedWarnings)
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                ctx.callable.isInsideStdlib = true
            }
            if !def.typeParams.isEmpty {
                ctx.bindTypeParams(def.typeParams)
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.callable.associatedTypes = ctx.callable.associatedTypes.merging(def.associatedTypes) { _, own in own }
            ctx.callable.isInComptimeContext = false

            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.program.env.scopes.count - 1, ctx: &ctx)

            ctx.program.strictness.checkRedundantSideEffects(
                annotations: annotations,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings
            )
            var combinedUsedEffects: LilaEffectSet = .pure
            var combinedViolatesPurity = false
            var combinedInvokedEffectAgnosticRequirement = false

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                if let lowered = try checkUnionMethod(
                    rawMethod,
                    def: def,
                    name: name,
                    selfType: selfType,
                    defaultEffects: unionDefault,
                    typeIsPure: unionIsPure,
                    combinedUsedEffects: &combinedUsedEffects,
                    combinedViolatesPurity: &combinedViolatesPurity,
                    combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                    ctx: &ctx
                ) {
                    loweredMethods.append(lowered)
                }
            }

            for rawMethod in originalMethods where rawMethod.isStatic {
                if let lowered = try checkStaticMember(
                    rawMethod,
                    owner: def,
                    name: name,
                    defaultEffects: unionDefault,
                    typeIsPure: unionIsPure,
                    ctx: &ctx
                ) {
                    loweredMethods.append(lowered)
                }
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                if let lowered = try checkUnionOperator(
                    rawOp,
                    def: def,
                    name: name,
                    selfType: selfType,
                    defaultEffects: unionDefault,
                    typeIsPure: unionIsPure,
                    combinedUsedEffects: &combinedUsedEffects,
                    combinedViolatesPurity: &combinedViolatesPurity,
                    combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                    ctx: &ctx
                ) {
                    loweredOpMethods.append(lowered)
                }
            }

            let hasDeferredComptimeMembers = !def.typeParams.isEmpty && (
                originalMethods.contains { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) } ||
                originalOperators.contains { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) }
            )
            if (!originalMethods.isEmpty || !originalOperators.isEmpty) && !hasDeferredComptimeMembers {
                checkTypeDeclEffectContract(
                    name: name,
                    annotations: annotations,
                    usedEffects: combinedUsedEffects,
                    violatesPurity: combinedViolatesPurity,
                    suppressBroadWarning: combinedInvokedEffectAgnosticRequirement,
                    isExempt: false,
                    ctx: &ctx
                )
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            if scopeIdx > 0 {
                ctx.program.env.localNominalUnions[name] = def
            }
            let erasedVariants = def.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
                )
            }
            let loweredDecl: LilaStmt = .unionDecl(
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
            if scopeIdx == 0 {
                ctx.program.loweredTypeDeclsByCanonical[name] = loweredDecl
            }
            return loweredDecl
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
        let objDefault = annotations.effectiveEffects(default: isSynchronized ? .contained : .unannotatedDefault)
        let objIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
            ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[name] ?? ctx.callable.allowedWarnings).union(annotations.allowedWarnings)
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                ctx.callable.isInsideStdlib = true
            }
            if name.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.callable.isInsideStdThreadsModule = true
            }
            if name.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                ctx.callable.isInsideStdParallelPipeModule = true
            }
            if LilaStdlibNames.isDirectStdParallelSymbol(name) {
                ctx.callable.isInsideStdParallelModule = true
            }
            if !def.typeParams.isEmpty {
                ctx.bindTypeParams(def.typeParams)
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.callable.associatedTypes = ctx.callable.associatedTypes.merging(def.associatedTypes) { _, own in own }
            ctx.callable.isInComptimeContext = false

            var objWhereScopeIdx: Int? = nil
            defer {
                if let scopeIdx = objWhereScopeIdx {
                    _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx)
                    ctx.popScope()
                }
            }
            if !def.whereDecls.isEmpty {
                ctx.program.env.pushScope()
                let whereScopeIdx = ctx.program.env.scopes.count - 1
                objWhereScopeIdx = whereScopeIdx
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: name,
                    enclosingAllowedEffects: objDefault,
                    isInsideIsolatedObject: def.isIsolated
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: whereScopeIdx,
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
                let whereInternalMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx) ?? []
                ctx.program.env.objectWhereScopes[name] = ctx.program.env.scopes[whereScopeIdx]
                persistWhereScopeSymbols(
                    scopeIdx: whereScopeIdx,
                    whereInternalMonos: whereInternalMonos,
                    loweredWhereDecls: loweredWhere,
                    ctx: &ctx
                )
            }

            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.program.env.scopes.count - 1, ctx: &ctx)

            ctx.program.strictness.checkRedundantSideEffects(
                annotations: annotations,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings
            )
            var combinedUsedEffects: LilaEffectSet = .pure
            var combinedViolatesPurity = false
            var combinedInvokedEffectAgnosticRequirement = false

            let loweredFields = try checkObjectFieldDefaults(def: def, name: name, ctx: &ctx)
            let loweredInit = try checkObjectInitializer(
                def: def,
                name: name,
                selfType: selfType,
                defaultEffects: objDefault,
                typeIsPure: objIsPure,
                combinedUsedEffects: &combinedUsedEffects,
                combinedViolatesPurity: &combinedViolatesPurity,
                combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                ctx: &ctx
            )
            let loweredDeinit = try checkObjectDeinit(
                def: def,
                name: name,
                selfType: selfType,
                defaultEffects: objDefault,
                typeIsPure: objIsPure,
                combinedUsedEffects: &combinedUsedEffects,
                combinedViolatesPurity: &combinedViolatesPurity,
                combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                ctx: &ctx
            )

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                if let lowered = try checkObjectMethod(
                    rawMethod,
                    def: def,
                    name: name,
                    selfType: selfType,
                    defaultEffects: objDefault,
                    typeIsPure: objIsPure,
                    combinedUsedEffects: &combinedUsedEffects,
                    combinedViolatesPurity: &combinedViolatesPurity,
                    combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                    ctx: &ctx
                ) {
                    loweredMethods.append(lowered)
                }
            }

            for rawMethod in originalMethods where rawMethod.isStatic {
                if let lowered = try checkStaticMember(
                    rawMethod,
                    owner: def,
                    name: name,
                    defaultEffects: objDefault,
                    typeIsPure: objIsPure,
                    ctx: &ctx
                ) {
                    loweredMethods.append(lowered)
                }
            }

            var loweredOpMethods: [LilaObjectMethod] = []
            for rawOp in originalOperators {
                if let lowered = try checkObjectOperator(
                    rawOp,
                    def: def,
                    name: name,
                    selfType: selfType,
                    defaultEffects: objDefault,
                    typeIsPure: objIsPure,
                    combinedUsedEffects: &combinedUsedEffects,
                    combinedViolatesPurity: &combinedViolatesPurity,
                    combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
                    ctx: &ctx
                ) {
                    loweredOpMethods.append(lowered)
                }
            }

            let hasExecutableMembers = (def.initializer != nil) || (def.deinitDecl != nil) || !originalMethods.isEmpty || !originalOperators.isEmpty
            let hasDeferredComptimeMembers = !def.typeParams.isEmpty && (
                (def.initializer.map { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) } ?? false) ||
                (def.deinitDecl.map { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) } ?? false) ||
                originalMethods.contains { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) } ||
                originalOperators.contains { containsComptimeControlFlow($0.body) || containsComptimeControlFlow($0.whereDecls) }
            )
            if hasExecutableMembers && !hasDeferredComptimeMembers {
                checkTypeDeclEffectContract(
                    name: name,
                    annotations: annotations,
                    usedEffects: combinedUsedEffects,
                    violatesPurity: combinedViolatesPurity,
                    suppressBroadWarning: combinedInvokedEffectAgnosticRequirement,
                    isExempt: isSynchronized,
                    ctx: &ctx
                )
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            if scopeIdx > 0 {
                ctx.program.env.localNominalObjects[name] = def
            }
            let loweredDecl: LilaStmt = .objectDecl(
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
            if scopeIdx == 0 {
                ctx.program.loweredTypeDeclsByCanonical[name] = loweredDecl
            }
            return loweredDecl
        }
    }

    // MARK: - Declaration Member Helpers

    private static func eraseParams(_ params: [LilaParam], env: LilaTypeEnv) -> [LilaParam] {
        params.map {
            LilaParam(
                name: $0.name,
                type: env.eraseToRuntimeType($0.type),
                isTake: $0.isTake,
                isMutable: $0.isMutable
            )
        }
    }

    /// Accumulates a checked member's effects and runs the per-member strictness checks.
    private static func recordMemberEffectsAndCheckStrictness(
        displayName: String,
        annotations: LilaAnnotations,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) {
        combinedUsedEffects.formUnion(ctx.callable.usedEffects)
        combinedViolatesPurity = combinedViolatesPurity || ctx.callable.violatesPurity
        combinedInvokedEffectAgnosticRequirement = combinedInvokedEffectAgnosticRequirement || ctx.callable.invokedEffectAgnosticRequirement
        ctx.program.strictness.checkRedundantSideEffects(
            annotations: annotations,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings
        )
        ctx.program.strictness.checkBroadUmbrellaWarning(
            name: displayName,
            annotations: annotations,
            usedEffects: ctx.callable.usedEffects,
            violatesPurity: ctx.callable.violatesPurity,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            suppressBroadWarning: ctx.callable.invokedEffectAgnosticRequirement,
            allowedWarnings: ctx.callable.allowedWarnings
        )
        ctx.program.strictness.checkAdaptsOperationWarning(
            annotations: annotations,
            sawAdaptingOperation: ctx.callable.sawAdaptingOperation,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings
        )
    }

    private static func checkTypeDeclEffectContract(
        name: String,
        annotations: LilaAnnotations,
        usedEffects: LilaEffectSet,
        violatesPurity: Bool,
        suppressBroadWarning: Bool,
        isExempt: Bool,
        ctx: inout CheckContext
    ) {
        if !annotations.hasExplicitEffectAnnotation {
            ctx.program.strictness.checkCallableSideEffectStrictness(
                name: name,
                annotations: annotations,
                usedEffects: usedEffects,
                violatesPurity: violatesPurity,
                isSingleExprBody: false,
                isExempt: isExempt,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                suppressBroadWarning: suppressBroadWarning,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        } else {
            ctx.program.strictness.checkBroadUmbrellaWarning(
                name: name,
                annotations: annotations,
                usedEffects: usedEffects,
                violatesPurity: violatesPurity,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                suppressBroadWarning: suppressBroadWarning,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        }
    }

    private static func checkUnionMethod(
        _ rawMethod: LilaObjectMethod,
        def: CheckedUnionDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod? {
        guard let methodDef = def.methods[rawMethod.name] else { return nil }
        let isGenericMethod = !methodDef.typeParams.isEmpty
        let displayName = "\(name).\(methodDef.name)"
        let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        let savedActiveTypeParams = ctx.callable.activeTypeParams
        let savedLocalTypeParams = ctx.callable.localTypeParams
        ctx.callable.allowedWarnings = savedMemberAllow.union(methodDef.annotations.allowedWarnings)
        if isGenericMethod { ctx.bindTypeParams(methodDef.typeParams) }
        defer {
            ctx.callable.allowedWarnings = savedMemberAllow
            ctx.callable.activeTypeParams = savedActiveTypeParams
            ctx.callable.localTypeParams = savedLocalTypeParams
        }
        ctx.callable.key = methodKey
        ctx.callable.isInsideSyncContext = false
        ctx.callable.syncObjectName = nil
        ctx.callable.returnType = methodDef.returnType
        ctx.callable.objectType = name
        ctx.callable.selfType = selfType
        ctx.callable.selfMode = methodDef.isConsuming ? .consuming : .readOnly
        if methodDef.isConsuming, let explicitLifetime = methodDef.annotations.lifetime {
            for src in explicitLifetime where src.paramName == "self" && !src.isCopy {
                throw LilaCompileError.pointerError(
                    "consuming 'take fn' method '\(displayName)' cannot use '@lifetime(\(src.description))'; use '@lifetime(copy self)' if returning a copied local provenance"
                )
            }
        }
        ctx.callable.isInsideIsolatedObject = def.isIsolatedWhereType
        ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolatedWhereType
        ctx.callable.currentMethodVisibility = nil
        ctx.callable.enclosingLocalSelfContext = false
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
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : methodDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        configureAdaptsCallableContext(
            annotations: methodDef.annotations,
            baseEffects: methodDef.annotations.sideEffects ?? ctx.callable.allowedEffects,
            collector: nil,
            ctx: &ctx
        )
        try validatePureSignature(params: methodDef.params, context: displayName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = paramsHavePurityViolation(methodDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.abstractTypespecMethodCalls = []
        if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
        try checkCallableParamDefaults(
            params: methodDef.params,
            displayName: displayName,
            ctx: &ctx
        )
        ctx.callable.isCheckingAdaptsDefaultExpression = false
        if (!def.typeParams.isEmpty || isGenericMethod)
            && (containsComptimeControlFlow(methodDef.body) || containsComptimeControlFlow(methodDef.whereDecls)) {
            recordAdaptsTemplateSyntaxIfNeeded(
                templateKey: "unionMethod:\(name).\(methodDef.name)",
                annotations: methodDef.annotations,
                body: methodDef.body,
                whereDecls: methodDef.whereDecls,
                ctx: ctx
            )
            return nil
        }
        if isGenericMethod {
            ctx.callable.isCheckingAbstractComptimeFunction = methodDef.params.contains(where: \.isComptime)
        }
        ctx.callable.methodMutatedSelf = false
        let (loweredBody, _) = try checkCallableBody(
            body: methodDef.body,
            whereDecls: methodDef.whereDecls,
            displayName: displayName,
            params: methodDef.params,
            returnType: methodDef.returnType,
            selfMode: ctx.callable.selfMode,
            bindComptimeTypeParams: methodDef.typeParams,
            forbidComptimeParamIsolation: isGenericMethod,
            discardEmittedWhereDecls: !def.typeParams.isEmpty || isGenericMethod,
            ctx: &ctx
        )
        if (!def.typeParams.isEmpty || isGenericMethod) && !ctx.callable.abstractTypespecMethodCalls.isEmpty {
            try sanitizeGenericUnionMethodTemplate(
                unionName: name,
                methodName: methodDef.name,
                targetCalls: ctx.callable.abstractTypespecMethodCalls,
                ctx: &ctx
            )
        }
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: methodDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
        )
        if isGenericMethod { return nil }
        return LilaObjectMethod(
            annotations: methodDef.annotations,
            visibility: methodDef.visibility,
            receiverKind: methodDef.isConsuming ? .consuming : .readOnly,
            name: methodDef.name,
            params: eraseParams(methodDef.params, env: ctx.program.env),
            returnType: ctx.program.env.eraseToRuntimeType(methodDef.returnType),
            body: loweredBody
        )
    }

    private static func checkUnionOperator(
        _ rawOp: LilaOperatorDecl,
        def: CheckedUnionDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod? {
        let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
        guard let opDef = def.operators[key] else { return nil }
        let displayName = "\(name).operator \(opDef.op.rawValue)"
        let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        ctx.callable.allowedWarnings = savedMemberAllow.union(opDef.annotations.allowedWarnings)
        defer { ctx.callable.allowedWarnings = savedMemberAllow }
        ctx.callable.key = opKey
        ctx.callable.isInsideSyncContext = false
        ctx.callable.syncObjectName = nil
        ctx.callable.returnType = opDef.returnType
        ctx.callable.objectType = name
        ctx.callable.selfType = selfType
        ctx.callable.selfMode = nil
        ctx.callable.isInsideIsolatedObject = def.isIsolatedWhereType
        ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolatedWhereType
        ctx.callable.currentMethodVisibility = nil
        ctx.callable.enclosingLocalSelfContext = false
        ctx.flow.resetForCallable()
        ctx.lastExprProvenance = .empty
        ctx.callable.lifetime = nil
        ctx.callable.isInStructDeinit = false
        ctx.callable.isInComptimeBlockOrExpr = false
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : opDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        configureAdaptsCallableContext(
            annotations: opDef.annotations,
            baseEffects: opDef.annotations.sideEffects ?? ctx.callable.allowedEffects,
            collector: nil,
            ctx: &ctx
        )
        try validatePureSignature(params: opDef.params, context: displayName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        if !def.typeParams.isEmpty && (containsComptimeControlFlow(opDef.body) || containsComptimeControlFlow(opDef.whereDecls)) {
            recordAdaptsTemplateSyntaxIfNeeded(
                templateKey: "unionOp:\(name).\(opDef.op.mangledName)",
                annotations: opDef.annotations,
                body: opDef.body,
                whereDecls: opDef.whereDecls,
                ctx: ctx
            )
            return nil
        }
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = paramsHavePurityViolation(opDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        let (loweredBody, _) = try checkCallableBody(
            body: opDef.body,
            whereDecls: opDef.whereDecls,
            displayName: displayName,
            params: opDef.params,
            returnType: opDef.returnType,
            discardEmittedWhereDecls: !def.typeParams.isEmpty,
            ctx: &ctx
        )
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: opDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
        )
        guard def.typeParams.isEmpty else { return nil }
        return lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.program.env, checkedBody: loweredBody)
    }

    private static func checkObjectFieldDefaults(
        def: CheckedObjectDef,
        name: String,
        ctx: inout CheckContext
    ) throws -> [LilaObjectField] {
        var loweredFields: [LilaObjectField] = []
        for field in def.fields {
            var loweredDefault: LilaExpr? = nil
            if let defaultExpr = field.defaultValue {
                let savedFieldAllow = ctx.callable.allowedWarnings
                ctx.callable.allowedWarnings = savedFieldAllow.union(field.allowedWarnings)
                defer { ctx.callable.allowedWarnings = savedFieldAllow }
                let fieldInitKey = "fieldInit:\(def.callGraphID).\(field.name)"
                ctx.callable.key = fieldInitKey
                ctx.callable.isInsideSyncContext = def.isSynchronized
                ctx.callable.syncObjectName = nil
                ctx.callable.objectType = nil
                ctx.callable.selfType = nil
                ctx.callable.selfMode = def.isIsolated ? .initializing : nil
                ctx.callable.isInsideIsolatedObject = def.isIsolated
                ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
                ctx.callable.currentMethodVisibility = nil
                ctx.callable.enclosingLocalSelfContext = false
                ctx.flow.initState = nil
                ctx.flow.activeLoopInitCheck = nil
                ctx.callable.isInStructDeinit = false
                ctx.callable.allowedEffects = def.isSynchronized ? .contained : .pure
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
                defaultValue: loweredDefault,
                allowedWarnings: field.allowedWarnings
            ))
        }
        return loweredFields
    }

    private static func checkObjectInitializer(
        def: CheckedObjectDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectInit? {
        guard let initDef = def.initializer else { return nil }
        let displayName = "\(name).init"
        let initKey = "init:\(def.callGraphID)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        ctx.callable.allowedWarnings = savedMemberAllow.union(initDef.annotations.allowedWarnings)
        defer { ctx.callable.allowedWarnings = savedMemberAllow }
        ctx.callable.key = initKey
        ctx.callable.isInsideSyncContext = def.isSynchronized
        ctx.callable.syncObjectName = def.isSynchronized ? name : nil
        ctx.callable.returnType = .void
        ctx.callable.objectType = name
        ctx.callable.selfType = selfType
        ctx.callable.selfMode = .initializing
        ctx.callable.isInsideIsolatedObject = def.isIsolated
        ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
        ctx.callable.currentMethodVisibility = nil
        ctx.callable.enclosingLocalSelfContext = false
        ctx.flow.resetForCallable()
        ctx.lastExprProvenance = .empty
        ctx.callable.lifetime = nil
        ctx.callable.isInStructDeinit = false
        ctx.callable.isInComptimeBlockOrExpr = false
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : initDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        configureAdaptsCallableContext(
            annotations: initDef.annotations,
            baseEffects: initDef.annotations.sideEffects ?? ctx.callable.allowedEffects,
            collector: nil,
            ctx: &ctx
        )
        try validatePureSignature(params: initDef.params, context: displayName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = paramsHavePurityViolation(initDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.abstractTypespecMethodCalls = []
        if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
        try checkCallableParamDefaults(
            params: initDef.params,
            displayName: displayName,
            ctx: &ctx
        )
        ctx.callable.isCheckingAdaptsDefaultExpression = false
        if !def.typeParams.isEmpty && (containsComptimeControlFlow(initDef.body) || containsComptimeControlFlow(initDef.whereDecls)) {
            recordAdaptsTemplateSyntaxIfNeeded(
                templateKey: "objInit:\(name)",
                annotations: initDef.annotations,
                body: initDef.body,
                whereDecls: initDef.whereDecls,
                ctx: ctx
            )
            return nil
        }
        let defaultInitFields = Set(def.fields.filter { $0.defaultValue != nil }.map(\.name))
        let initStateVal = InitDefiniteState(
            objectName: name,
            allFieldNames: def.fields.map(\.name),
            definitelyInitialized: defaultInitFields,
            maybeAssignedLetFields: []
        )
        let (loweredInitBody, finalInitState) = try checkCallableBody(
            body: initDef.body,
            whereDecls: initDef.whereDecls,
            displayName: displayName,
            params: initDef.params,
            returnType: .void,
            initState: initStateVal,
            selfMode: .initializing,
            discardEmittedWhereDecls: !def.typeParams.isEmpty,
            enforceReturn: false,
            ctx: &ctx
        )
        if !def.typeParams.isEmpty && !ctx.callable.abstractTypespecMethodCalls.isEmpty {
            try sanitizeGenericObjectInitTemplate(
                objectName: name,
                targetCalls: ctx.callable.abstractTypespecMethodCalls,
                ctx: &ctx
            )
        }
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: initDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
        )
        if !branchAlwaysExits(loweredInitBody), let missing = finalInitState?.firstUninitializedField() {
            throw LilaCompileError.uninitializedField(type: name, field: missing)
        }
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: eraseParams(initDef.params, env: ctx.program.env),
            body: loweredInitBody
        )
    }

    private static func checkObjectDeinit(
        def: CheckedObjectDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectDeinit? {
        guard let deinitDef = def.deinitDecl else { return nil }
        let displayName = "\(name).deinit"
        let deinitKey = "deinit:\(def.callGraphID)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        ctx.callable.allowedWarnings = savedMemberAllow.union(deinitDef.annotations.allowedWarnings)
        defer { ctx.callable.allowedWarnings = savedMemberAllow }
        ctx.callable.key = deinitKey
        ctx.callable.isInsideSyncContext = false
        ctx.callable.syncObjectName = nil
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
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : deinitDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        if !def.typeParams.isEmpty && (containsComptimeControlFlow(deinitDef.body) || containsComptimeControlFlow(deinitDef.whereDecls)) {
            return nil
        }
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = true
        let (loweredDeinitBody, _) = try checkCallableBody(
            body: deinitDef.body,
            whereDecls: deinitDef.whereDecls,
            displayName: displayName,
            params: [],
            returnType: .void,
            selfMode: .deinitializing,
            discardEmittedWhereDecls: !def.typeParams.isEmpty,
            enforceReturn: false,
            ctx: &ctx
        )
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: deinitDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
        )
        return LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
    }

    static func checkObjectMethod(
        _ rawMethod: LilaObjectMethod,
        def: CheckedObjectDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod? {
        guard let methodDef = def.methods[rawMethod.name] else { return nil }
        let isGenericMethod = !methodDef.typeParams.isEmpty
        let displayName = "\(name).\(methodDef.name)"
        if methodDef.isConsuming && def.isSynchronized {
            throw LilaCompileError.synchronizedObjectError(
                "consuming 'take fn' method '\(methodDef.name)' cannot be declared on synchronized object '\(name)'"
            )
        }
        let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        let savedActiveTypeParams = ctx.callable.activeTypeParams
        let savedLocalTypeParams = ctx.callable.localTypeParams
        ctx.callable.allowedWarnings = savedMemberAllow.union(methodDef.annotations.allowedWarnings)
        if isGenericMethod { ctx.bindTypeParams(methodDef.typeParams) }
        defer {
            ctx.callable.allowedWarnings = savedMemberAllow
            ctx.callable.activeTypeParams = savedActiveTypeParams
            ctx.callable.localTypeParams = savedLocalTypeParams
        }
        ctx.callable.key = methodKey
        ctx.callable.isInsideSyncContext = def.isSynchronized
        ctx.callable.syncObjectName = def.isSynchronized ? name : nil
        ctx.callable.returnType = methodDef.returnType
        ctx.callable.objectType = name
        ctx.callable.selfType = selfType
        ctx.callable.selfMode = methodDef.isConsuming ? .consuming : (methodDef.isMutating ? .mutating : .readOnly)
        if methodDef.isConsuming, let explicitLifetime = methodDef.annotations.lifetime {
            for src in explicitLifetime where src.paramName == "self" && !src.isCopy {
                throw LilaCompileError.pointerError(
                    "consuming 'take fn' method '\(displayName)' cannot use '@lifetime(\(src.description))'; use '@lifetime(copy self)' if returning a copied local provenance"
                )
            }
        }
        ctx.callable.isInsideIsolatedObject = def.isIsolated
        ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
        ctx.callable.currentMethodVisibility = methodDef.visibility
        ctx.callable.enclosingLocalSelfContext = false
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
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : methodDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        configureAdaptsCallableContext(
            annotations: methodDef.annotations,
            baseEffects: methodDef.annotations.sideEffects ?? ctx.callable.allowedEffects,
            collector: nil,
            ctx: &ctx
        )
        try validatePureSignature(params: methodDef.params, context: displayName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.methodMutatedSelf = false
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = methodDef.isMutating || paramsHavePurityViolation(methodDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        ctx.callable.abstractTypespecMethodCalls = []
        if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
        try checkCallableParamDefaults(
            params: methodDef.params,
            displayName: displayName,
            allowObjectWhereScope: methodDef.visibility == .isolated ? name : nil,
            ctx: &ctx
        )
        ctx.callable.isCheckingAdaptsDefaultExpression = false
        if (!def.typeParams.isEmpty || isGenericMethod)
            && (containsComptimeControlFlow(methodDef.body) || containsComptimeControlFlow(methodDef.whereDecls)) {
            recordAdaptsTemplateSyntaxIfNeeded(
                templateKey: "objMethod:\(name).\(methodDef.name)",
                annotations: methodDef.annotations,
                body: methodDef.body,
                whereDecls: methodDef.whereDecls,
                ctx: ctx
            )
            return nil
        }
        if isGenericMethod {
            ctx.callable.isCheckingAbstractComptimeFunction = methodDef.params.contains(where: \.isComptime)
        }
        let (loweredBody, _) = try checkCallableBody(
            body: methodDef.body,
            whereDecls: methodDef.whereDecls,
            displayName: displayName,
            params: methodDef.params,
            returnType: methodDef.returnType,
            selfMode: ctx.callable.selfMode,
            bindComptimeTypeParams: methodDef.typeParams,
            forbidComptimeParamIsolation: isGenericMethod,
            discardEmittedWhereDecls: !def.typeParams.isEmpty || isGenericMethod,
            ctx: &ctx
        )
        if (!def.typeParams.isEmpty || isGenericMethod) && !ctx.callable.abstractTypespecMethodCalls.isEmpty {
            try sanitizeGenericObjectMethodTemplate(
                objectName: name,
                methodName: methodDef.name,
                targetCalls: ctx.callable.abstractTypespecMethodCalls,
                ctx: &ctx
            )
        }
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: methodDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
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
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        }
        if isGenericMethod { return nil }
        return LilaObjectMethod(
            annotations: methodDef.annotations,
            visibility: methodDef.visibility,
            receiverKind: methodDef.receiverKind,
            name: methodDef.name,
            params: eraseParams(methodDef.params, env: ctx.program.env),
            returnType: ctx.program.env.eraseToRuntimeType(methodDef.returnType),
            body: loweredBody
        )
    }

    private static func checkStaticMember(
        _ rawMethod: LilaObjectMethod,
        owner: Any,
        name: String,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod? {
        let ownerCallGraphID: String
        let staticMethod: LilaObjectMethod?
        if let def = owner as? CheckedObjectDef {
            ownerCallGraphID = name
            staticMethod = def.staticMethods[rawMethod.name]
        } else if let def = owner as? CheckedUnionDef {
            ownerCallGraphID = name
            staticMethod = def.staticMethods[rawMethod.name]
        } else {
            return nil
        }
        guard let method = staticMethod else { return nil }
        if method.isStaticConstant {
            let value = try checkStaticConstant(
                method: method,
                ownerName: ownerCallGraphID,
                typeIsPure: typeIsPure,
                ctx: &ctx
            )
            return LilaObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                receiverKind: .readOnly,
                name: method.name,
                params: [],
                returnType: ctx.program.env.eraseToRuntimeType(method.returnType),
                isSingleExprBody: true,
                body: [.returnStmt(value)],
                docComment: method.docComment,
                isStatic: true,
                isStaticConstant: true
            )
        }
        let canonical = staticFunctionCanonicalName(ownerCallGraphID: ownerCallGraphID, member: method.name)
        if let sig = ctx.program.env.lookupFunctionByCanonical(canonical) {
            ctx.program.env.scopes[ctx.program.env.scopes.count - 1].functions[canonical] = sig
        }
        let lowered = try checkFuncDeclStmt(
            visibility: .private,
            isComptime: false,
            name: canonical,
            body: method.body,
            whereDecls: method.whereDecls,
            ctx: &ctx
        )
        guard case .funcDecl(_, let annotations, _, _, _, let params, let returnType, _, let body, _)? = lowered else {
            return nil
        }
        _ = (name, defaultEffects, typeIsPure)
        return LilaObjectMethod(
            annotations: annotations,
            visibility: method.visibility,
            receiverKind: .readOnly,
            name: method.name,
            params: params,
            returnType: returnType,
            isSingleExprBody: method.isSingleExprBody,
            body: body,
            docComment: method.docComment,
            isStatic: true,
            typeParams: method.typeParams
        )
    }

    private static func checkObjectOperator(
        _ rawOp: LilaOperatorDecl,
        def: CheckedObjectDef,
        name: String,
        selfType: LilaType,
        defaultEffects: LilaEffectSet,
        typeIsPure: Bool,
        combinedUsedEffects: inout LilaEffectSet,
        combinedViolatesPurity: inout Bool,
        combinedInvokedEffectAgnosticRequirement: inout Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod? {
        let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
        guard let opDef = def.operators[key] else { return nil }
        let displayName = "\(name).operator \(opDef.op.rawValue)"
        let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
        let savedMemberAllow = ctx.callable.allowedWarnings
        ctx.callable.allowedWarnings = savedMemberAllow.union(opDef.annotations.allowedWarnings)
        defer { ctx.callable.allowedWarnings = savedMemberAllow }
        ctx.callable.key = opKey
        ctx.callable.isInsideSyncContext = false
        ctx.callable.syncObjectName = nil
        ctx.callable.returnType = opDef.returnType
        ctx.callable.objectType = name
        ctx.callable.selfType = selfType
        ctx.callable.selfMode = nil
        ctx.callable.isInsideIsolatedObject = def.isIsolated
        ctx.callable.allowLinkInCurrentTypeDecl = def.isIsolated
        ctx.callable.currentMethodVisibility = nil
        ctx.callable.enclosingLocalSelfContext = false
        ctx.flow.resetForCallable()
        ctx.lastExprProvenance = .empty
        ctx.callable.lifetime = nil
        ctx.callable.isInStructDeinit = false
        ctx.callable.isInComptimeBlockOrExpr = false
        ctx.callable.allowImmediateCompileError = false
        ctx.callable.allowedEffects = typeIsPure ? .pure : opDef.annotations.effectiveEffects(default: defaultEffects)
        ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
        configureAdaptsCallableContext(
            annotations: opDef.annotations,
            baseEffects: opDef.annotations.sideEffects ?? ctx.callable.allowedEffects,
            collector: nil,
            ctx: &ctx
        )
        try validatePureSignature(params: opDef.params, context: displayName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        if !def.typeParams.isEmpty && (containsComptimeControlFlow(opDef.body) || containsComptimeControlFlow(opDef.whereDecls)) {
            recordAdaptsTemplateSyntaxIfNeeded(
                templateKey: "objOp:\(name).\(opDef.op.mangledName)",
                annotations: opDef.annotations,
                body: opDef.body,
                whereDecls: opDef.whereDecls,
                ctx: ctx
            )
            return nil
        }
        ctx.callable.usedEffects = .pure
        ctx.callable.invokedEffectAgnosticRequirement = false
        ctx.callable.violatesPurity = paramsHavePurityViolation(opDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        let (loweredBody, _) = try checkCallableBody(
            body: opDef.body,
            whereDecls: opDef.whereDecls,
            displayName: displayName,
            params: opDef.params,
            returnType: opDef.returnType,
            discardEmittedWhereDecls: !def.typeParams.isEmpty,
            ctx: &ctx
        )
        recordMemberEffectsAndCheckStrictness(
            displayName: displayName,
            annotations: opDef.annotations,
            combinedUsedEffects: &combinedUsedEffects,
            combinedViolatesPurity: &combinedViolatesPurity,
            combinedInvokedEffectAgnosticRequirement: &combinedInvokedEffectAgnosticRequirement,
            ctx: &ctx
        )
        guard def.typeParams.isEmpty else { return nil }
        return lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.program.env, checkedBody: loweredBody)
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
        let params: [LilaParam]
        let selfParam: LilaParam
        if opDef.params.count == 1 {
            selfParam = opDef.params[0]
            params = []
        } else {
            let selfIdx = (opDef.params[0].type == selfType) ? 0 : 1
            let otherIdx = 1 - selfIdx
            selfParam = opDef.params[selfIdx]
            let otherParam = opDef.params[otherIdx]
            params = [LilaParam(name: otherParam.name, type: env.eraseToRuntimeType(otherParam.type))]
        }
        let prefix: LilaStmt = .varDecl(name: selfParam.name, type: erasedSelf, value: .selfRef)
        return LilaObjectMethod(
            annotations: opDef.annotations,
            visibility: opDef.visibility,
            receiverKind: .readOnly,
            name: methodName,
            params: params,
            returnType: erasedRet,
            body: [prefix] + checkedBody
        )
    }

    static func objectOperatorMethodName(op: LilaOperatorSymbol, arity: Int) -> String {
        "__op_\(op.mangledName)_\(arity)"
    }

    /// Applies the isolated-object/link context for a struct deinit body, including
    /// structs declared inside an isolated object's `where` clause (and monomorphized
    /// instantiations carrying link type arguments).
    static func configureStructDeinitIsolatedLinkContext(
        isIsolatedWhere: Bool,
        typeArgs: [LilaType] = [],
        ctx: inout CheckContext
    ) {
        let allowLink = isIsolatedWhere || typeArgs.contains {
            containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        }
        ctx.callable.isInsideIsolatedObject = ctx.callable.isInsideIsolatedObject || allowLink
        ctx.callable.allowLinkInCurrentTypeDecl = ctx.callable.allowLinkInCurrentTypeDecl || allowLink
    }

    private static func unwrapPointerLocalComposites(_ type: LilaType) -> LilaType {
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        return base
    }

    private static func unwrapAliasesAndLocalComposites(_ type: LilaType, env: LilaTypeEnv) -> LilaType {
        var base = unwrapPointerLocalComposites(type)
        var visited = Set<String>()
        while case .custom(let aliasName) = base,
              visited.insert(aliasName).inserted,
              let resolved = env.lookupTypeAlias(aliasName) {
            base = unwrapPointerLocalComposites(resolved)
        }
        return base
    }

    static func conformsToContiguous(_ type: LilaType, mutable: Bool, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, ctx: ctx) != nil {
            return false
        }
        return conformsToContiguousIgnoringSync(type, mutable: mutable, ctx: ctx)
    }

    static func conformsToContiguousIgnoringSync(_ type: LilaType, mutable: Bool, ctx: CheckContext) -> Bool {
        let base = unwrapPointerLocalComposites(type)
        let targetSpec = mutable ? LilaStdlibNames.mutContiguous : LilaStdlibNames.contiguous
        if case .custom(let name) = base, let boundOpt = ctx.callable.activeTypeParams[name], let bound = boundOpt {
            func exprImplies(_ expr: LilaTypespecExpr, visited: Set<String> = []) -> Bool {
                switch expr {
                case .named(let sName, _):
                    if sName == targetSpec { return true }
                    guard !visited.contains(sName),
                          let def = ctx.program.env.lookupTypespec(sName),
                          let body = def.body else {
                        return false
                    }
                    var nextVisited = visited
                    nextVisited.insert(sName)
                    return exprImplies(body, visited: nextVisited)
                case .intersection(let l, let r):
                    return exprImplies(l, visited: visited) || exprImplies(r, visited: visited)
                case .behavioral, .union, .callable:
                    return false
                }
            }
            return exprImplies(bound)
        }
        return !findConformanceTypeArgs(of: base, to: targetSpec, ctx: ctx).isEmpty
    }

    static func iteratorItemType(for type: LilaType, ctx: CheckContext) -> LilaType? {
        let base = unwrapAliasesAndLocalComposites(type, env: ctx.program.env)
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
                case .behavioral, .union, .callable:
                    return nil
                }
            }
            return extractItem(from: bound, visited: [])
        }
        return findConformanceTypeArgs(of: base, to: LilaStdlibNames.iterator, ctx: ctx).first?.first
    }

    private static func matchesStructuralCountSignature(_ method: LilaObjectMethod) -> Bool {
        method.params.isEmpty && method.returnType == .int64
    }

    private static func matchesStructuralGetSignature(_ method: LilaObjectMethod) -> Bool {
        method.params.count == 1 && method.params[0].type == .int64 && method.returnType != .void
    }

    private static func hasAccessibleStructuralCountAndGet(
        methods: [String: LilaObjectMethod],
        ownerName: String,
        ctx: CheckContext
    ) -> Bool {
        func isAccessible(_ method: LilaObjectMethod) -> Bool {
            method.visibility != .private || ctx.callable.objectType == ownerName
        }
        guard let countMethod = methods["count"], isAccessible(countMethod),
              matchesStructuralCountSignature(countMethod),
              let getMethod = methods["get"], isAccessible(getMethod),
              matchesStructuralGetSignature(getMethod) else {
            return false
        }
        return true
    }

    static func hasStructuralCountAndGet(_ type: LilaType, ctx: inout CheckContext) throws -> Bool {
        let base = unwrapAliasesAndLocalComposites(type, env: ctx.program.env)
        if isAbstractType(base, ctx: ctx) {
            let caps = capabilities(for: base, ctx: ctx)
            let hasCount = caps.methods["count"]?.contains(where: { matchesStructuralCountSignature($0) }) ?? false
            let hasGet = caps.methods["get"]?.contains(where: { matchesStructuralGetSignature($0) }) ?? false
            return hasCount && hasGet
        }
        if let objDef = try lookupCheckedObject(for: base, ctx: &ctx) {
            return hasAccessibleStructuralCountAndGet(methods: objDef.methods, ownerName: objDef.name, ctx: ctx)
        }
        if let uInfo = try lookupCheckedUnionInfo(for: base, ctx: &ctx) {
            return hasAccessibleStructuralCountAndGet(methods: uInfo.def.methods, ownerName: uInfo.def.name, ctx: ctx)
        }
        return false
    }

}
