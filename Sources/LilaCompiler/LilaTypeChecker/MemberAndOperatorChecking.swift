// MemberAndOperatorChecking.swift
//
// Member access, method call checking, array literals, `reflect` descriptors,
// and custom unary/binary operator lookup and lowering for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    static func checkMemberAccessExpr(
        targetExpr: LilaExpr,
        member: String,
        fullExpr: LilaExpr,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if let captured = try checkCapturedMemberPath(fullExpr: fullExpr, expectedType: expectedType, ctx: &ctx) {
            return captured
        }
        if case .variable(let numericTypeName) = targetExpr,
           ctx.program.env.lookupVariable(numericTypeName) == nil {
            if let numeric = builtInNumericConstant(typeName: numericTypeName, member: member)
                ?? abstractNumericConstant(typeName: numericTypeName, member: member, ctx: ctx) {
                return (numeric.expr, numeric.type, nil)
            }
            if ctx.callable.activeTypeParams[numericTypeName] != nil,
               let abstractMember = abstractStaticMember(
                   typeName: numericTypeName,
                   member: member,
                   ctx: ctx
               ) {
                if abstractMember.isStaticConstant {
                    return (
                        .memberAccess(target: targetExpr, member: member),
                        abstractMember.returnType,
                        nil
                    )
                }
                let fnType = LilaType.function(
                    params: abstractMember.params.map {
                        LilaFunctionParam(type: $0.type, isTake: $0.isTake)
                    },
                    returnType: abstractMember.returnType,
                    effects: abstractMember.annotations.effectiveEffects(default: .unannotatedDefault)
                )
                return (.memberAccess(target: targetExpr, member: member), fnType, nil)
            }
            if let staticOwner = try resolveStaticOwner(targetExpr, ctx: &ctx),
               let memberRes = try staticMember(member, in: staticOwner, ctx: ctx) {
                try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
                if memberRes.method.isStaticConstant {
                    try requireStaticConstantOwnerResolved(owner: staticOwner, ctx: ctx)
                    return (
                        .variable(memberRes.constantCanonical),
                        memberRes.method.returnType,
                        nil
                    )
                }
                return try checkResolvedStaticFunctionValue(
                    member: memberRes,
                    owner: staticOwner,
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }
            if ctx.callable.activeTypeParams[numericTypeName] != nil {
                throw LilaCompileError.undefinedMember(type: numericTypeName, member: member)
            }
        }
        if case .variable(let typeName) = targetExpr,
           ctx.program.env.lookupVariable(typeName) == nil,
           ctx.program.env.lookupFunctionOrAlias(typeName) == nil,
           let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
            guard let variant = uDef.variants.first(where: { $0.name == member }) else {
                throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: member)
            }
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: aliasTypeArgs,
                args: [],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)
        }
        if case .selfRef = targetExpr {
            return try checkSelfMemberAccess(member: member, ctx: &ctx)
        }
        ctx.lastExprProvenance = .empty
        ctx.lastExprDerivedThroughLink = false
        let targetIsPathSegment: Bool = {
            switch targetExpr {
            case .variable, .memberAccess: return true
            default: return false
            }
        }()
        let savedMemberBaseFlag = ctx.isCheckingMemberAccessBase
        ctx.isCheckingMemberAccessBase = targetIsPathSegment
        let loweredTarget: LilaExpr
        let rawTargetType: LilaType
        let targetIsolation: IsolationOrigin?
        do {
            defer { ctx.isCheckingMemberAccessBase = savedMemberBaseFlag }
            (loweredTarget, rawTargetType, targetIsolation) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
        }
        let targetProvenance = ctx.lastExprProvenance
        let targetDerivedThroughLink = ctx.lastExprDerivedThroughLink
        if !ctx.isCheckingMemberAccessBase {
            if let accessPath = resolveAccessPath(for: fullExpr, ctx: ctx) {
                try checkBorrowLocks(accessing: accessPath, through: fullExpr, isWrite: false, ctx: ctx)
            }
            if rawTargetType.pointerKind?.isLink == true || pathTraversesLinkPtr(fullExpr, ctx: ctx) != nil {
                try checkBorrowLocks(accessing: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), through: fullExpr, isWrite: false, ctx: ctx)
            }
        }
        let targetType = unwrapPointerPointee(rawTargetType)
        let readOnlyBase: Bool = {
            if isAutoBorrowedReadOnlyParamPath(targetExpr, ctx: ctx) {
                return true
            }
            if case .pointer(let pk, _) = rawTargetType, !pk.isMutable {
                return true
            }
            return isPathThroughDeeplyImmutablePointer(targetExpr, ctx: ctx)
        }()
        let isBorrowBase: Bool = {
            if case .pointer(let pk, _) = rawTargetType, pk.isLocal {
                return true
            }
            return readOnlyBase
        }()
        func projectedFieldType(_ rawFieldType: LilaType) -> (type: LilaType, downgradedFromLink: Bool) {
            if readOnlyBase, case .pointer(.local(isMutable: true), let pointee) = rawFieldType {
                return (.pointer(.local(isMutable: false), pointee), false)
            }
            if isBorrowBase, case .pointer(.multiple(isMutable: true), let pointee) = rawFieldType {
                return (.pointer(.local(isMutable: false), pointee), true)
            }
            return (rawFieldType, false)
        }
        func setMemberProvenance(for fieldType: LilaType, downgradedFromLink: Bool) {
            let fieldHasLink = containsLinkPtr(fieldType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
            ctx.lastExprDerivedThroughLink = downgradedFromLink
                || targetDerivedThroughLink
                || (rawTargetType.pointerKind?.isLink == true)
                || fieldHasLink
            if downgradedFromLink {
                var prov = targetProvenance.downgradedToRead()
                if let p = resolveAccessPath(for: targetExpr, ctx: ctx) {
                    if case .pointer(.local(isMutable: true), _) = rawTargetType {
                        prov.cursorLocks = mergeProvenanceRoots(prov.cursorLocks + [ProvenanceRoot(path: p, mode: .read)])
                    } else if prov.isEmpty {
                        prov.inherited = mergeProvenanceRoots(prov.inherited + [ProvenanceRoot(path: p, mode: .read)])
                    }
                }
                ctx.lastExprProvenance = prov
                return
            }
            if containsLocalType(fieldType, ctx: ctx) {
                if !targetProvenance.isEmpty {
                    ctx.lastExprProvenance = targetProvenance
                } else if let p = resolveAccessPath(for: targetExpr, ctx: ctx) {
                    let mode: BorrowLockMode = containsMutableLocal(fieldType, ctx: ctx) ? .exclusive : .read
                    ctx.lastExprProvenance = TwoComponentProvenance(inherited: [ProvenanceRoot(path: p, mode: mode)])
                } else {
                    ctx.lastExprProvenance = .empty
                }
            } else {
                ctx.lastExprProvenance = .empty
            }
        }
        func buildMemberExpr(downgradedFromLink: Bool) -> LilaExpr {
            let accessExpr: LilaExpr = .memberAccess(target: loweredTarget, member: member)
            return downgradedFromLink
                ? .convertPointer(kind: .local(isMutable: false), expr: accessExpr)
                : accessExpr
        }
        func buildMemberResult(fieldType: LilaType) -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
            let (effectiveFieldType, downgradedFromLink) = projectedFieldType(fieldType)
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(effectiveFieldType, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: effectiveFieldType, downgradedFromLink: downgradedFromLink)
            return (buildMemberExpr(downgradedFromLink: downgradedFromLink), effectiveFieldType, fieldIso)
        }
        if case .tuple = targetType {
            let fieldType = try tupleElementType(targetType, member: member)
            return buildMemberResult(fieldType: fieldType)
        }
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            guard let fieldCap = caps.fields[member] else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            return buildMemberResult(fieldType: fieldCap.type)
        }
        if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
            if structDef.callableInfo != nil {
                if case .variable("__closure_self") = targetExpr {
                    // Internal field load inside synthesized __call body.
                } else {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
                }
            }
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            return buildMemberResult(fieldType: fieldDef.type)
        } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            if fieldDef.visibility == .isolated {
                throw isolatedFieldAccessError(target: targetExpr, objName: objDef.name, fieldName: member, ctx: ctx)
            } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
            }
            return buildMemberResult(fieldType: fieldDef.type)
        } else {
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
        }
    }

    private static func checkCapturedMemberPath(
        fullExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? {
        guard !ctx.closureCapturedPaths.isEmpty,
              let segs = extractCapturePathSegments(fullExpr),
              let (synName, synType, remaining) = resolveCapturedPathExpr(segs, ctx: ctx) else {
            return nil
        }
        if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(synName) {
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: synName)
            _ = binding
        }
        if remaining.isEmpty {
            return (.variable(synName), synType, nil)
        }
        var rebuilt: LilaExpr = .variable(synName)
        for rem in remaining {
            rebuilt = .memberAccess(target: rebuilt, member: rem)
        }
        return try checkExprFull(rebuilt, expectedType: expectedType, ctx: &ctx)
    }

    private static func checkSelfMemberAccess(
        member: String,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if ctx.callable.selfMode == nil && ctx.callable.enclosingLocalSelfContext {
            throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
            )
        }
        if ctx.callable.selfMode == nil && ctx.callable.scopeDepth != nil && ctx.callable.selfType != nil {
            throw LilaCompileError.closureError(
                "'self' is used in the closure or nested function but not in its capture list"
            )
        }
        guard let selfType = ctx.callable.selfType, ctx.callable.selfMode != nil else {
            throw LilaCompileError.selfOutsideObject
        }
        if ctx.callable.selfMode == .consuming && ctx.flow.movedVariables.contains(selfMoveKey) {
            throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
        }
        if case .tuple = selfType {
            let fieldType = try tupleElementType(selfType, member: member)
            return (.memberAccess(target: .selfRef, member: member), fieldType, nil)
        }
        if let structDef = try lookupCheckedStruct(for: selfType, ctx: &ctx) {
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: selfType.descriptionName, member: member)
            }
            let origin: IsolationOrigin? = (ctx.callable.isInStructDeinit && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx))
                ? IsolationOrigin(objectName: structDef.name, fieldName: member, pathDescription: "self.\(member)")
                : nil
            return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
        } else if let objDef = try lookupCheckedObject(for: selfType, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: selfType.descriptionName, member: member)
            }
            if let initState = ctx.flow.initState, !initState.definitelyInitialized.contains(member) {
                throw LilaCompileError.uninitializedField(type: initState.objectName, field: member)
            }
            let fieldContainsLink = containsLinkPtr(
                fieldDef.type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams
            ) != nil
            let needsIsoOrigin = fieldDef.visibility == .isolated
                && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                && !(objDef.isIsolated && !isNonCopyable(fieldDef.type, ctx: ctx) && fieldContainsLink)
            let origin: IsolationOrigin? = needsIsoOrigin
                ? IsolationOrigin(objectName: objDef.name, fieldName: member, pathDescription: "self.\(member)")
                : nil
            ctx.lastExprDerivedThroughLink = fieldContainsLink
            return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
        } else {
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: selfType.descriptionName)
        }
    }

    static func checkMethodCallExpr(
        targetExpr: LilaExpr,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        explicitMethodTypeArgs: [LilaType]? = nil,
        preCheckedTarget: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?, provenance: TwoComponentProvenance)? = nil,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedArgProvenances: [TwoComponentProvenance]? = nil,
        invocationCaptureBox: InvocationMethodCaptureBox? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if preCheckedTarget == nil,
           case .variable(let targetName) = targetExpr,
           targetName == "Debug",
           ctx.program.env.lookupVariable(targetName) == nil,
           ctx.program.env.lookupFunctionOrAlias(targetName) == nil,
           resolveUnionReference(targetName, ctx: ctx) == nil {
            return try checkDebugBuiltinMethodCall(methodName: methodName, args: args, ctx: &ctx)
        }
        if preCheckedTarget == nil,
           case .variable(let typeName) = targetExpr,
           ctx.program.env.lookupVariable(typeName) == nil {
            if ctx.callable.activeTypeParams[typeName] != nil,
               let abstractMember = abstractStaticMember(
                   typeName: typeName,
                   member: methodName,
                   ctx: ctx
               ) {
                if abstractMember.isStaticConstant {
                    throw LilaCompileError.undefinedMember(type: typeName, member: methodName)
                }
                return try checkAbstractStaticMethodCall(
                    targetName: typeName,
                    method: abstractMember,
                    methodName: methodName,
                    args: args,
                    expectedType: expectedType,
                    explicitMethodTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
            }
            if let staticOwner = try resolveStaticOwner(targetExpr, ctx: &ctx),
               let memberRes = try staticMember(methodName, in: staticOwner, ctx: ctx),
               !memberRes.method.isStaticConstant {
                try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
                return try checkResolvedStaticFunctionCall(
                    member: memberRes,
                    owner: staticOwner,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrHint,
                    explicitTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
            }
            if ctx.callable.activeTypeParams[typeName] != nil {
                throw LilaCompileError.undefinedMember(type: typeName, member: methodName)
            }
        }
        if preCheckedTarget == nil,
           case .variable(let typeName) = targetExpr,
           ctx.program.env.lookupVariable(typeName) == nil,
           ctx.program.env.lookupFunctionOrAlias(typeName) == nil,
           let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
            guard let variant = uDef.variants.first(where: { $0.name == methodName }) else {
                throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: methodName)
            }
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: aliasTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)
        }
        if case .selfRef = targetExpr,
           ctx.flow.initState != nil,
           let selfType = ctx.callable.selfType,
           let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
           objDef.methods[methodName] == nil,
           let fieldType = try? functionFieldType(of: selfType, member: methodName, target: .selfRef, ctx: &ctx),
           fieldType.functionSignature != nil {
            return try checkExprFull(
                .callValue(callee: .memberAccess(target: .selfRef, member: methodName), args: args),
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        let defaultFallbackSnapshot = ctx.captureSpeculativeState()
        let loweredTarget: LilaExpr
        let rawTargetType: LilaType
        let receiverProvenance: TwoComponentProvenance
        var deferredTakeReceiver: (innerExpr: LilaExpr, checkedInner: LilaExpr, innerType: LilaType, innerProv: TwoComponentProvenance, saved: SpeculativeStateSnapshot)? = nil
        if let preT = preCheckedTarget {
            loweredTarget = preT.expr
            rawTargetType = preT.type
            receiverProvenance = preT.provenance
        } else if case .take(let innerExpr) = targetExpr {
            let saved = ctx.captureSpeculativeState()
            ctx.lastExprProvenance = .empty
            let (lt, rt) = try checkExpr(innerExpr, expectedType: nil, ctx: &ctx)
            let prov = ctx.lastExprProvenance
            loweredTarget = lt
            rawTargetType = rt
            receiverProvenance = prov
            deferredTakeReceiver = (innerExpr, lt, rt, prov, saved)
        } else {
            ctx.lastExprProvenance = .empty
            let (lt, rt) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            loweredTarget = lt
            rawTargetType = rt
            receiverProvenance = ctx.lastExprProvenance
        }
        let targetType = unwrapPointerPointee(rawTargetType)

        func finalizeNonConsumingTakeIfNeeded() throws -> (expr: LilaExpr, type: LilaType, prov: TwoComponentProvenance) {
            if let deferred = deferredTakeReceiver {
                ctx.restoreSpeculativeState(deferred.saved)
                ctx.lastExprProvenance = .empty
                let (lt, rt) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
                return (lt, rt, ctx.lastExprProvenance)
            }
            return (loweredTarget, rawTargetType, receiverProvenance)
        }

        // 0. Compile-time reflection descriptor methods
        if case .reflectDescriptor(let rType) = targetType {
            let (lt, _, _) = try finalizeNonConsumingTakeIfNeeded()
            guard ctx.callable.isInComptimeContext else {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "reflection descriptor '\(rType.descriptionName)' cannot be used outside 'comptime'"
                )
            }
            let (e, t) = try checkReflectDescriptorMethod(
                rType,
                targetExpr: lt,
                method: methodName,
                args: args,
                ctx: &ctx
            )
            return (e, t, nil)
        }

        // 0b. Phase 1 scoped callback slicing: `withSlice(start, end, body)` and `withMutSlice(start, end, body)`
        if (methodName == "withSlice" || methodName == "withMutSlice"),
           case .generic(let baseName, let typeArgs) = targetType,
           (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
           let elemType = typeArgs.first {
            let (lt, _, _) = try finalizeNonConsumingTakeIfNeeded()
            return try checkWithSliceMethodCall(
                targetExpr: targetExpr,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                targetType: targetType,
                elemType: elemType,
                loweredTarget: lt,
                ctx: &ctx
            )
        }

        // 1. Abstract type parameter / associated type method call
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            let selected = caps.methods[methodName].flatMap {
                selectAbstractRequirementMethod($0, explicitTypeArgs: explicitMethodTypeArgs)
            }
            let isConsumingCall = selected?.isConsuming == true
            let (effLowered, effRawType, effProv) = isConsumingCall
                ? (loweredTarget, rawTargetType, receiverProvenance)
                : try finalizeNonConsumingTakeIfNeeded()
            return try checkAbstractTypeMethodCall(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: effRawType,
                targetType: targetType,
                loweredTarget: effLowered,
                args: args,
                expectedType: expectedType,
                explicitMethodTypeArgs: explicitMethodTypeArgs,
                preCheckedArgs: preCheckedArgs,
                preCheckedArgProvenances: preCheckedArgProvenances,
                receiverProvenance: effProv,
                invocationCaptureBox: invocationCaptureBox,
                ctx: &ctx
            )
        }

        // 2. Concrete or generic object own method
        if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx), let method = objDef.methods[methodName] {
            var effectiveMethod = method
            var genericCallTypeArgs: [LilaType]? = nil
            var effectivePreCheckedArgs = preCheckedArgs
            var effectivePreCheckedProvs = preCheckedArgProvenances
            if method.typeParams.isEmpty, let explicit = explicitMethodTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: "\(targetType.descriptionName).\(methodName)",
                    expected: 0,
                    actual: explicit.count
                )
            }
            let (effLowered, effRawType, effProv) = method.isConsuming
                ? (loweredTarget, rawTargetType, receiverProvenance)
                : try finalizeNonConsumingTakeIfNeeded()
            if !method.typeParams.isEmpty {
                let prep = try prepareGenericMethodCall(
                    method: method,
                    methodName: methodName,
                    args: args,
                    expectedType: expectedType,
                    ownerType: targetType,
                    owner: .object(objDef),
                    explicitTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
                effectiveMethod = prep.method
                genericCallTypeArgs = prep.abstractTypeArgs
                if let pre = prep.preCheckedArgs { effectivePreCheckedArgs = pre }
                if let prov = prep.preCheckedProvenances { effectivePreCheckedProvs = prov }
            }
            return try checkConcreteObjectMethodCall(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: effRawType,
                targetType: targetType,
                loweredTarget: effLowered,
                args: args,
                objDef: objDef,
                method: effectiveMethod,
                preCheckedArgs: effectivePreCheckedArgs,
                preCheckedArgProvenances: effectivePreCheckedProvs,
                receiverProvenance: effProv,
                genericMethodCallTypeArgs: genericCallTypeArgs,
                invocationCaptureBox: invocationCaptureBox,
                ctx: &ctx
            )
        }

        // 2b. Reject method/internal calls (such as `.__call`) on unboxed callables.
        if let info = unboxedCallableInfo(for: targetType, env: ctx.program.env) {
            let displaySig = LilaType.function(
                params: info.params,
                returnType: info.returnType,
                effects: info.effects
            ).descriptionName
            throw LilaCompileError.undefinedMember(type: displaySig, member: methodName)
        }

        // 2c. Field holding a function or Callable value: `obj.callback(args)`
        if let fieldType = try functionFieldType(of: targetType, member: methodName, target: targetExpr, ctx: &ctx) {
            let fieldBase = fieldType.pointeeType ?? fieldType
            let isCallableField: Bool
            if fieldBase.functionSignature != nil {
                isCallableField = true
            } else if unboxedCallableInfo(for: fieldBase, env: ctx.program.env) != nil {
                isCallableField = true
            } else if isAbstractType(fieldBase, ctx: ctx) && capabilities(for: fieldBase, ctx: ctx).callable != nil {
                isCallableField = true
            } else {
                isCallableField = false
            }
            if isCallableField {
                _ = try finalizeNonConsumingTakeIfNeeded()
                return try checkExprFull(
                    .callValue(callee: .memberAccess(target: targetExpr, member: methodName), args: args),
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }
        }

        // 2b2. Tag predicates (`isSome`/`isNone`/`isOk`/`isErr`) & gated combinator diagnostics on Optional/Result
        let checkedUnionInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx)
        if let uInfo = checkedUnionInfo,
           let specialCall = try checkOptionalOrResultSpecialMethodCall(
               unionDef: uInfo.def,
               baseName: uInfo.baseName,
               targetExpr: targetExpr,
               loweredTarget: loweredTarget,
               methodName: methodName,
               targetType: targetType,
               args: args,
               expectedType: expectedType,
               ctx: &ctx
           ) {
            return (specialCall.0, specialCall.1, nil)
        }

        // 2c. Concrete or generic union own method
        if let uInfo = checkedUnionInfo, let method = uInfo.def.methods[methodName] {
            var effectiveMethod = method
            var genericCallTypeArgs: [LilaType]? = nil
            var effectivePreCheckedArgs = preCheckedArgs
            var effectivePreCheckedProvs = preCheckedArgProvenances
            if method.typeParams.isEmpty, let explicit = explicitMethodTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: "\(targetType.descriptionName).\(methodName)",
                    expected: 0,
                    actual: explicit.count
                )
            }
            let (effLowered, effRawType, effProv) = method.isConsuming
                ? (loweredTarget, rawTargetType, receiverProvenance)
                : try finalizeNonConsumingTakeIfNeeded()
            if !method.typeParams.isEmpty {
                let prep = try prepareGenericMethodCall(
                    method: method,
                    methodName: methodName,
                    args: args,
                    expectedType: expectedType,
                    ownerType: targetType,
                    owner: .union(uInfo.def),
                    explicitTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
                effectiveMethod = prep.method
                genericCallTypeArgs = prep.abstractTypeArgs
                if let pre = prep.preCheckedArgs { effectivePreCheckedArgs = pre }
                if let prov = prep.preCheckedProvenances { effectivePreCheckedProvs = prov }
            }
            return try checkUnionOwnMethodCall(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: effRawType,
                targetType: targetType,
                loweredTarget: effLowered,
                args: args,
                unionDef: uInfo.def,
                method: effectiveMethod,
                preCheckedArgs: effectivePreCheckedArgs,
                preCheckedArgProvenances: effectivePreCheckedProvs,
                receiverProvenance: effProv,
                genericMethodCallTypeArgs: genericCallTypeArgs,
                invocationCaptureBox: invocationCaptureBox,
                ctx: &ctx
            )
        }

        // 3. Built-in methods on built-in value types (`compare`, `hash`)
        if targetType.isBuiltInValueType {
            switch methodName {
            case "compare":
                try requireEffects(.pure, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                let bypassCompare = !args.isEmpty && args.allSatisfy(\.isTypespecResolved)
                let compareSlots = try resolveCallArguments(
                    args: args,
                    params: [LilaParam(name: "other", type: targetType)],
                    callableName: "\(targetType.descriptionName).compare",
                    bypassRulesForTypespec: bypassCompare,
                    ctx: ctx
                )
                let loweredArgs = try checkCallArguments(
                    compareSlots.map(\.arg),
                    params: [LilaParam(name: "other", type: targetType)],
                    ctx: &ctx,
                    stripMismatchedLabels: true
                )
                return (.intrinsicCall(name: "__builtinCompare", typeArgs: [targetType], args: [loweredTarget, loweredArgs[0].expr]), .int64, nil)
            case "hash":
                try requireEffects(.pure, operation: "method '\(targetType.descriptionName).hash'", ctx: &ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).hash'", ctx: &ctx)
                let hashSlots = try resolveCallArguments(
                    args: args,
                    params: [],
                    callableName: "\(targetType.descriptionName).hash",
                    ctx: ctx
                )
                _ = try checkCallArguments(hashSlots.map(\.arg), params: [], ctx: &ctx)
                return (.intrinsicCall(name: "__builtinHash", typeArgs: [targetType], args: [loweredTarget]), .uint64, nil)
            case "format":
                return try checkBuiltinFormattableMethodCall(
                    targetExpr: targetExpr,
                    rawTargetType: rawTargetType,
                    targetType: targetType,
                    loweredTarget: loweredTarget,
                    receiverProvenance: receiverProvenance,
                    args: args,
                    ctx: &ctx
                )
            default:
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
        }

        // Synchronized objects acquire their monitor lock through ordinary
        // object-method dispatch. Route inherited defaults through the wrapper
        // method materialized for them instead of calling the free helper.
        if let syncObj = try? lookupCheckedObject(for: targetType, ctx: &ctx),
           syncObj.isSynchronized,
           let defaultMethod = try inheritedDefaultInstanceMethod(named: methodName, on: targetType, ctx: ctx) {
            if !defaultMethod.methodTypeParams.isEmpty {
                let methodArgs = try inferDefaultGenericMethodTypeArgs(
                    defaultMethod,
                    args: args,
                    expectedType: expectedType,
                    ownerType: targetType,
                    displayName: "\(targetType.descriptionName).\(methodName)",
                    explicitTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
                let checkedWrapper = try materializeSynchronizedGenericDefaultWrapper(
                    defaultMethod,
                    methodArgs: methodArgs,
                    targetType: targetType,
                    syncObj: syncObj,
                    ctx: &ctx
                )
                let ownerName = baseTypeName(of: targetType) ?? syncObj.name
                ctx.program.genericMethodLoweredByOwner[ownerName, default: [:]][checkedWrapper.name] = checkedWrapper
                let (effLowered, effRawType, effProv) = try finalizeNonConsumingTakeIfNeeded()
                return try checkConcreteObjectMethodCall(
                    targetExpr: targetExpr,
                    methodName: methodName,
                    rawTargetType: effRawType,
                    targetType: targetType,
                    loweredTarget: effLowered,
                    args: args,
                    objDef: syncObj,
                    method: checkedWrapper,
                    preCheckedArgs: preCheckedArgs,
                    preCheckedArgProvenances: preCheckedArgProvenances,
                    receiverProvenance: effProv,
                    ctx: &ctx
                )
            }
            var wrapper = LilaObjectMethod(
                annotations: defaultMethod.annotations,
                visibility: .public,
                isMutating: defaultMethod.isMutating,
                isConsuming: false,
                name: methodName,
                params: defaultMethod.params,
                returnType: defaultMethod.returnType,
                body: [],
                typeParams: defaultMethod.methodTypeParams
            )
            var genericArgs: [LilaType]? = nil
            if !wrapper.typeParams.isEmpty {
                let prep = try prepareGenericMethodCall(
                    method: wrapper,
                    methodName: methodName,
                    args: args,
                    expectedType: expectedType,
                    ownerType: targetType,
                    owner: .object(syncObj),
                    explicitTypeArgs: explicitMethodTypeArgs,
                    ctx: &ctx
                )
                wrapper = prep.method
                genericArgs = prep.abstractTypeArgs
            } else if let explicit = explicitMethodTypeArgs, !explicit.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: "\(targetType.descriptionName).\(methodName)",
                    expected: 0,
                    actual: explicit.count
                )
            }
            let (effLowered, effRawType, effProv) = try finalizeNonConsumingTakeIfNeeded()
            return try checkConcreteObjectMethodCall(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: effRawType,
                targetType: targetType,
                loweredTarget: effLowered,
                args: args,
                objDef: syncObj,
                method: wrapper,
                preCheckedArgs: preCheckedArgs,
                preCheckedArgProvenances: preCheckedArgProvenances,
                receiverProvenance: effProv,
                genericMethodCallTypeArgs: genericArgs,
                ctx: &ctx
            )
        }

        // Inherited typespec default method: lower as a direct call to the
        // hidden generic helper and let ordinary generic specialization check it.
        if let defaultMethod = try inheritedDefaultInstanceMethod(named: methodName, on: targetType, ctx: ctx) {
            ctx.restoreSpeculativeState(defaultFallbackSnapshot)
            var helperTypeArgs = defaultMethod.helperTypeArgs
            let methodArgs = try inferDefaultGenericMethodTypeArgs(
                defaultMethod,
                args: args,
                expectedType: expectedType,
                ownerType: targetType,
                displayName: "\(targetType.descriptionName).\(methodName)",
                explicitTypeArgs: explicitMethodTypeArgs,
                ctx: &ctx
            )
            helperTypeArgs.append(contentsOf: methodArgs)
            let receiverExpr: LilaExpr
            let marker: LilaArgMarker
            if defaultMethod.isConsuming {
                if case .take(let inner) = targetExpr {
                    receiverExpr = inner
                } else {
                    receiverExpr = targetExpr
                }
                marker = .take
            } else if defaultMethod.isMutating {
                if case .mutBorrow(let inner) = targetExpr {
                    receiverExpr = inner
                } else {
                    receiverExpr = targetExpr
                }
                marker = .mut
            } else {
                if case .take(let inner) = targetExpr {
                    receiverExpr = inner
                } else {
                    receiverExpr = targetExpr
                }
                marker = .none
            }
            var callArgs: [LilaCallArg] = [
                LilaCallArg(label: nil, marker: marker, expr: receiverExpr)
            ]
            callArgs.append(contentsOf: args)
            return try checkExprFull(
                .genericCall(
                    name: defaultMethod.helperName,
                    typeArgs: helperTypeArgs,
                    args: callArgs
                ),
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        if let explicit = explicitMethodTypeArgs, !explicit.isEmpty {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: "\(targetType.descriptionName).\(methodName)",
                expected: 0,
                actual: explicit.count
            )
        }
        if (try? lookupCheckedStruct(for: targetType, ctx: &ctx)) != nil {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        if (try? lookupCheckedUnionInfo(for: targetType, ctx: &ctx)) != nil {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        if (try lookupCheckedObject(for: targetType, ctx: &ctx)) != nil {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        throw LilaCompileError.typeMismatch(expected: "object", actual: targetType.descriptionName)
    }

    private static func materializeSynchronizedGenericDefaultWrapper(
        _ defaultMethod: ResolvedTypespecDefault,
        methodArgs: [LilaType],
        targetType: LilaType,
        syncObj: CheckedObjectDef,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod {
        guard let helperSig = ctx.program.env.lookupFunctionByCanonical(defaultMethod.helperName),
              let rawBody = helperSig.rawBody else {
            throw LilaCompileError.undefinedFunction(defaultMethod.helperName)
        }
        let fullTypeArgs = defaultMethod.helperTypeArgs + methodArgs
        var bindings: [String: LilaType] = [:]
        for (idx, tp) in helperSig.typeParams.enumerated() where idx < fullTypeArgs.count {
            bindings[tp.name] = fullTypeArgs[idx]
        }
        let bodyMap = withComptimeValueTypes(bindings, typeParams: helperSig.typeParams)
        let substituted = try rawBody.map {
            try substituteStmt($0, map: bodyMap, selfType: targetType, ctx: ctx)
        }
        var bodyRewriter = SynchronizedDefaultBodyRewriter()
        let body = try bodyRewriter.rewriteStmts(substituted)
        let subParams = try defaultMethod.params.map { p in
            LilaParam(
                name: p.name,
                type: try substituteType(p.type, map: bodyMap, selfType: targetType, ctx: ctx),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: try p.defaultValue.map {
                    try substituteExpr($0, map: bodyMap, selfType: targetType, ctx: ctx)
                },
                isGenericTake: p.isTake && (containsAnyTypeParam(p.type, Set(bindings.keys)) || isAbstractType(p.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(defaultMethod.returnType, map: bodyMap, selfType: targetType, ctx: ctx)
        let specializedName = specializedGenericMethodName(methodName: defaultMethod.memberName, typeArgs: methodArgs)
        let wrapper = LilaObjectMethod(
            annotations: defaultMethod.annotations,
            visibility: .public,
            isMutating: defaultMethod.isMutating,
            isConsuming: false,
            name: specializedName,
            params: subParams,
            returnType: subRet,
            body: body
        )
        var defCopy = syncObj
        defCopy.methods[specializedName] = wrapper
        let objDefault = syncObj.annotations.effectiveEffects(default: .contained)
        let checked: LilaObjectMethod? = try ctx.withSavedState { innerCtx in
            var usedEffects: LilaEffectSet = .pure
            var violatesPurity = false
            var invokedEffectAgnostic = false
            return try checkObjectMethod(
                wrapper,
                def: defCopy,
                name: syncObj.name,
                selfType: targetType,
                defaultEffects: objDefault,
                typeIsPure: syncObj.annotations.isPure,
                combinedUsedEffects: &usedEffects,
                combinedViolatesPurity: &violatesPurity,
                combinedInvokedEffectAgnosticRequirement: &invokedEffectAgnostic,
                ctx: &innerCtx
            )
        }
        guard let checked else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: defaultMethod.memberName)
        }
        return checked
    }

    private static func checkBuiltinFormattableMethodCall(
        targetExpr: LilaExpr,
        rawTargetType: LilaType,
        targetType: LilaType,
        loweredTarget: LilaExpr,
        receiverProvenance: TwoComponentProvenance,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let sbType = LilaType.custom(LilaStdlibNames.stringBuilder)
        try ensureTypeReady(sbType, ctx: &ctx)
        let outParam = LilaParam(
            name: "out",
            type: .pointer(.local(isMutable: true), sbType)
        )
        let slots = try resolveCallArguments(
            args: args,
            params: [outParam],
            callableName: "\(targetType.descriptionName).format",
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: [outParam],
            receiverProvenance: receiverProvenance,
            calleeEffects: .contained,
            ctx: &ctx
        )
        let operation = "method '\(targetType.descriptionName).format'"
        let allowContainedLocal = ctx.callable.isPure
        let adaptsPureLocal = ctx.callable.isAdaptsScope && ctx.callable.adaptsBaseEffects.isPure
        if (allowContainedLocal || adaptsPureLocal)
            && !isContainedDirectCallLocalSafe(
                params: [outParam],
                args: fullArgs,
                argProvenances: argProvenances,
                receiverExpr: targetExpr,
                receiverProvenance: receiverProvenance,
                receiverIsMutating: false,
                ctx: ctx
            ) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot call '\(operation)' on external mutable state"
            )
        }
        try requireEffects(
            .contained,
            operation: operation,
            allowContainedLocalCallInPure: allowContainedLocal,
            ctx: &ctx
        )
        if !allowContainedLocal {
            try requirePureCall(calleeIsPure: false, operation: "'\(operation)'", ctx: &ctx)
        }
        recordAdaptsCallMutationTargets(
            params: [outParam],
            args: fullArgs,
            argProvenances: argProvenances,
            receiverExpr: targetExpr,
            receiverProvenance: receiverProvenance,
            receiverIsMutating: false,
            ctx: ctx
        )
        let formatted = LilaExpr.intrinsicCall(
            name: IRIntrinsic.formatValue.rawValue,
            typeArgs: [rawTargetType],
            args: [loweredTarget]
        )
        let appendCall = LilaExpr.methodCall(
            target: loweredArgs[0].expr,
            method: "append",
            args: [LilaCallArg(expr: formatted)]
        )
        return (appendCall, .void, nil)
    }

    private static func checkDebugBuiltinMethodCall(
        methodName: String,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard methodName == "println" else {
            throw LilaCompileError.undefinedMember(type: "Debug", member: methodName)
        }
        let dbgSlots = try resolveCallArguments(
            args: args,
            params: [LilaParam(name: "value", type: .inferred)],
            callableName: "Debug.println",
            ctx: ctx
        )
        let dbgArgs = dbgSlots.map(\.arg)
        switch dbgArgs[0].expr {
        case .take, .mutBorrow:
            throw LilaCompileError.pointerError(
                "Debug.println borrows its argument read-only and cannot use 'take' or 'mut'"
            )
        default:
            break
        }
        ctx.lastExprProvenance = .empty
        let (checkedArg, argType, argIso) = try checkExprFull(args[0].expr, expectedType: nil, ctx: &ctx)
        let argProv = ctx.lastExprProvenance
        try validatePrintableType(argType, operation: "Debug.println", ctx: ctx)
        let paramType: LilaType
        switch argType {
        case .pointer(.local(isMutable: true), let pt):
            paramType = .pointer(.local(isMutable: false), pt)
        case .pointer(.single, _):
            paramType = .pointer(.local(isMutable: false), argType)
        default:
            paramType = argType
        }
        let param = LilaParam(name: "value", type: paramType)
        let loweredArgs = try checkPointerAwareCallArguments(
            dbgArgs,
            params: [param],
            preChecked: [(checkedArg, argType, argIso)],
            preCheckedProvenances: [argProv],
            calleeEffects: .pure,
            ctx: &ctx
        )
        ctx.lastExprProvenance = .empty
        if ctx.program.buildMode == .release {
            ctx.program.strictness.recordDebugPrintInReleaseWarning(
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings
            )
            return (.intrinsicCall(name: IRIntrinsic.debugNoOp.rawValue, typeArgs: [], args: []), .void, nil)
        }
        let formatted: LilaExpr = .intrinsicCall(
            name: IRIntrinsic.formatValue.rawValue,
            typeArgs: [paramType],
            args: [loweredArgs[0].expr]
        )
        return (.intrinsicCall(name: IRIntrinsic.debugPrintln.rawValue, typeArgs: [], args: [formatted]), .void, nil)
    }

    private static func checkWithSliceMethodCall(
        targetExpr: LilaExpr,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        targetType: LilaType,
        elemType: LilaType,
        loweredTarget: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if let syncHit = containsSyncPtr(elemType, ctx: ctx) {
            throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                type: targetType,
                syncHit: syncHit,
                context: "via '\(methodName)'"
            )
        }
        let isMut = (methodName == "withMutSlice")
        if isMut {
            try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
        }
        let sliceParams = [
            LilaParam(name: "start", type: .int64),
            LilaParam(name: "end", type: .int64),
            LilaParam(name: "body", type: .inferred)
        ]
        let sliceSlots = try resolveCallArguments(
            args: args,
            params: sliceParams,
            callableName: methodName,
            ctx: ctx
        )
        let sliceArgs = sliceSlots.map(\.arg)
        for (idx, arg) in sliceArgs.enumerated() {
            if idx < 2 && arg.marker != .none {
                let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                throw LilaCompileError.pointerError("call-site marker mismatch for parameter '\(sliceParams[idx].name)': expected no marker, found \(actDesc)"
                )
            }
            if idx == 2 && arg.marker == .mut {
                throw LilaCompileError.pointerError("call-site marker mismatch for parameter 'body': expected 'take' or no marker, found 'mut'")
            }
        }
        let bodyArg = sliceArgs[2]
        if isMut {
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
        }
        let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
        if pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
            throw DiagnosticBuilder.cannotDeriveViewThroughSyncPtr(method: methodName)
        }
        if let rPath = recvPath {
            try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: isMut, ctx: ctx)
            if isMut && ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: isMut)
            }
        }
        let (loweredStart, startType, _) = try checkExprFull(sliceArgs[0].expr, expectedType: .int64, ctx: &ctx)
        try checkTypeAssignableOrImplicitNewtype(actual: startType, expected: .int64, ctx: &ctx)
        let (loweredEnd, endType, _) = try checkExprFull(sliceArgs[1].expr, expectedType: .int64, ctx: &ctx)
        try checkTypeAssignableOrImplicitNewtype(actual: endType, expected: .int64, ctx: &ctx)

        let viewName = isMut ? LilaStdlibNames.mutSlice : LilaStdlibNames.slice
        let viewType: LilaType = .generic(name: viewName, args: [elemType])
        try ensureTypeReady(viewType, ctx: &ctx)

        ctx.program.env.pushScope()
        defer { ctx.popScope() }
        if let rPath = recvPath {
            let lockDepth = ctx.program.env.scopes.count - 1
            ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                ownerScopeDepth: lockDepth,
                ownerVarName: methodName,
                provenance: TwoComponentProvenance(inherited: [ProvenanceRoot(path: rPath, mode: isMut ? .exclusive : .read)])
            ))
        }
        let prevLocalClos = ctx.isCheckingLocalClosureArg
        ctx.isCheckingLocalClosureArg = true
        defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
        let prevUnboxedHint = ctx.unboxedCallableHint
        ctx.unboxedCallableHint = UnboxedCallableHint(
            params: [LilaFunctionParam(type: viewType, isTake: false)],
            returnType: expectedType
        )
        defer { ctx.unboxedCallableHint = prevUnboxedHint }
        let (loweredBody, rawBodyType, bodyIso) = try checkExprFull(bodyArg.expr, expectedType: nil, ctx: &ctx)

        let bParams: [LilaFunctionParam]
        let bRet: LilaType
        let bEffects: LilaEffectSet
        let needsTakeOnCall: Bool
        let unwrappedBody = rawBodyType.pointeeType ?? rawBodyType
        if let info = unboxedCallableInfo(for: unwrappedBody, env: ctx.program.env) {
            bParams = info.params
            bRet = info.returnType
            bEffects = info.effects
            needsTakeOnCall = (info.tier == .once)
        } else if let sig = unwrappedBody.functionSignature {
            bParams = sig.params
            bRet = sig.returnType
            bEffects = sig.effects
            needsTakeOnCall = false
        } else {
            throw LilaCompileError.typeMismatch(
                expected: "CallableOnce(\(viewType.descriptionName)) -> ...",
                actual: rawBodyType.descriptionName
            )
        }
        guard bParams.count == 1 && !bParams[0].isTake && isTypeAssignable(viewType, to: bParams[0].type) else {
            throw LilaCompileError.typeMismatch(
                expected: "CallableOnce(\(viewType.descriptionName)) -> ...",
                actual: rawBodyType.descriptionName
            )
        }
        let bodyParam = LilaParam(name: "body", type: rawBodyType, isTake: true)
        let loweredBodyArgs = try checkPointerAwareCallArguments(
            [bodyArg],
            params: [bodyParam],
            preChecked: [(loweredBody, rawBodyType, bodyIso)],
            calleeEffects: bEffects,
            ctx: &ctx
        )
        let finalBodyExpr: LilaExpr
        if needsTakeOnCall {
            if case .take = loweredBodyArgs[0].expr {
                finalBodyExpr = loweredBodyArgs[0].expr
            } else {
                finalBodyExpr = .take(loweredBodyArgs[0].expr)
            }
        } else {
            finalBodyExpr = loweredBodyArgs[0].expr
        }
        if ctx.callable.isAdaptsScope {
            ctx.callable.sawAdaptingOperation = true
            ctx.callable.adaptsCollector?.recordEffects(bEffects)
        }
        try requireEffects(bEffects, operation: "calling '\(methodName)' callback", ctx: &ctx)
        try requirePureCall(calleeIsPure: bEffects.isPure, operation: "'\(methodName)' callback", ctx: &ctx)
        if containsLocalType(bRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError("'\(methodName)' callback cannot return local view '\(bRet.descriptionName)'"
            )
        }
        ctx.lastExprProvenance = .empty
        let sliceMethod = isMut ? "mutSlice" : "slice"
        let sliceExpr: LilaExpr = .methodCall(
            target: loweredTarget,
            method: sliceMethod,
            args: [LilaCallArg(expr: loweredStart), LilaCallArg(expr: loweredEnd)]
        )
        if let info = unboxedCallableInfo(for: unwrappedBody, env: ctx.program.env) {
            var callArgs: [LilaCallArg] = []
            if info.takesSelf {
                let selfExpr: LilaExpr = (info.tier == .mut) ? .mutBorrow(finalBodyExpr) : finalBodyExpr
                callArgs.append(LilaCallArg(expr: selfExpr))
            }
            callArgs.append(LilaCallArg(expr: sliceExpr))
            return (.call(name: info.callTargetCanonicalName, args: callArgs), bRet, nil)
        }
        return (.callValue(callee: finalBodyExpr, args: [LilaCallArg(expr: sliceExpr)]), bRet, nil)
    }

    private struct ConsumingReceiverResolution {
        let loweredTarget: LilaExpr
        let receiverPath: AccessPath?
        let moveKey: VarKey?
        let isExclusive: Bool
    }

    private static func validateAndConsumeReceiverForConsumingMethod(
        targetExpr: LilaExpr,
        methodName: String,
        rawTargetType: LilaType,
        targetType: LilaType,
        loweredTarget: LilaExpr,
        ctx: inout CheckContext
    ) throws -> ConsumingReceiverResolution {
        let isExplicitTake: Bool
        let innerExpr: LilaExpr
        if case .take(let inner) = targetExpr {
            isExplicitTake = true
            innerExpr = inner
        } else {
            isExplicitTake = false
            innerExpr = targetExpr
        }

        // Level 1 Pure-Read & Snapshot-First: forbid take fn on explicit take, !Copyable,
        // abstract types, or Optional/Result containing sync pointers.
        if ctx.readOnlyConditionContext != nil {
            if isExplicitTake
                || isNonCopyable(targetType, ctx: ctx)
                || isAbstractType(targetType, ctx: ctx)
                || containsSyncPtr(targetType, ctx: ctx) != nil {
                try PureReadConditionValidator.forbidTake(ctx: ctx)
            }
        }

        if isExplicitTake {
            try PureReadConditionValidator.forbidTake(ctx: ctx)
            if case .selfRef = innerExpr {
                if ctx.callable.selfMode == .consuming {
                    if ctx.flow.movedVariables.contains(selfMoveKey) {
                        throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
                    }
                    if ctx.callable.isPure && hasExternalMutableProvenance(.selfRef, ctx: ctx) {
                        throw LilaCompileError.pureViolation(
                            reason: "pure function cannot consume external 'self' via 'take fn' method '\(methodName)'"
                        )
                    }
                    let moveKey: VarKey? = (isNonCopyable(targetType, ctx: ctx) || isAbstractType(targetType, ctx: ctx))
                        ? selfMoveKey
                        : nil
                    return ConsumingReceiverResolution(
                        loweredTarget: .take(.selfRef),
                        receiverPath: resolveAccessPath(for: .selfRef, ctx: ctx),
                        moveKey: moveKey,
                        isExclusive: true
                    )
                }
                if ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing {
                    throw LilaCompileError.pointerError(
                        "'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                    )
                }
                throw LilaCompileError.pointerError("'take' on 'self' is only allowed inside a 'take fn' consuming method")
            }
            if isMutableOptionalPlace(innerExpr, ctx: ctx) {
                let (optTakeExpr, _) = try checkOptionalTake(targetExpr: innerExpr, expectedType: nil, ctx: &ctx)
                return ConsumingReceiverResolution(
                    loweredTarget: optTakeExpr,
                    receiverPath: resolveAccessPath(for: innerExpr, ctx: ctx),
                    moveKey: nil,
                    isExclusive: true
                )
            }
            if rawTargetType.isPointer {
                throw LilaCompileError.pointerError(
                    "cannot call consuming 'take fn' method '\(methodName)' through pointer or borrow '\(rawTargetType.descriptionName)'"
                )
            }
            guard case .variable(let varName) = innerExpr else {
                // Triggers partial-move / non-addressable diagnostic.
                let (optTakeExpr, _) = try checkOptionalTake(targetExpr: innerExpr, expectedType: nil, ctx: &ctx)
                return ConsumingReceiverResolution(
                    loweredTarget: optTakeExpr,
                    receiverPath: resolveAccessPath(for: innerExpr, ctx: ctx),
                    moveKey: nil,
                    isExclusive: true
                )
            }
            let nonCopyableOrAbstract = isNonCopyable(targetType, ctx: ctx) || isAbstractType(targetType, ctx: ctx)
            if !nonCopyableOrAbstract {
                // §2.2 / §3.1: `(take opt)` is permitted on Copyable values (still copies, stays Live).
                return ConsumingReceiverResolution(
                    loweredTarget: loweredTarget,
                    receiverPath: resolveAccessPath(for: innerExpr, ctx: ctx),
                    moveKey: nil,
                    isExclusive: false
                )
            }
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
                throw LilaCompileError.undefinedVariable(varName)
            }
            if depth == 0 {
                throw LilaCompileError.pointerError(
                    "whole-value 'take' is forbidden on global variable '\(varName)'; wrap it in 'var \(varName): Optional<T>' for destructive extraction"
                )
            }
            let varKey = VarKey(scopeDepth: depth, name: varName)
            if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth,
               ctx.callable.structDeinitFields.contains(varName) {
                throw LilaCompileError.pointerError(
                    "cannot move field '\(varName)' of 'self' inside 'deinit'; only destructive 'take self.slot' on mutable 'Optional<T>' fields is allowed"
                )
            }
            if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'")
            }
            if ctx.closureCapturedVarNames.contains(varName) {
                if ctx.isCheckingUnboxedClosureBody && ctx.closureTakeableCaptureNames.contains(varName) {
                    ctx.closureConsumedCaptureNames.insert(varName)
                } else if ctx.closureCopyCaptureNames.contains(varName) {
                    throw LilaCompileError.closureError(
                        "cannot move copy-captured variable '\(varName)' with 'take'; use '[take \(varName)]' (for non-copyable values) or '[var \(varName)]'"
                    )
                } else {
                    throw LilaCompileError.closureError(
                        "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                    )
                }
            }
            let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
            try checkBorrowLocks(accessing: takePath, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
                throw LilaCompileError.pointerError(
                    "cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
            if ctx.callable.isPure && hasExternalMutableProvenance(.variable(varName), ctx: ctx) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot transfer external value '\(varName)' via 'take'"
                )
            }
            let moveKey: VarKey? = (!ctx.callable.isCheckingMonomorphizedCopy || isNonCopyable(targetType, ctx: ctx)) ? varKey : nil
            return ConsumingReceiverResolution(
                loweredTarget: .take(loweredTarget),
                receiverPath: takePath,
                moveKey: moveKey,
                isExclusive: true
            )
        }

        // Non-explicit `take` receiver:
        if rawTargetType.isPointer {
            throw LilaCompileError.pointerError(
                "cannot call consuming 'take fn' method '\(methodName)' through pointer or borrow '\(rawTargetType.descriptionName)'"
            )
        }
        if case .selfRef = targetExpr {
            if ctx.callable.selfMode == .consuming {
                throw LilaCompileError.pointerError(
                    "cannot call consuming 'take fn' method '\(methodName)' on 'self' without 'take'; use '(take self).\(methodName)(...)'"
                )
            }
            throw LilaCompileError.pointerError(
                "cannot call consuming 'take fn' method '\(methodName)' on borrowed 'self'"
            )
        }
        if isAddressablePath(targetExpr, ctx: ctx)
            && (isNonCopyable(targetType, ctx: ctx) || isAbstractType(targetType, ctx: ctx)) {
            throw LilaCompileError.pointerError(
                "calling consuming 'take fn' method '\(methodName)' on non-copyable value of type '\(targetType.descriptionName)' requires 'take'; use '(take ...).\(methodName)(...)'"
            )
        }
        return ConsumingReceiverResolution(
            loweredTarget: loweredTarget,
            receiverPath: resolveAccessPath(for: targetExpr, ctx: ctx),
            moveKey: nil,
            isExclusive: false
        )
    }

    private static func selectAbstractRequirementMethod(
        _ methods: [LilaObjectMethod],
        explicitTypeArgs: [LilaType]?
    ) -> LilaObjectMethod? {
        guard !methods.isEmpty else { return nil }
        return methods.first(where: { !$0.isMutating }) ?? methods[0]
    }

    private static func checkAbstractStaticMethodCall(
        targetName: String,
        method: LilaObjectMethod,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        explicitMethodTypeArgs: [LilaType]?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let display = "\(targetName).\(methodName)"
        var effectiveMethod = method
        var resolvedTypeArgs: [LilaType]? = nil
        if method.typeParams.isEmpty {
            if let explicit = explicitMethodTypeArgs, !explicit.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: display,
                    expected: 0,
                    actual: explicit.count
                )
            }
        } else {
            let prep = try prepareAbstractGenericMethodCall(
                method: method,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                ownerType: .custom(targetName),
                displayName: display,
                explicitTypeArgs: explicitMethodTypeArgs,
                ctx: &ctx
            )
            effectiveMethod = prep.method
            resolvedTypeArgs = prep.abstractTypeArgs
        }
        let adaptsScope = ctx.callable.isAdaptsScope
        if adaptsScope { ctx.callable.sawAdaptingOperation = true }
        let reqEffects: LilaEffectSet
        if let constraint = effectiveMethod.annotations.typespecEffectConstraint {
            reqEffects = constraint.effects
            if adaptsScope {
                try ctx.withAdaptingOperation { inner in
                    try requireEffects(
                        constraint.effects,
                        operation: "static function '\(display)'",
                        ctx: &inner
                    )
                    try requirePureCall(
                        calleeIsPure: constraint.isPure,
                        operation: "static function '\(display)'",
                        ctx: &inner
                    )
                }
            } else {
                try requireEffects(
                    constraint.effects,
                    operation: "static function '\(display)'",
                    ctx: &ctx
                )
                try requirePureCall(
                    calleeIsPure: constraint.isPure,
                    operation: "static function '\(display)'",
                    ctx: &ctx
                )
            }
        } else {
            reqEffects = .pure
            if !adaptsScope {
                ctx.callable.invokedEffectAgnosticRequirement = true
            }
        }
        let slots = try resolveCallArguments(
            args: args,
            params: effectiveMethod.params,
            callableName: display,
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        if let cur = ctx.currentExpression {
            if case .methodCall = cur {
                ctx.callable.abstractTypespecMethodCalls.append(cur)
            } else if case .genericMethodCall = cur {
                ctx.callable.abstractTypespecMethodCalls.append(cur)
            }
        }
        let (loweredArgs, _) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: effectiveMethod.params,
            calleeEffects: reqEffects,
            ctx: &ctx
        )
        ctx.lastExprProvenance = .empty
        let resultExpr: LilaExpr
        if let typeArgs = resolvedTypeArgs {
            resultExpr = .genericMethodCall(
                target: .variable(targetName),
                method: methodName,
                typeArgs: typeArgs,
                args: loweredArgs
            )
        } else {
            resultExpr = .methodCall(target: .variable(targetName), method: methodName, args: loweredArgs)
        }
        return (resultExpr, effectiveMethod.returnType, nil)
    }

    private static func checkAbstractTypeMethodCall(
        targetExpr: LilaExpr,
        methodName: String,
        rawTargetType: LilaType,
        targetType: LilaType,
        loweredTarget: LilaExpr,
        args: [LilaCallArg],
        expectedType: LilaType?,
        explicitMethodTypeArgs: [LilaType]?,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]?,
        preCheckedArgProvenances: [TwoComponentProvenance]?,
        receiverProvenance: TwoComponentProvenance,
        invocationCaptureBox: InvocationMethodCaptureBox? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let caps = capabilities(for: targetType, ctx: ctx)
        guard let candidateMethods = caps.methods[methodName], !candidateMethods.isEmpty else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        guard var method = selectAbstractRequirementMethod(candidateMethods, explicitTypeArgs: explicitMethodTypeArgs) else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        var resolvedTypeArgs: [LilaType]? = nil
        var effectivePreCheckedArgs = preCheckedArgs
        var effectivePreCheckedProvs = preCheckedArgProvenances
        let display = "\(targetType.descriptionName).\(methodName)"
        if method.typeParams.isEmpty {
            if let explicit = explicitMethodTypeArgs, !explicit.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: display,
                    expected: 0,
                    actual: explicit.count
                )
            }
        } else {
            let prep = try prepareAbstractGenericMethodCall(
                method: method,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                ownerType: targetType,
                displayName: display,
                explicitTypeArgs: explicitMethodTypeArgs,
                ctx: &ctx
            )
            method = prep.method
            resolvedTypeArgs = prep.abstractTypeArgs
            if let pre = prep.preCheckedArgs { effectivePreCheckedArgs = pre }
            if let prov = prep.preCheckedProvenances { effectivePreCheckedProvs = prov }
        }
        if method.isMutating {
            try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
        }
        try PureReadConditionValidator.forbidChannelEndpointClone(
            receiverType: targetType,
            methodName: methodName,
            ctx: ctx
        )
        let reqEffects: LilaEffectSet
        let adaptsScope = ctx.callable.isAdaptsScope
        if adaptsScope { ctx.callable.sawAdaptingOperation = true }
        if let constraint = method.annotations.typespecEffectConstraint {
            reqEffects = constraint.effects
            if adaptsScope {
                try ctx.withAdaptingOperation { inner in
                    try requireEffects(constraint.effects, operation: "method '\(display)'", ctx: &inner)
                    try requirePureCall(calleeIsPure: constraint.isPure, operation: "method '\(display)'", ctx: &inner)
                }
            } else {
                // Abstract typespec requirement calls remain strict in Pure (future: investigate relaxing).
                try requireEffects(constraint.effects, operation: "method '\(display)'", ctx: &ctx)
                try requirePureCall(calleeIsPure: constraint.isPure, operation: "method '\(display)'", ctx: &ctx)
            }
        } else {
            reqEffects = .pure
            if !adaptsScope {
                ctx.callable.invokedEffectAgnosticRequirement = true
            }
        }
        let consumingRecv: ConsumingReceiverResolution?
        if method.isConsuming {
            consumingRecv = try validateAndConsumeReceiverForConsumingMethod(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: rawTargetType,
                targetType: targetType,
                loweredTarget: loweredTarget,
                ctx: &ctx
            )
        } else {
            consumingRecv = nil
        }
        if method.isMutating {
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
        }
        let recvPath = consumingRecv?.receiverPath ?? resolveAccessPath(for: targetExpr, ctx: ctx)
        if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
           pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
            throw DiagnosticBuilder.cannotDeriveViewThroughSyncPtr(method: methodName)
        }
        if let rPath = recvPath, consumingRecv == nil {
            try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
        }
        if method.isMutating,
           let rPath = recvPath,
           ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
            throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: true)
        }
        let slots = try resolveCallArguments(
            args: args,
            params: method.params,
            callableName: display,
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        if invocationCaptureBox != nil {
            let recorded: LilaExpr
            if let typeArgs = explicitMethodTypeArgs {
                recorded = .genericMethodCall(
                    target: targetExpr,
                    method: methodName,
                    typeArgs: typeArgs,
                    args: args
                )
            } else {
                recorded = .methodCall(target: targetExpr, method: methodName, args: args)
            }
            ctx.callable.abstractTypespecMethodCalls.append(recorded)
        } else if let cur = ctx.currentExpression {
            if case .methodCall = cur {
                ctx.callable.abstractTypespecMethodCalls.append(cur)
            } else if case .genericMethodCall = cur {
                ctx.callable.abstractTypespecMethodCalls.append(cur)
            }
        }
        let alignedPreChecked = effectivePreCheckedArgs.map { pre in
            slots.map { slot -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < pre.count else { return nil }
                return pre[srcIdx]
            }
        }
        let alignedPreProvs = effectivePreCheckedProvs.map { provs in
            slots.map { slot -> TwoComponentProvenance in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < provs.count else { return .empty }
                return provs[srcIdx]
            }
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: method.params,
            preChecked: alignedPreChecked,
            preCheckedProvenances: alignedPreProvs,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            receiverIsExclusive: method.isMutating || (consumingRecv?.isExclusive ?? false),
            calleeEffects: reqEffects,
            ctx: &ctx
        )
        if let moveKey = consumingRecv?.moveKey {
            ctx.flow.markMoved(moveKey)
        }
        if adaptsScope && ctx.callable.adaptsBaseEffects.isPure,
           !isContainedDirectCallLocalSafe(
               params: method.params,
               args: fullArgs,
               argProvenances: argProvenances,
               receiverExpr: targetExpr,
               receiverProvenance: receiverProvenance,
               receiverIsMutating: method.isMutating || method.isConsuming,
               ctx: ctx
           ) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot call '@effects(Contained)' method '\(display)' on external mutable state"
            )
        }
        recordAdaptsCallMutationTargets(
            params: method.params,
            args: fullArgs,
            argProvenances: argProvenances,
            receiverExpr: targetExpr,
            receiverProvenance: receiverProvenance,
            receiverIsMutating: method.isMutating || method.isConsuming,
            ctx: ctx
        )
        let lifetimeSources = effectiveLifetimeSources(
            explicit: method.annotations.lifetime,
            isMethod: true,
            isMutatingMethod: method.isMutating,
            returnType: method.returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: method.params,
            targetExpr: targetExpr,
            args: fullArgs,
            ctx: ctx
        )
        let argPaths = fullArgs.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: method.params,
            receiverType: targetType,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            returnIsMutable: containsMutableLocal(method.returnType, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            targetExpr: targetExpr,
            argExprs: fullArgs.map(\.expr),
            ctx: ctx
        )
        let resolvedTarget = consumingRecv?.loweredTarget ?? loweredTarget
        if let box = invocationCaptureBox {
            box.method = method
            box.methodName = method.name
            box.receiverExpr = resolvedTarget
            box.rawTargetExpr = targetExpr
            box.rawTargetType = rawTargetType
            box.targetType = targetType
            box.receiverProvenance = receiverProvenance
            box.receiverPath = recvPath
            box.loweredArgs = loweredArgs
            box.rawArgExprs = fullArgs.map(\.expr)
            box.argProvenances = argProvenances
            box.returnType = method.returnType
            box.effects = reqEffects
            box.isMutating = method.isMutating
            box.isConsuming = method.isConsuming
            box.genericTypeArgs = resolvedTypeArgs
            box.ownerName = targetType.descriptionName
            box.isObject = true
            box.isLocalOwner = false
        }
        if let typeArgs = resolvedTypeArgs {
            return (
                .genericMethodCall(target: resolvedTarget, method: methodName, typeArgs: typeArgs, args: loweredArgs),
                method.returnType,
                nil
            )
        }
        return (.methodCall(target: resolvedTarget, method: methodName, args: loweredArgs), method.returnType, nil)
    }

    private static func checkConcreteObjectMethodCall(
        targetExpr: LilaExpr,
        methodName: String,
        rawTargetType: LilaType,
        targetType: LilaType,
        loweredTarget: LilaExpr,
        args: [LilaCallArg],
        objDef: CheckedObjectDef,
        method: LilaObjectMethod,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]?,
        preCheckedArgProvenances: [TwoComponentProvenance]?,
        receiverProvenance: TwoComponentProvenance,
        genericMethodCallTypeArgs: [LilaType]? = nil,
        invocationCaptureBox: InvocationMethodCaptureBox? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let isInvocationCapture = invocationCaptureBox != nil
        if case .generic(let colBase, let colArgs) = targetType,
           [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(colBase),
           let elemType = colArgs.first {
            if syncGatedContainerBorrowMethods.contains(methodName),
               let syncHit = containsSyncPtr(elemType, ctx: ctx) {
                throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                    type: targetType,
                    syncHit: syncHit,
                    context: "via '\(methodName)'"
                )
            }
            if ["get", "tryGet", "first", "last", "clone", "appendAll", "toArray"].contains(methodName),
               isNonCopyable(elemType, ctx: ctx) {
                if case .pointer(.single, _) = elemType {
                    throw LilaCompileError.pointerError("cannot copy single pointer element of type '\(elemType.descriptionName)' via '\(methodName)'"
                    )
                }
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' via '\(methodName)'"
                )
            }
        }
        if method.visibility == .private && !canAccessPrivateMember(of: objDef.name, ctx: ctx) {
            throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
        }
        let isLiteralSelf: Bool
        if case .selfRef = targetExpr { isLiteralSelf = true } else { isLiteralSelf = false }
        if method.isMutating {
            try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
        }
        try PureReadConditionValidator.forbidChannelEndpointClone(
            receiverType: targetType,
            methodName: methodName,
            ctx: ctx
        )
        try PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncPtr(
            receiverType: targetType,
            methodName: methodName,
            params: method.params,
            ctx: ctx
        )
        let mEffects = effectiveMemberEffects(method.annotations, on: objDef)
        let isExternalSyncCall = objDef.isSynchronized && !(isLiteralSelf && ctx.callable.syncObjectName == objDef.name)
        let syncEffect: LilaEffectSet = isExternalSyncCall
            ? LilaEffectSet(effects: [method.isMutating ? .syncWrite : .syncRead])
            : .pure
        let containerExtra = containerDropMethodExtraEffects(
            targetType: targetType,
            methodName: methodName,
            ctx: ctx
        )
        let callEffects = mEffects.union(syncEffect).union(containerExtra)
        let allowContainedLocal = ctx.callable.isPure && callEffects == .contained
        let isUnannotatedDefault = !isExternalSyncCall
            && !method.annotations.hasExplicitEffectAnnotation
            && !objDef.annotations.hasExplicitEffectAnnotation
            && !objDef.isSynchronized
        let methodKey = "method:\(objDef.callGraphID).\(method.name)"
        let adaptsSummary = method.annotations.adaptsEffects
            ? ctx.program.adaptsSummaries[methodKey]
            : nil
        let adaptsScope = ctx.callable.isAdaptsScope
        let isSelfRecursion = (methodKey == ctx.callable.key)
        if objDef.isIsolated {
            if ctx.callable.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "isolated object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                )
            }
        }
        if objDef.isSynchronized && ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "synchronized object method '\(objDef.name).\(methodName)' cannot be called at compile time"
            )
        }
        if isExternalSyncCall && ctx.readOnlyConditionContext != nil {
            throw DiagnosticBuilder.pureReadConditionSyncMethodCall(
                methodName: methodName,
                receiverType: rawTargetType,
                context: ctx.readOnlyConditionContext!.description
            )
        }
        if !isInvocationCapture {
            if method.annotations.adaptsEffects && adaptsScope {
                ctx.callable.sawAdaptingOperation = true
                try ctx.withAdaptingOperation { inner in
                    try requireEffects(
                        callEffects,
                        operation: "method '\(targetType.descriptionName).\(methodName)'",
                        recordUsage: !isSelfRecursion,
                        isUnannotatedCalleeDefault: isUnannotatedDefault,
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                    if !allowContainedLocal {
                        try requirePureCall(
                            calleeIsPure: callEffects.isPure,
                            operation: "method '\(targetType.descriptionName).\(methodName)'",
                            recordUsage: !isSelfRecursion,
                            ctx: &inner
                        )
                    }
                }
            } else {
                try requireEffects(
                    callEffects,
                    operation: "method '\(targetType.descriptionName).\(methodName)'",
                    recordUsage: !isSelfRecursion,
                    isUnannotatedCalleeDefault: isUnannotatedDefault,
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
                if !allowContainedLocal {
                    try requirePureCall(
                        calleeIsPure: callEffects.isPure,
                        operation: "method '\(targetType.descriptionName).\(methodName)'",
                        recordUsage: !isSelfRecursion,
                        ctx: &ctx
                    )
                }
            }
        }
        if method.visibility == .isolated {
            guard isLiteralSelf && ctx.callable.objectType == objDef.name && ctx.callable.selfMode != nil else {
                throw IsolationTransferValidator.isolatedMethodAccessError(
                    target: targetExpr,
                    objName: objDef.name,
                    methodName: methodName,
                    isRestrictedObject: objDef.isIsolated || objDef.isSynchronized,
                    ctx: ctx
                )
            }
        }
        if method.isMutating && objDef.isSynchronized && !isLiteralSelf,
           case .pointer(.sync(isMutable: false), _) = rawTargetType {
            throw DiagnosticBuilder.cannotCallMutatingMethodOnSyncConstPtr(
                method: methodName,
                receiverType: rawTargetType
            )
        }
        let consumingRecv: ConsumingReceiverResolution?
        if method.isConsuming {
            consumingRecv = try validateAndConsumeReceiverForConsumingMethod(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: rawTargetType,
                targetType: targetType,
                loweredTarget: loweredTarget,
                ctx: &ctx
            )
        } else {
            consumingRecv = nil
        }
        if method.isMutating && (!objDef.isSynchronized || isLiteralSelf) {
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
        }
        let recvPath = consumingRecv?.receiverPath ?? resolveAccessPath(for: targetExpr, ctx: ctx)
        if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
           pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
            throw DiagnosticBuilder.cannotDeriveViewThroughSyncPtr(method: methodName)
        }
        if let rPath = recvPath, consumingRecv == nil {
            try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
        }
        if method.isMutating,
           let rPath = recvPath,
           ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
            throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: true)
        }
        let bypassRules = !args.isEmpty && args.allSatisfy(\.isTypespecResolved)
        let slots = try resolveCallArguments(
            args: args,
            params: method.params,
            callableName: "\(targetType.descriptionName).\(methodName)",
            bypassRulesForTypespec: bypassRules,
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        let alignedPreChecked = preCheckedArgs.map { pre in
            slots.map { slot -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < pre.count else { return nil }
                return pre[srcIdx]
            }
        }
        let alignedPreProvs = preCheckedArgProvenances.map { provs in
            slots.map { slot -> TwoComponentProvenance in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < provs.count else { return .empty }
                return provs[srcIdx]
            }
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: method.params,
            preChecked: alignedPreChecked,
            preCheckedProvenances: alignedPreProvs,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            receiverIsExclusive: method.isMutating || (consumingRecv?.isExclusive ?? false),
            calleeEffects: callEffects,
            defaultContext: .forObjectMember(objDef, visibility: method.visibility),
            ctx: &ctx,
            stripMismatchedLabels: false
        )
        if let moveKey = consumingRecv?.moveKey {
            ctx.flow.markMoved(moveKey)
        }
        if !isInvocationCapture {
            if (allowContainedLocal || (method.annotations.adaptsEffects && adaptsScope && ctx.callable.adaptsBaseEffects.isPure))
                && !isContainedDirectCallLocalSafe(
                    params: method.params,
                    args: fullArgs,
                    argProvenances: argProvenances,
                    receiverExpr: targetExpr,
                    receiverProvenance: receiverProvenance,
                    receiverIsMutating: method.isMutating || method.isConsuming,
                    ctx: ctx
                ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' method '\(targetType.descriptionName).\(methodName)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: method.params,
                args: fullArgs,
                argProvenances: argProvenances,
                receiverExpr: targetExpr,
                receiverProvenance: receiverProvenance,
                receiverIsMutating: method.isMutating || method.isConsuming,
                ctx: ctx
            )
        }
        if method.annotations.adaptsEffects, let summary = adaptsSummary {
            let objectDisplay = baseNominalDisplayName(objDef.name)
            let headerBound = adaptsObjectHeaderBound(objDef)
            try enforceAdaptsMemberHeaderBound(
                summary: summary,
                objectDisplayName: objectDisplay,
                memberName: methodName,
                memberEffects: summary.effectiveEffects,
                objectBound: headerBound
            )
            if !isInvocationCapture {
                if adaptsScope {
                    propagateAdaptsSummary(
                        summary,
                        calleeKey: methodKey,
                        params: method.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        receiverExpr: targetExpr,
                        receiverProvenance: receiverProvenance,
                        ctx: ctx
                    )
                } else {
                    try enforceAdaptsSpecializationAtCallSite(
                        summary: summary,
                        calleeDisplayName: "\(targetType.descriptionName).\(methodName)",
                        params: method.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        receiverExpr: targetExpr,
                        receiverProvenance: receiverProvenance,
                        receiverIsMutating: method.isMutating || method.isConsuming,
                        ctx: &ctx
                    )
                }
            }
        } else if !isInvocationCapture && method.annotations.adaptsEffects && adaptsScope, adaptsSummary == nil {
            registerAdaptsDependencyEdge(
                calleeKey: methodKey,
                args: fullArgs,
                argProvenances: argProvenances,
                receiverExpr: targetExpr,
                receiverProvenance: receiverProvenance,
                ctx: ctx
            )
        }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: method.annotations.lifetime,
            isMethod: true,
            isMutatingMethod: method.isMutating,
            returnType: method.returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: method.params,
            targetExpr: targetExpr,
            args: fullArgs,
            ctx: ctx
        )
        let argPaths = fullArgs.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: method.params,
            receiverType: targetType,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            returnIsMutable: containsMutableLocal(method.returnType, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            targetExpr: targetExpr,
            argExprs: fullArgs.map(\.expr),
            ctx: ctx
        )
        let resolvedTarget = consumingRecv?.loweredTarget ?? loweredTarget
        if let box = invocationCaptureBox {
            box.method = method
            box.methodName = method.name
            box.receiverExpr = resolvedTarget
            box.rawTargetExpr = targetExpr
            box.rawTargetType = rawTargetType
            box.targetType = targetType
            box.receiverProvenance = receiverProvenance
            box.receiverPath = recvPath
            box.loweredArgs = loweredArgs
            box.rawArgExprs = fullArgs.map(\.expr)
            box.argProvenances = argProvenances
            box.returnType = method.returnType
            box.effects = (method.annotations.adaptsEffects ? adaptsSummary?.effectiveEffects : nil) ?? callEffects
            box.isMutating = method.isMutating
            box.isConsuming = method.isConsuming
            box.genericTypeArgs = genericMethodCallTypeArgs
            box.ownerName = objDef.name
            box.isObject = true
            box.isLocalOwner = objDef.isLocal
        }
        if let genericTypeArgs = genericMethodCallTypeArgs {
            return (.genericMethodCall(target: resolvedTarget, method: method.name, typeArgs: genericTypeArgs, args: loweredArgs), method.returnType, nil)
        }
        return (.methodCall(target: resolvedTarget, method: method.name, args: loweredArgs), method.returnType, nil)
    }

    private static func checkOptionalOrResultSpecialMethodCall(
        unionDef: CheckedUnionDef,
        baseName: String,
        targetExpr: LilaExpr,
        loweredTarget: LilaExpr,
        methodName: String,
        targetType: LilaType,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        guard baseName == "Optional" || baseName == "Result" else { return nil }
        let isOptional = (baseName == "Optional")
        if unionDef.methods[methodName] == nil {
            let gatedMethods: Set<String> = isOptional
                ? ["unwrapOr", "unwrapOrElse", "expect", "orElse", "filter"]
                : ["unwrapOr", "unwrapOrElse", "expect", "expectErr", "ok", "err"]
            if gatedMethods.contains(methodName) && containsLocalType(targetType, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot call '\(methodName)' on '\(targetType.descriptionName)' with local payload; use 'match' instead"
                )
            }
        }
        let desugarCanonical: String?
        if isOptional {
            switch methodName {
            case "unwrapOrElse", "orElse", "filter":
                desugarCanonical = "std.optional.\(methodName)"
            default:
                desugarCanonical = nil
            }
        } else {
            desugarCanonical = (methodName == "unwrapOrElse") ? "std.result.unwrapOrElse" : nil
        }
        guard let canonicalFn = desugarCanonical,
              ctx.program.env.lookupFunctionByCanonical(canonicalFn) != nil else {
            return nil
        }
        if containsLocalType(targetType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot call '\(methodName)' on '\(targetType.descriptionName)' with local payload; use 'match' instead"
            )
        }
        let isExplicitTake: Bool
        let innerTarget: LilaExpr
        if case .take(let inner) = targetExpr {
            isExplicitTake = true
            innerTarget = inner
        } else {
            isExplicitTake = false
            innerTarget = targetExpr
        }
        if ctx.readOnlyConditionContext != nil {
            if let syncDesc = containsSyncPtr(targetType, ctx: ctx),
               let cond = ctx.readOnlyConditionContext {
                throw LilaCompileError.pureReadConditionViolation(
                    "cannot call '\(methodName)' on '\(targetType.descriptionName)' containing '\(syncDesc)' inside \(cond.description)"
                )
            }
            if isExplicitTake
                || isNonCopyable(targetType, ctx: ctx)
                || isAbstractType(targetType, ctx: ctx) {
                try PureReadConditionValidator.forbidTake(ctx: ctx)
            }
        }
        let isAddressableTarget: Bool = {
            switch innerTarget {
            case .variable, .memberAccess, .subscriptAccess, .selfRef:
                return true
            default:
                return false
            }
        }()
        let recvMarker: LilaArgMarker = (isExplicitTake || (isNonCopyable(targetType, ctx: ctx) && isAddressableTarget)) ? .take : .none
        let recvArg = LilaCallArg(marker: recvMarker, expr: innerTarget)
        let _ = loweredTarget
        let (callExpr, callType, _) = try checkExprFull(
            .call(name: canonicalFn, args: [recvArg] + args),
            expectedType: expectedType,
            ctx: &ctx
        )
        return (callExpr, callType)
    }

    private static func checkUnionOwnMethodCall(
        targetExpr: LilaExpr,
        methodName: String,
        rawTargetType: LilaType,
        targetType: LilaType,
        loweredTarget: LilaExpr,
        args: [LilaCallArg],
        unionDef: CheckedUnionDef,
        method: LilaObjectMethod,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]?,
        preCheckedArgProvenances: [TwoComponentProvenance]?,
        receiverProvenance: TwoComponentProvenance,
        genericMethodCallTypeArgs: [LilaType]? = nil,
        invocationCaptureBox: InvocationMethodCaptureBox? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let isInvocationCapture = invocationCaptureBox != nil
        if method.visibility == .private && ctx.callable.objectType != unionDef.name {
            throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
        }
        let unionBaseName = baseNominalDisplayName(unionDef.name)
        let isMetadataUnionMethod = unionDef.isBuiltIn
            || LilaStdlibNames.channelsResultUnionNames.contains(unionBaseName)
        let targetContainsSync = containsSyncPtr(targetType, ctx: ctx) != nil
        if targetContainsSync && !method.isConsuming && !isMetadataUnionMethod
            && isNonCopyable(targetType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot call non-consuming method '\(methodName)' on non-copyable '\(targetType.descriptionName)' containing a sync pointer; use a 'take fn' method or consuming 'match take'"
            )
        }
        if targetContainsSync && !isMetadataUnionMethod, let cond = ctx.readOnlyConditionContext {
            throw LilaCompileError.pureReadConditionViolation(
                "cannot call method '\(methodName)' on '\(targetType.descriptionName)' containing a sync pointer inside \(cond.description); evaluate the method before the condition"
            )
        }
        if method.isMutating {
            try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
        }
        try PureReadConditionValidator.forbidChannelEndpointClone(
            receiverType: targetType,
            methodName: methodName,
            ctx: ctx
        )
        try PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncPtr(
            receiverType: targetType,
            methodName: methodName,
            params: method.params,
            ctx: ctx
        )
        var mEffects = effectiveMemberEffects(method.annotations, on: unionDef)
        if method.isConsuming {
            mEffects.formUnion(builtInOptionalOrResultDropEffects(
                unionType: targetType,
                methodName: methodName,
                ctx: ctx
            ))
        }
        let allowContainedLocal = ctx.callable.isPure && mEffects == .contained
        let isUnannotatedDefault = !method.annotations.hasExplicitEffectAnnotation && !unionDef.annotations.hasExplicitEffectAnnotation
        let unionMethodKey = "method:\(unionDef.callGraphID).\(method.name)"
        let adaptsSummary = method.annotations.adaptsEffects
            ? ctx.program.adaptsSummaries[unionMethodKey]
            : nil
        let adaptsScope = ctx.callable.isAdaptsScope
        let isSelfRecursion = (unionMethodKey == ctx.callable.key)
        if !isInvocationCapture {
            if method.annotations.adaptsEffects && adaptsScope {
                ctx.callable.sawAdaptingOperation = true
                try ctx.withAdaptingOperation { inner in
                    try requireEffects(
                        mEffects,
                        operation: "method '\(targetType.descriptionName).\(methodName)'",
                        recordUsage: !isSelfRecursion,
                        isUnannotatedCalleeDefault: isUnannotatedDefault,
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                    if !allowContainedLocal {
                        try requirePureCall(
                            calleeIsPure: mEffects.isPure,
                            operation: "method '\(targetType.descriptionName).\(methodName)'",
                            recordUsage: !isSelfRecursion,
                            ctx: &inner
                        )
                    }
                }
            } else {
                try requireEffects(
                    mEffects,
                    operation: "method '\(targetType.descriptionName).\(methodName)'",
                    recordUsage: !isSelfRecursion,
                    isUnannotatedCalleeDefault: isUnannotatedDefault,
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
                if !allowContainedLocal {
                    try requirePureCall(
                        calleeIsPure: mEffects.isPure,
                        operation: "method '\(targetType.descriptionName).\(methodName)'",
                        recordUsage: !isSelfRecursion,
                        ctx: &ctx
                    )
                }
            }
        }
        let consumingRecv: ConsumingReceiverResolution?
        if method.isConsuming {
            consumingRecv = try validateAndConsumeReceiverForConsumingMethod(
                targetExpr: targetExpr,
                methodName: methodName,
                rawTargetType: rawTargetType,
                targetType: targetType,
                loweredTarget: loweredTarget,
                ctx: &ctx
            )
        } else {
            consumingRecv = nil
        }
        if LilaStrictnessTracker.isResultType(targetType) {
            if case .take(let inner) = targetExpr {
                ctx.program.strictness.consumeResultValueIfVariable(inner, env: ctx.program.env)
            } else {
                ctx.program.strictness.consumeResultValueIfVariable(targetExpr, env: ctx.program.env)
            }
        }
        let recvPath = consumingRecv?.receiverPath ?? resolveAccessPath(for: targetExpr, ctx: ctx)
        if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
           pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
            throw DiagnosticBuilder.cannotDeriveViewThroughSyncPtr(method: methodName)
        }
        if let rPath = recvPath, consumingRecv == nil {
            try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: false, ctx: ctx)
        }
        let bypassRules = !args.isEmpty && args.allSatisfy(\.isTypespecResolved)
        let slots = try resolveCallArguments(
            args: args,
            params: method.params,
            callableName: "\(targetType.descriptionName).\(methodName)",
            bypassRulesForTypespec: bypassRules,
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        let alignedPreChecked = preCheckedArgs.map { pre in
            slots.map { slot -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < pre.count else { return nil }
                return pre[srcIdx]
            }
        }
        let alignedPreProvs = preCheckedArgProvenances.map { provs in
            slots.map { slot -> TwoComponentProvenance in
                guard let srcIdx = slot.sourceArgIndex, srcIdx < provs.count else { return .empty }
                return provs[srcIdx]
            }
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: method.params,
            preChecked: alignedPreChecked,
            preCheckedProvenances: alignedPreProvs,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            receiverIsExclusive: consumingRecv?.isExclusive ?? false,
            calleeEffects: mEffects,
            defaultContext: .forUnionMember(unionDef),
            ctx: &ctx,
            stripMismatchedLabels: false
        )
        if let moveKey = consumingRecv?.moveKey {
            ctx.flow.markMoved(moveKey)
        }
        if !isInvocationCapture {
            if (allowContainedLocal || (method.annotations.adaptsEffects && adaptsScope && ctx.callable.adaptsBaseEffects.isPure))
                && !isContainedDirectCallLocalSafe(
                    params: method.params,
                    args: fullArgs,
                    argProvenances: argProvenances,
                    receiverExpr: targetExpr,
                    receiverProvenance: receiverProvenance,
                    receiverIsMutating: method.isConsuming,
                    ctx: ctx
                ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' method '\(targetType.descriptionName).\(methodName)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: method.params,
                args: fullArgs,
                argProvenances: argProvenances,
                receiverExpr: targetExpr,
                receiverProvenance: receiverProvenance,
                receiverIsMutating: method.isConsuming,
                ctx: ctx
            )
        }
        if method.annotations.adaptsEffects, let summary = adaptsSummary {
            let objectDisplay = baseNominalDisplayName(unionDef.name)
            let headerBound = adaptsUnionHeaderBound(unionDef)
            try enforceAdaptsMemberHeaderBound(
                summary: summary,
                objectDisplayName: objectDisplay,
                memberName: methodName,
                memberEffects: summary.effectiveEffects,
                objectBound: headerBound
            )
            if !isInvocationCapture {
                if adaptsScope {
                    propagateAdaptsSummary(
                        summary,
                        calleeKey: unionMethodKey,
                        params: method.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        receiverExpr: targetExpr,
                        receiverProvenance: receiverProvenance,
                        ctx: ctx
                    )
                } else {
                    try enforceAdaptsSpecializationAtCallSite(
                        summary: summary,
                        calleeDisplayName: "\(targetType.descriptionName).\(methodName)",
                        params: method.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        receiverExpr: targetExpr,
                        receiverProvenance: receiverProvenance,
                        receiverIsMutating: method.isConsuming,
                        ctx: &ctx
                    )
                }
            }
        } else if !isInvocationCapture && method.annotations.adaptsEffects && adaptsScope, adaptsSummary == nil {
            registerAdaptsDependencyEdge(
                calleeKey: unionMethodKey,
                args: fullArgs,
                argProvenances: argProvenances,
                receiverExpr: targetExpr,
                receiverProvenance: receiverProvenance,
                ctx: ctx
            )
        }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: method.annotations.lifetime,
            isMethod: true,
            isMutatingMethod: false,
            returnType: method.returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: method.params,
            targetExpr: targetExpr,
            args: fullArgs,
            ctx: ctx
        )
        let argPaths = fullArgs.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: method.params,
            receiverType: targetType,
            receiverPath: recvPath,
            receiverProvenance: receiverProvenance,
            returnIsMutable: containsMutableLocal(method.returnType, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            targetExpr: targetExpr,
            argExprs: fullArgs.map(\.expr),
            ctx: ctx
        )
        let resolvedTarget = consumingRecv?.loweredTarget ?? loweredTarget
        if let box = invocationCaptureBox {
            box.method = method
            box.methodName = method.name
            box.receiverExpr = resolvedTarget
            box.rawTargetExpr = targetExpr
            box.rawTargetType = rawTargetType
            box.targetType = targetType
            box.receiverProvenance = receiverProvenance
            box.receiverPath = recvPath
            box.loweredArgs = loweredArgs
            box.rawArgExprs = fullArgs.map(\.expr)
            box.argProvenances = argProvenances
            box.returnType = method.returnType
            box.effects = (method.annotations.adaptsEffects ? adaptsSummary?.effectiveEffects : nil) ?? mEffects
            box.isMutating = method.isMutating
            box.isConsuming = method.isConsuming
            box.genericTypeArgs = genericMethodCallTypeArgs
            box.ownerName = unionDef.name
            box.isObject = false
            box.isLocalOwner = false
        }
        if let genericTypeArgs = genericMethodCallTypeArgs {
            return (.genericMethodCall(target: resolvedTarget, method: method.name, typeArgs: genericTypeArgs, args: loweredArgs), method.returnType, nil)
        }
        return (.methodCall(target: resolvedTarget, method: method.name, args: loweredArgs), method.returnType, nil)
    }

    static func effectiveEffects(for sig: CheckedFunctionSig) -> LilaEffectSet {
        if sig.isComptime {
            return sig.annotations.effectiveEffects(default: .contained)
        }
        let defaultEff: LilaEffectSet = (sig.canonicalName == "main" && sig.definingScopeDepth == 0) ? .all : .unannotatedDefault
        return sig.annotations.effectiveEffects(default: defaultEff)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on obj: CheckedObjectDef) -> LilaEffectSet {
        if ann.isPure || obj.annotations.isPure {
            return .pure
        }
        let objDefault = obj.annotations.effectiveEffects(default: obj.isSynchronized ? .contained : .unannotatedDefault)
        return ann.effectiveEffects(default: objDefault)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on unionDef: CheckedUnionDef) -> LilaEffectSet {
        if ann.isPure || unionDef.annotations.isPure {
            return .pure
        }
        let uDefault = unionDef.annotations.effectiveEffects(default: .unannotatedDefault)
        return ann.effectiveEffects(default: uDefault)
    }

    static func checkArrayLiteral(
        _ elements: [LilaExpr],
        arrayInScope: Bool,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let arrayVisible = arrayInScope && ctx.program.env.lookupObject(LilaStdlibNames.array) != nil

        let effectiveExpected: LilaType? = {
            guard let exp = expectedType else { return nil }
            if case .generic = exp { return exp }
            if let underlying = ctx.program.env.immediateNewtypeUnderlying(exp),
               case .generic(let baseName, _) = underlying,
               (baseName == LilaStdlibNames.fixedArray || baseName == LilaStdlibNames.array) {
                return underlying
            }
            return nil
        }()

        if let exp = effectiveExpected, case .generic(let baseName, let typeArgs) = exp {
            if baseName == LilaStdlibNames.fixedArray {
                guard ctx.program.env.lookupObject(LilaStdlibNames.fixedArray) != nil else {
                    throw LilaCompileError.undefinedType("FixedArray")
                }
                guard typeArgs.count == 2,
                      case .constant(.int(let n)) = typeArgs[1] else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "invalid FixedArray type arguments in '\(exp.descriptionName)'"
                    )
                }
                let elemType = typeArgs[0]
                guard n >= 0 else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "FixedArray size must be non-negative, found \(n)"
                    )
                }
                guard Int64(elements.count) == n else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "FixedArray<\(elemType.descriptionName), \(n)> expects \(n) element(s), found \(elements.count)"
                    )
                }
                var loweredElems: [LilaExpr] = []
                let expectedElType = expectedExprHint(for: elemType)
                for el in elements {
                    let finalEl = try checkArrayLiteralElement(
                        el,
                        expectedElType: expectedElType,
                        elemType: elemType,
                        containerDescription: "a FixedArray",
                        literalContext: "FixedArray literal",
                        ctx: &ctx
                    )
                    loweredElems.append(finalEl)
                }
                try ensureTypeReady(exp, ctx: &ctx)
                let mangled = mangleType(exp)
                return (
                    .constructObjectDirect(
                        typeName: mangled,
                        fields: [
                            LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                        ]
                    ),
                    exp
                )
            }

            if baseName == LilaStdlibNames.array {
                guard ctx.program.env.lookupObject(LilaStdlibNames.array) != nil else {
                    throw LilaCompileError.undefinedType("Array")
                }
                guard typeArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: "Array", expected: 1, actual: typeArgs.count)
                }
                let elemType = typeArgs[0]
                var loweredElems: [LilaExpr] = []
                let expectedElType = expectedExprHint(for: elemType)
                for el in elements {
                    let finalEl = try checkArrayLiteralElement(
                        el,
                        expectedElType: expectedElType,
                        elemType: elemType,
                        containerDescription: "an Array",
                        literalContext: "Array literal",
                        ctx: &ctx
                    )
                    loweredElems.append(finalEl)
                }
                try ensureTypeReady(exp, ctx: &ctx)
                let mangled = mangleType(exp)
                return (
                    .constructObjectDirect(
                        typeName: mangled,
                        fields: [
                            LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                            LilaFieldInit(name: "len", expr: .int64(Int64(elements.count))),
                            LilaFieldInit(name: "cap", expr: .int64(Int64(elements.count))),
                        ]
                    ),
                    exp
                )
            }
        }

        if let exp = expectedType {
            throw LilaCompileError.typeMismatch(expected: exp.descriptionName, actual: "array literal")
        }

        guard arrayVisible else {
            throw LilaCompileError.undefinedType("Array")
        }
        guard !elements.isEmpty else {
            throw LilaCompileError.invalidArrayLiteral(
                "cannot infer element type of empty array literal; add an explicit type annotation"
            )
        }

        let seedIdx = elements.firstIndex(where: { !isUntypedNumericExpr($0) }) ?? 0
        let seedChecked = try checkExprFull(elements[seedIdx], expectedType: nil, ctx: &ctx)
        var elemType = seedChecked.type
        var preCheckedByIndex: [Int: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)] = [seedIdx: seedChecked]

        let seedIsCallable: Bool = {
            if elemType.functionSignature != nil { return true }
            if let info = unboxedCallableInfo(for: elemType, env: ctx.program.env),
               info.kind == .functionItem || (info.kind == .closure && !info.takesSelf) {
                return true
            }
            return false
        }()
        if seedIsCallable && elements.count >= 2 {
            var elementTypes: [LilaType] = Array(repeating: elemType, count: elements.count)
            var allChecked = true
            let savedState = ctx.captureSpeculativeState()
            for (i, el) in elements.enumerated() where i != seedIdx {
                do {
                    let checked = try checkExprFull(el, expectedType: nil, ctx: &ctx)
                    preCheckedByIndex[i] = checked
                    elementTypes[i] = checked.type
                } catch {
                    ctx.restoreSpeculativeState(savedState)
                    preCheckedByIndex = [seedIdx: seedChecked]
                    allChecked = false
                    break
                }
            }
            if allChecked, let commonFn = commonErasedFunctionType(for: elementTypes, ctx: ctx) {
                elemType = commonFn
            }
        }

        guard elemType != .void && ctx.program.env.eraseToRuntimeType(elemType) != .void else {
            throw LilaCompileError.invalidArrayLiteral("array element cannot have type 'Void'")
        }
        var loweredElems: [LilaExpr] = []
        let expectedElType = expectedExprHint(for: elemType)
        for (i, el) in elements.enumerated() {
            let finalEl = try checkArrayLiteralElement(
                el,
                preChecked: preCheckedByIndex[i],
                expectedElType: expectedElType,
                elemType: elemType,
                containerDescription: "an Array",
                literalContext: "Array literal",
                ctx: &ctx
            )
            loweredElems.append(finalEl)
        }

        let arrType = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
        try ensureTypeReady(arrType, ctx: &ctx)
        let mangled = mangleType(arrType)
        return (
            .constructObjectDirect(
                typeName: mangled,
                fields: [
                    LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                    LilaFieldInit(name: "len", expr: .int64(Int64(elements.count))),
                    LilaFieldInit(name: "cap", expr: .int64(Int64(elements.count))),
                ]
            ),
            arrType
        )
    }

    private static func checkArrayLiteralElement(
        _ el: LilaExpr,
        preChecked: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? = nil,
        expectedElType: LilaType,
        elemType: LilaType,
        containerDescription: String,
        literalContext: String,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let checked: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)
        if let pre = preChecked {
            checked = pre
        } else {
            checked = try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
        }
        let (checkedEl, elType, elIso) = checked
        if case .selfRef = el, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = elIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in an array literal")
        }
        if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw DiagnosticBuilder.localTypeCannotBeStored(type: elType, container: containerDescription)
        }
        let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: el,
            loweredValue: checkedEl,
            inferredType: elType,
            targetType: elemType,
            isMutableBinding: true,
            contextDesc: "\(literalContext) element",
            ctx: &ctx
        )
        recordVariableEscape(el, type: elType, context: literalContext, ctx: &ctx)
        return finalEl
    }

    static func checkReflectCall(
        method: String,
        targetType rawTargetType: LilaType?,
        args rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard ctx.callable.isInComptimeContext else {
            throw LilaCompileError.comptimeUnsupportedOperation("'reflect.\(method)' can only be used in a 'comptime' context")
        }

        guard let descriptor = ReflectMethodTable.descriptor(named: method) else {
            throw LilaCompileError.undefinedMember(type: "reflect", member: method)
        }
        switch descriptor.category {
        case .typeTarget:
            return try checkReflectTypePropertyCall(
                descriptor: descriptor,
                rawTargetType: rawTargetType,
                rawArgs: rawArgs,
                ctx: &ctx
            )

        case .functionTarget:
            return try checkReflectFunctionPropertyCall(
                descriptor: descriptor,
                rawTargetType: rawTargetType,
                rawArgs: rawArgs,
                ctx: &ctx
            )

        case .annotationTarget:
            return try checkReflectAnnotationCall(
                descriptor: descriptor,
                rawTargetType: rawTargetType,
                rawArgs: rawArgs,
                ctx: &ctx
            )

        case .caller:
            switch method {
            case "callerSideEffects":
                if rawTargetType != nil || !rawArgs.isEmpty {
                    throw LilaCompileError.argumentCountMismatch(
                        expected: 0,
                        actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                    )
                }
                let ret = try reflectReturnType(descriptor.returnShape, ctx: &ctx)
                return (.reflectCall(method: "callerSideEffects", targetType: nil, args: []), ret)

            case "callerPermitsSideEffect":
                if rawTargetType != nil || rawArgs.count != 1 {
                    throw LilaCompileError.argumentCountMismatch(
                        expected: 1,
                        actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                    )
                }
                let (effExpr, effType) = try checkExpr(rawArgs[0], expectedType: .custom("ReflectSideEffect"), ctx: &ctx)
                guard effType == .custom("ReflectSideEffect") else {
                    throw LilaCompileError.typeMismatch(expected: "ReflectSideEffect", actual: effType.descriptionName)
                }
                let ret = try reflectReturnType(descriptor.returnShape, ctx: &ctx)
                return (.reflectCall(method: "callerPermitsSideEffect", targetType: nil, args: [effExpr]), ret)

            default:
                throw LilaCompileError.undefinedMember(type: "reflect", member: method)
            }
        }
    }

    private static func reflectReturnType(
        _ shape: ReflectReturnShape,
        ctx: inout CheckContext
    ) throws -> LilaType {
        let raw = shape.rawLilaType
        try ensureTypeReady(raw, ctx: &ctx)
        return raw
    }

    private static func makeReflectArrayType(
        _ elemType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaType {
        let arrType = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
        try ensureTypeReady(arrType, ctx: &ctx)
        return arrType
    }

    private static func resolveReflectTargetType(
        _ t: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaType {
        let r = try ctx.program.env.resolveType(t, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
        let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
        return try resolveAssociatedType(selfResolved, ctx: ctx)
    }

    private static func resolveReflectTargetAsTypeHandleExpr(
        _ t: LilaType?,
        ctx: inout CheckContext
    ) throws -> LilaExpr? {
        guard case .custom(let name) = t, ctx.callable.activeTypeParams[name] == nil else { return nil }
        if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name),
           binding.type == .reflectDescriptor(.typeInfo) {
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
            return .variable(name)
        }
        return nil
    }

    private static func registerReflectInvocationMetaIfUnique(
        origin: InvocationOrigin?,
        isAbstract: Bool,
        fallbackExpr: LilaExpr,
        method: String,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        if isAbstract {
            return fallbackExpr
        }
        if case .unique(let desc)? = origin {
            if ctx.callable.isCheckingAbstractComptimeFunction {
                return fallbackExpr
            }
            let key = ctx.freshSyntheticName(for: "__inv_meta")
            ctx.program.env.comptimeInvocationLiterals[key] = desc
            return .variable(key)
        }
        if case .unknown(let reason)? = origin {
            throw LilaCompileError.invocationNotStaticallyUnique(
                "invocation passed to 'reflect.\(method)' is not statically unique: \(reason)"
            )
        }
        throw LilaCompileError.invocationNotStaticallyUnique(
            "invocation passed to 'reflect.\(method)' must be statically unique"
        )
    }

    private static func resolveReflectQualifiedMemberTarget(
        base: LilaType,
        member: String,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        let typeName: String
        let ownerType: LilaType
        switch base {
        case .custom(let name):
            typeName = name
            ownerType = .custom(name)
        case .generic(let name, let args):
            typeName = name
            ownerType = .generic(name: name, args: args)
            try ensureTypeReady(ownerType, ctx: &ctx)
        default:
            return nil
        }
        let obj: CheckedObjectDef?
        let union: CheckedUnionDef?
        if case .generic = base {
            obj = try lookupCheckedObject(for: base, ctx: &ctx)
            union = obj == nil ? try lookupCheckedUnionInfo(for: base, ctx: &ctx)?.def : nil
        } else {
            obj = ctx.program.env.lookupObject(typeName)
            union = obj == nil ? ctx.program.env.lookupUnion(typeName) : nil
        }
        let structDef = (obj == nil && union == nil) ? ctx.program.env.lookupStruct(typeName) : nil
        let newtypeDef = (obj == nil && union == nil && structDef == nil) ? ctx.program.env.lookupNewtype(typeName) : nil
        guard obj != nil || union != nil || structDef != nil || newtypeDef != nil else { return nil }
        if obj?.associatedTypes[member] != nil || union?.associatedTypes[member] != nil {
            return nil
        }

        if let def = try inheritedDefaultInstanceMethod(named: member, on: ownerType, ctx: ctx) {
            return try resolveReflectDefaultMember(def, ctx: &ctx)
        }
        if let def = try inheritedDefaultStaticMethod(named: member, on: ownerType, ctx: ctx) {
            return try resolveReflectDefaultMember(def, ctx: &ctx)
        }

        if let methodDef = obj?.methods[member] ?? union?.methods[member] {
            let ownerKey: String = {
                if case .generic = base { return mangleType(base) }
                return obj?.name ?? union?.name ?? typeName
            }()
            let canonical = "\(ownerKey).\(member)"
            let sig = CheckedFunctionSig(
                annotations: methodDef.annotations,
                canonicalName: canonical,
                typeParams: methodDef.typeParams,
                params: methodDef.params,
                returnType: methodDef.returnType
            )
            let alias = "__LilaMethodRef_\(canonical)"
            ctx.program.env.instantiatedFunctions[canonical] = sig
            ctx.program.env.instantiatedFunctions[alias] = CheckedFunctionSig(
                annotations: methodDef.annotations,
                canonicalName: alias,
                typeParams: methodDef.typeParams,
                params: methodDef.params,
                returnType: methodDef.returnType
            )
            if !methodDef.typeParams.isEmpty {
                let alreadyEmitted = ctx.program.emittedMonoDeclsByDepth.values.contains { stmts in
                    stmts.contains { if case .funcDecl(_, _, _, let name, _, _, _, _, _, _) = $0 { return name == alias } else { return false } }
                }
                if !alreadyEmitted {
                    let stub: LilaStmt = .funcDecl(
                        visibility: .private,
                        annotations: .empty,
                        isComptime: false,
                        name: alias,
                        typeParams: [],
                        params: [],
                        returnType: .void,
                        isSingleExprBody: false,
                        body: [],
                        whereDecls: []
                    )
                    ctx.program.emittedMonoDeclsByDepth[0, default: []].append(stub)
                }
            }
            let effect = effectiveEffects(for: sig)
            let fnType = LilaType.function(
                params: methodDef.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: methodDef.returnType,
                effects: effect
            )
            return (.functionRef(alias), fnType)
        }
        if let staticDef = obj?.staticMethods[member] ?? union?.staticMethods[member], !staticDef.isStaticConstant {
            let ownerID = obj?.callGraphID ?? union?.callGraphID ?? typeName
            let canonical = staticFunctionCanonicalName(ownerCallGraphID: ownerID, member: member)
            let sig = CheckedFunctionSig(
                annotations: staticDef.annotations,
                canonicalName: canonical,
                params: staticDef.params,
                returnType: staticDef.returnType
            )
            ctx.program.env.instantiatedFunctions[canonical] = sig
            let effect = effectiveEffects(for: sig)
            let fnType = LilaType.function(
                params: staticDef.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: staticDef.returnType,
                effects: effect
            )
            return (.functionRef(canonical), fnType)
        }
        return nil
    }

    private static func resolveReflectDefaultMember(
        _ def: ResolvedTypespecDefault,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if !def.methodTypeParams.isEmpty {
            let canonical = "\(def.helperName).\(def.memberName)"
            let alias = "__LilaMethodRef_\(canonical)"
            let sig = CheckedFunctionSig(
                annotations: def.annotations,
                canonicalName: canonical,
                typeParams: def.methodTypeParams,
                params: def.params,
                returnType: def.returnType
            )
            ctx.program.env.instantiatedFunctions[canonical] = sig
            ctx.program.env.instantiatedFunctions[alias] = CheckedFunctionSig(
                annotations: def.annotations,
                canonicalName: alias,
                typeParams: def.methodTypeParams,
                params: def.params,
                returnType: def.returnType
            )
            let alreadyEmitted = ctx.program.emittedMonoDeclsByDepth.values.contains { stmts in
                stmts.contains { if case .funcDecl(_, _, _, let name, _, _, _, _, _, _) = $0 { return name == alias } else { return false } }
            }
            if !alreadyEmitted {
                let stub: LilaStmt = .funcDecl(
                    visibility: .private,
                    annotations: .empty,
                    isComptime: false,
                    name: alias,
                    typeParams: [],
                    params: [],
                    returnType: .void,
                    isSingleExprBody: false,
                    body: [],
                    whereDecls: []
                )
                ctx.program.emittedMonoDeclsByDepth[0, default: []].append(stub)
            }
            let effect = effectiveEffects(for: sig)
            let fnType = LilaType.function(
                params: def.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: def.returnType,
                effects: effect
            )
            return (.functionRef(alias), fnType)
        }
        guard let helper = ctx.program.env.lookupFunctionByCanonical(def.helperName) else {
            throw LilaCompileError.undefinedFunction(def.helperName)
        }
        let (monoName, _) = try specializeFunctionValue(
            sig: helper,
            typeArgs: def.helperTypeArgs,
            callName: def.helperName,
            ctx: &ctx
        )
        let methodSig = CheckedFunctionSig(
            annotations: def.annotations,
            canonicalName: monoName,
            params: def.params,
            returnType: def.returnType
        )
        // Reflection metadata for an inherited method exposes only its logical
        // parameters (never the lowered receiver slot of the helper).
        ctx.program.env.instantiatedFunctions[monoName] = methodSig
        let effect = effectiveEffects(for: methodSig)
        let fnType = LilaType.function(
            params: def.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
            returnType: def.returnType,
            effects: effect
        )
        return (.functionRef(monoName), fnType)
    }

    private static func resolveReflectTargetAsFunctionOrInvocationExpr(
        _ t: LilaType?,
        method: String,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        if case .associated(let base, let member) = t {
            return try resolveReflectQualifiedMemberTarget(base: base, member: member, ctx: &ctx)
        }
        guard case .custom(let name) = t else { return nil }
        if let paramT = comptimeParamType(name, ctx: ctx), paramT.functionSignature != nil {
            return (.variable(name), paramT)
        }
        if ctx.callable.activeTypeParams[name] == nil {
            if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) {
                if binding.type.functionSignature != nil {
                    try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                    return (.variable(name), binding.type)
                }
                if case .pointer(_, .invocation) = binding.type {
                    try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                    let metaExpr = try registerReflectInvocationMetaIfUnique(
                        origin: binding.invocationOrigin,
                        isAbstract: binding.isAbstractComptimeInvocation,
                        fallbackExpr: .variable(name),
                        method: method,
                        ctx: &ctx
                    )
                    return (metaExpr, binding.type)
                }
            }
            if let fn = ctx.program.env.lookupFunctionOrAlias(name) {
                guard fn.typeParams.isEmpty else {
                    throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
                }
                let fnEff = effectiveEffectsForFunctionValue(fn, ctx: ctx)
                let fnType = LilaType.function(
                    params: fn.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: fn.returnType,
                    effects: fnEff
                )
                return (.functionRef(fn.canonicalName), fnType)
            }
        }
        return nil
    }

    private static func checkReflectTypePropertyCall(
        descriptor: ReflectMethodDescriptor,
        rawTargetType: LilaType?,
        rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let method = descriptor.name
        let extraCount: Int
        let extraExpectedType: LilaType?
        switch descriptor.extraArgument {
        case .none:
            extraCount = 0
            extraExpectedType = nil
        case .string:
            extraCount = 1
            extraExpectedType = .string
        case .int:
            extraCount = 1
            extraExpectedType = .int64
        case .reflectSideEffect:
            extraCount = 1
            extraExpectedType = .custom("ReflectSideEffect")
        }
        func checkExtraArgs(_ args: [LilaExpr], startIndex: Int) throws -> [LilaExpr] {
            guard extraCount == 1, let expected = extraExpectedType else { return [] }
            guard args.count > startIndex else {
                throw LilaCompileError.argumentCountMismatch(expected: startIndex + extraCount, actual: args.count)
            }
            let (extraExpr, extraType) = try checkExpr(args[startIndex], expectedType: expected, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: extraType, expected: expected, ctx: &ctx)
            return [extraExpr]
        }
        let resolvedTargetType: LilaType?
        var outArgs: [LilaExpr] = []
        if let handleExpr = try resolveReflectTargetAsTypeHandleExpr(rawTargetType, ctx: &ctx) {
            guard rawArgs.count == extraCount else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + extraCount, actual: 1 + rawArgs.count)
            }
            resolvedTargetType = nil
            outArgs.append(handleExpr)
            outArgs.append(contentsOf: try checkExtraArgs(rawArgs, startIndex: 0))
        } else if let rawT = rawTargetType {
            guard rawArgs.count == extraCount else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + extraCount, actual: 1 + rawArgs.count)
            }
            let resolved = try resolveReflectTargetType(rawT, ctx: &ctx)
            try ensureTypeReady(resolved, ctx: &ctx)
            resolvedTargetType = resolved
            outArgs.append(contentsOf: try checkExtraArgs(rawArgs, startIndex: 0))
        } else {
            guard rawArgs.count == 1 + extraCount else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + extraCount, actual: rawArgs.count)
            }
            let (argExpr, argType) = try checkExpr(rawArgs[0], expectedType: nil, ctx: &ctx)
            guard argType == .reflectDescriptor(.typeInfo) else {
                throw LilaCompileError.typeMismatch(expected: "ReflectType", actual: argType.descriptionName)
            }
            resolvedTargetType = nil
            outArgs.append(argExpr)
            outArgs.append(contentsOf: try checkExtraArgs(rawArgs, startIndex: 1))
        }
        let retType = try reflectReturnType(descriptor.returnShape, ctx: &ctx)
        return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)
    }

    private static func checkReflectFunctionPropertyCall(
        descriptor: ReflectMethodDescriptor,
        rawTargetType: LilaType?,
        rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let method = descriptor.name
        let fnExpr: LilaExpr
        let fnType: LilaType
        if let resolvedPair = try resolveReflectTargetAsFunctionOrInvocationExpr(rawTargetType, method: method, ctx: &ctx) {
            guard rawArgs.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
            }
            (fnExpr, fnType) = resolvedPair
        } else if let rawT = rawTargetType {
            throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: rawT.descriptionName)
        } else {
            guard rawArgs.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
            }
            let (checkedExpr, checkedType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
            if case .pointer(_, .invocation) = checkedType {
                fnExpr = try registerReflectInvocationMetaIfUnique(
                    origin: ctx.lastExprInvocationOrigin,
                    isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                    fallbackExpr: checkedExpr,
                    method: method,
                    ctx: &ctx
                )
            } else {
                fnExpr = checkedExpr
            }
            fnType = checkedType
        }
        switch fnType {
        case .function, .erasedClosure, .pointer(_, .invocation):
            break
        default:
            throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: fnType.descriptionName)
        }
        let retType = try reflectReturnType(descriptor.returnShape, ctx: &ctx)
        return (.reflectCall(method: method, targetType: nil, args: [fnExpr]), retType)
    }

    private static func checkReflectAnnotationCall(
        descriptor: ReflectMethodDescriptor,
        rawTargetType: LilaType?,
        rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let method = descriptor.name
        let expectedExtra: Int
        let expectedExtraType: LilaType
        switch descriptor.extraArgument {
        case .none:
            expectedExtra = 0
            expectedExtraType = .string
        case .string:
            expectedExtra = 1
            expectedExtraType = .string
        case .int:
            expectedExtra = 1
            expectedExtraType = .int64
        case .reflectSideEffect:
            expectedExtra = 1
            expectedExtraType = .custom("ReflectSideEffect")
        }
        func checkExtraArg(_ args: [LilaExpr], at index: Int) throws -> LilaExpr? {
            guard expectedExtra == 1 else { return nil }
            let (effExpr, effType) = try checkExpr(args[index], expectedType: expectedExtraType, ctx: &ctx)
            guard effType == expectedExtraType else {
                throw LilaCompileError.typeMismatch(expected: expectedExtraType.descriptionName, actual: effType.descriptionName)
            }
            return effExpr
        }
        let resolvedTargetType: LilaType?
        var outArgs: [LilaExpr] = []
        if let fnPair = try resolveReflectTargetAsFunctionOrInvocationExpr(rawTargetType, method: method, ctx: &ctx) {
            guard rawArgs.count == expectedExtra else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
            }
            resolvedTargetType = nil
            outArgs.append(fnPair.0)
            if let extra = try checkExtraArg(rawArgs, at: 0) {
                outArgs.append(extra)
            }
        } else if let handleExpr = try resolveReflectTargetAsTypeHandleExpr(rawTargetType, ctx: &ctx) {
            guard rawArgs.count == expectedExtra else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
            }
            resolvedTargetType = nil
            outArgs.append(handleExpr)
            if let extra = try checkExtraArg(rawArgs, at: 0) {
                outArgs.append(extra)
            }
        } else if let rawT = rawTargetType {
            guard rawArgs.count == expectedExtra else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
            }
            if case .custom(let name) = rawT,
               ctx.callable.activeTypeParams[name] == nil,
               let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name),
               unboxedCallableInfo(for: binding.type, env: ctx.program.env) != nil {
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                resolvedTargetType = binding.type
            } else {
                resolvedTargetType = try resolveReflectTargetType(rawT, ctx: &ctx)
            }
            if let extra = try checkExtraArg(rawArgs, at: 0) {
                outArgs.append(extra)
            }
        } else {
            guard rawArgs.count == 1 + expectedExtra else {
                throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: rawArgs.count)
            }
            resolvedTargetType = nil
            let (firstExpr, firstType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
            switch firstType {
            case .function, .erasedClosure, .reflectDescriptor(.typeInfo):
                outArgs.append(firstExpr)
            case .pointer(_, .invocation):
                let metaExpr = try registerReflectInvocationMetaIfUnique(
                    origin: ctx.lastExprInvocationOrigin,
                    isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                    fallbackExpr: firstExpr,
                    method: method,
                    ctx: &ctx
                )
                outArgs.append(metaExpr)
            default:
                throw LilaCompileError.typeMismatch(expected: "function, Invocation, or ReflectType", actual: firstType.descriptionName)
            }
            if let extra = try checkExtraArg(rawArgs, at: 1) {
                outArgs.append(extra)
            }
        }
        let retType = try reflectReturnType(descriptor.returnShape, ctx: &ctx)
        return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)
    }

    static func checkReflectDescriptorMethod(
        _ rType: LilaReflectType,
        targetExpr: LilaExpr,
        method: String,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let label = args.first(where: { $0.label != nil })?.label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        func noArgs(_ ret: LilaType) throws -> (LilaExpr, LilaType) {
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            return (.methodCall(target: targetExpr, method: method, args: []), ret)
        }
        func oneArg(expected: LilaType, returning ret: LilaType) throws -> (LilaExpr, LilaType) {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: expected, ctx: &ctx)
            guard argType == expected else {
                throw LilaCompileError.typeMismatch(expected: expected.descriptionName, actual: argType.descriptionName)
            }
            return (.methodCall(target: targetExpr, method: method, args: [LilaCallArg(expr: checkedArg)]), ret)
        }

        guard let descriptor = ReflectDescriptorMethodTable.descriptor(named: method),
              descriptor.allowedTypes.contains(rType) else {
            throw LilaCompileError.undefinedMember(type: rType.descriptionName, member: method)
        }
        if descriptor.takesIndexArgument {
            return try oneArg(expected: .int64, returning: descriptor.returnShape.rawLilaType)
        }
        return try noArgs(descriptor.returnShape.rawLilaType)
    }

    // MARK: Custom Operator Lookup & Lowering

    static func resolveCustomUnaryOperator(
        op: LilaOperatorSymbol,
        rawOperand: LilaExpr,
        operandExpr: LilaExpr,
        operandType: LilaType,
        operandIsolation: IsolationOrigin?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        try OperatorRewriter.resolveUnary(
            op: op,
            rawOperand: rawOperand,
            operandExpr: operandExpr,
            operandType: operandType,
            operandIsolation: operandIsolation,
            ctx: &ctx
        )
    }

    static func resolveCustomBinaryOperator(
        op: LilaOperatorSymbol,
        rawLhs: LilaExpr,
        lhs: LilaExpr,
        lhsType: LilaType,
        lhsIsolation: IsolationOrigin?,
        rawRhs: LilaExpr,
        rhs: LilaExpr,
        rhsType: LilaType,
        rhsIsolation: IsolationOrigin?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        try OperatorRewriter.resolveBinary(
            op: op,
            rawLhs: rawLhs,
            lhs: lhs,
            lhsType: lhsType,
            lhsIsolation: lhsIsolation,
            rawRhs: rawRhs,
            rhs: rhs,
            rhsType: rhsType,
            rhsIsolation: rhsIsolation,
            ctx: &ctx
        )
    }

}
