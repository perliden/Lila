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
        if !ctx.closureCapturedPaths.isEmpty,
           let segs = extractCapturePathSegments(fullExpr),
           let (synName, synType, remaining) = resolveCapturedPathExpr(segs, ctx: ctx) {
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
                let needsIsoOrigin = fieldDef.visibility == .isolated
                    && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                    && !(objDef.isIsolated && !isNonCopyable(fieldDef.type, ctx: ctx) && containsLinkPtr(fieldDef.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil)
                let origin: IsolationOrigin? = needsIsoOrigin
                    ? IsolationOrigin(objectName: objDef.name, fieldName: member, pathDescription: "self.\(member)")
                    : nil
                ctx.lastExprDerivedThroughLink = containsLinkPtr(fieldDef.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
                return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: selfType.descriptionName)
            }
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
            (loweredTarget, rawTargetType, targetIsolation) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            ctx.isCheckingMemberAccessBase = savedMemberBaseFlag
        } catch {
            ctx.isCheckingMemberAccessBase = savedMemberBaseFlag
            throw error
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
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            guard let fieldCap = caps.fields[member] else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let (effectiveFieldType, downgradedFromLink) = projectedFieldType(fieldCap.type)
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(effectiveFieldType, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: effectiveFieldType, downgradedFromLink: downgradedFromLink)
            return (buildMemberExpr(downgradedFromLink: downgradedFromLink), effectiveFieldType, fieldIso)
        }
        if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let (effectiveFieldType, downgradedFromLink) = projectedFieldType(fieldDef.type)
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(effectiveFieldType, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: effectiveFieldType, downgradedFromLink: downgradedFromLink)
            return (buildMemberExpr(downgradedFromLink: downgradedFromLink), effectiveFieldType, fieldIso)
        } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            if fieldDef.visibility == .isolated {
                throw isolatedFieldAccessError(target: targetExpr, objName: objDef.name, fieldName: member, ctx: ctx)
            } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
            }
            let (effectiveFieldType, downgradedFromLink) = projectedFieldType(fieldDef.type)
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(effectiveFieldType, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: effectiveFieldType, downgradedFromLink: downgradedFromLink)
            return (buildMemberExpr(downgradedFromLink: downgradedFromLink), effectiveFieldType, fieldIso)
        } else {
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
        }
    }

    static func checkMethodCallExpr(
        targetExpr: LilaExpr,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        preCheckedTarget: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?, provenance: TwoComponentProvenance)? = nil,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedArgProvenances: [TwoComponentProvenance]? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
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
           case .function = fieldType {
            return try checkExprFull(
                .callValue(callee: .memberAccess(target: .selfRef, member: methodName), args: args),
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        let loweredTarget: LilaExpr
        let rawTargetType: LilaType
        let receiverProvenance: TwoComponentProvenance
        if let preT = preCheckedTarget {
            loweredTarget = preT.expr
            rawTargetType = preT.type
            receiverProvenance = preT.provenance
        } else {
            ctx.lastExprProvenance = .empty
            let (lt, rt) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            loweredTarget = lt
            rawTargetType = rt
            receiverProvenance = ctx.lastExprProvenance
        }
        let targetType = unwrapPointerPointee(rawTargetType)

        // 0. Compile-time reflection descriptor methods
        if case .reflectDescriptor(let rType) = targetType {
            guard ctx.callable.isInComptimeContext else {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "reflection descriptor '\(rType.descriptionName)' cannot be used outside 'comptime'"
                )
            }
            let (e, t) = try checkReflectDescriptorMethod(
                rType,
                targetExpr: loweredTarget,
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
            if let syncHit = containsSyncPtr(elemType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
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
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedLabels = ["start", "end", "body"]
            for (idx, arg) in args.enumerated() {
                if let label = arg.label, label != expectedLabels[idx] {
                    throw LilaCompileError.typeMismatch(expected: expectedLabels[idx], actual: label)
                }
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError("call-site marker mismatch for parameter '\(expectedLabels[idx])': expected no marker, found \(actDesc)"
                    )
                }
            }
            if isMut {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw DiagnosticBuilder.cannotDeriveViewThroughSyncMutPtr(method: methodName)
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: isMut, ctx: ctx)
                if isMut && ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                    throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: false)
                }
            }
            let (loweredStart, startType, _) = try checkExprFull(args[0].expr, expectedType: .int64, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: startType, expected: .int64, ctx: &ctx)
            let (loweredEnd, endType, _) = try checkExprFull(args[1].expr, expectedType: .int64, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: endType, expected: .int64, ctx: &ctx)

            let viewName = isMut ? LilaStdlibNames.mutSlice : LilaStdlibNames.slice
            let viewType: LilaType = .generic(name: viewName, args: [elemType])
            try ensureTypeReady(viewType, ctx: &ctx)

            let bodyExpectedType: LilaType = .function(
                params: [viewType],
                returnType: expectedType ?? .inferred,
                effects: ctx.callable.allowedEffects,
                isPure: false
            )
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
            let (loweredBody, rawBodyType, _) = try checkExprFull(args[2].expr, expectedType: bodyExpectedType, ctx: &ctx)
            ctx.isCheckingLocalClosureArg = prevLocalClos

            let bodyFnType = rawBodyType.pointeeType ?? rawBodyType
            guard case .function(let bParams, let bRet, let bEffects, let bPure) = bodyFnType else {
                throw LilaCompileError.typeMismatch(expected: "function (\(viewType.descriptionName)) -> ...", actual: rawBodyType.descriptionName)
            }
            guard bParams.count == 1 && isTypeAssignable(viewType, to: bParams[0]) else {
                throw LilaCompileError.typeMismatch(
                    expected: "(\(viewType.descriptionName)) -> ...",
                    actual: bodyFnType.descriptionName
                )
            }
            try requireEffects(bEffects, operation: "calling '\(methodName)' callback", ctx: &ctx)
            try requirePureCall(calleeIsPure: bPure, operation: "'\(methodName)' callback", ctx: &ctx)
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
            return (.callValue(callee: loweredBody, args: [LilaCallArg(expr: sliceExpr)]), bRet, nil)
        }

        // 1. Abstract type parameter / associated type method call
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            guard let candidateMethods = caps.methods[methodName], !candidateMethods.isEmpty else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
            let method = candidateMethods.first(where: { !$0.isMutating }) ?? candidateMethods[0]
            if method.isMutating {
                try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
            }
            let reqEffects = method.annotations.effectiveEffects(default: .outside)
            try requireEffects(reqEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            try requirePureCall(calleeIsPure: method.annotations.isPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            if method.isMutating {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw DiagnosticBuilder.cannotDeriveViewThroughSyncMutPtr(method: methodName)
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: true)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: method.isMutating,
                calleeEffects: reqEffects,
                ctx: &ctx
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
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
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
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 2. Concrete or generic object own method
        if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx), let method = objDef.methods[methodName] {
            if case .generic(let colBase, let colArgs) = targetType,
               [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(colBase),
               let elemType = colArgs.first {
                let borrowMethodsForSync: Set<String> = [
                    "at", "atMut", "tryAt", "tryAtMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                    "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut", "iter", "iterMut"
                ]
                if borrowMethodsForSync.contains(methodName),
                   let syncHit = containsSyncPtr(elemType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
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
            if method.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
            }
            if method.isMutating {
                try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
            }
            try PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncMutPtr(
                receiverType: targetType,
                methodName: methodName,
                params: method.params,
                ctx: ctx
            )
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: objDef)
            let methodKey = "method:\(objDef.callGraphID).\(methodName)"
            let isSelfRecursion = (methodKey == ctx.callable.key)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", recordUsage: !isSelfRecursion, ctx: &ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", recordUsage: !isSelfRecursion, ctx: &ctx)
            let isLiteralSelf: Bool
            if case .selfRef = targetExpr { isLiteralSelf = true } else { isLiteralSelf = false }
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
            if objDef.isIsolated {
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "isolated object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                    )
                }
            }
            if objDef.isSynchronized {
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "synchronized object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                    )
                }
                if !(isLiteralSelf && ctx.callable.syncObjectName == objDef.name) {
                    ctx.program.env.syncCallGraph.recordDirectViolation(
                        from: ctx.callable.key,
                        reason: "calls method '\(objDef.name).\(methodName)' on synchronized object '\(objDef.name)'"
                    )
                }
            } else if ctx.callable.activeTypeParams.isEmpty {
                let calleeKey = "method:\(objDef.callGraphID).\(methodName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(objDef.name).\(methodName)", for: calleeKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: calleeKey)
            }
            if method.isMutating && (!objDef.isSynchronized || isLiteralSelf) {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw DiagnosticBuilder.cannotDeriveViewThroughSyncMutPtr(method: methodName)
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw DiagnosticBuilder.cannotMutateWhileIterating(method: methodName, isMutating: true)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: method.isMutating,
                calleeEffects: mEffects,
                ctx: &ctx,
                stripMismatchedLabels: false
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
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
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
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 2b. Field holding a function value: `obj.callback(args)`
        if let fieldType = try functionFieldType(of: targetType, member: methodName, target: targetExpr, ctx: &ctx), case .function = fieldType {
            return try checkExprFull(
                .callValue(callee: .memberAccess(target: targetExpr, member: methodName), args: args),
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        // 2b2. Tag predicates (`isSome`/`isNone`/`isOk`/`isErr`) & gated combinator diagnostics on Optional/Result
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx),
           (uInfo.baseName == "Optional" || uInfo.baseName == "Result") {
            let tagPredicates: Set<String> = (uInfo.baseName == "Optional") ? ["isSome", "isNone"] : ["isOk", "isErr"]
            if tagPredicates.contains(methodName) && uInfo.def.methods[methodName] == nil {
                guard args.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
                if uInfo.baseName == "Result" {
                    ctx.program.strictness.consumeResultValueIfVariable(targetExpr, env: ctx.program.env)
                }
                return (.methodCall(target: loweredTarget, method: methodName, args: []), .bool, nil)
            }
            if uInfo.def.methods[methodName] == nil {
                let gatedMethods: Set<String> = (uInfo.baseName == "Optional")
                    ? ["unwrapOr", "unwrapOrElse", "expect", "orElse", "filter"]
                    : ["unwrapOr", "unwrapOrElse", "expect", "ok", "err"]
                if gatedMethods.contains(methodName) && containsLocalType(targetType, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot call '\(methodName)' on '\(targetType.descriptionName)' with local payload; use 'match' instead"
                    )
                }
            }
        }

        // 2c. Concrete or generic union own method
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx), let method = uInfo.def.methods[methodName] {
            if method.visibility == .private && ctx.callable.objectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
            }
            if method.isMutating {
                try PureReadConditionValidator.forbidMutatingMethod(methodName: methodName, ctx: ctx)
            }
            try PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncMutPtr(
                receiverType: targetType,
                methodName: methodName,
                params: method.params,
                ctx: ctx
            )
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: uInfo.def)
            let unionMethodKey = "method:\(uInfo.def.callGraphID).\(methodName)"
            let isSelfRecursion = (unionMethodKey == ctx.callable.key)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", recordUsage: !isSelfRecursion, ctx: &ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", recordUsage: !isSelfRecursion, ctx: &ctx)
            if LilaStrictnessTracker.isResultType(targetType) {
                ctx.program.strictness.consumeResultValueIfVariable(targetExpr, env: ctx.program.env)
            }
            if ctx.callable.activeTypeParams.isEmpty {
                let calleeKey = "method:\(uInfo.def.callGraphID).\(methodName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(uInfo.def.name).\(methodName)", for: calleeKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: calleeKey)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw DiagnosticBuilder.cannotDeriveViewThroughSyncMutPtr(method: methodName)
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: false, ctx: ctx)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: false,
                calleeEffects: mEffects,
                ctx: &ctx,
                stripMismatchedLabels: false
            )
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
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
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
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 3. Built-in methods on built-in value types (`compare`, `hash`)
        if targetType.isBuiltInValueType {
            switch methodName {
            case "compare":
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                let loweredArgs = try checkCallArguments(
                    args,
                    params: [LilaParam(name: "other", type: targetType)],
                    ctx: &ctx,
                    stripMismatchedLabels: true
                )
                return (.intrinsicCall(name: "__builtinCompare", typeArgs: [targetType], args: [loweredTarget, loweredArgs[0].expr]), .int64, nil)
            case "hash":
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).hash'", ctx: &ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).hash'", ctx: &ctx)
                _ = try checkCallArguments(args, params: [], ctx: &ctx)
                return (.intrinsicCall(name: "__builtinHash", typeArgs: [targetType], args: [loweredTarget]), .uint64, nil)
            default:
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
        }

        if (try? lookupCheckedStruct(for: targetType, ctx: &ctx)) != nil {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        if (try? lookupCheckedUnionInfo(for: targetType, ctx: &ctx)) != nil {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            _ = objDef
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
        }
        throw LilaCompileError.typeMismatch(expected: "object", actual: targetType.descriptionName)
    }

    static func effectiveEffects(for sig: CheckedFunctionSig) -> LilaEffectSet {
        if sig.isComptime { return .none }
        let defaultEff: LilaEffectSet = (sig.canonicalName == "main" && sig.definingScopeDepth == 0) ? .all : .outside
        return sig.annotations.effectiveEffects(default: defaultEff)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on obj: CheckedObjectDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || obj.annotations.isPure {
            return (.none, true)
        }
        let objDefault = obj.annotations.effectiveEffects(default: obj.isSynchronized ? .none : .outside)
        return (ann.effectiveEffects(default: objDefault), false)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on unionDef: CheckedUnionDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || unionDef.annotations.isPure {
            return (.none, true)
        }
        let uDefault = unionDef.annotations.effectiveEffects(default: .outside)
        return (ann.effectiveEffects(default: uDefault), false)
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
                let expectedElType = elemType.pointeeType ?? elemType
                for el in elements {
                    let (checkedEl, elType, elIso) = try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
                    if case .selfRef = el, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
                    }
                    if let origin = elIso {
                        throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in an array literal")
                    }
                    if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw DiagnosticBuilder.localTypeCannotBeStored(type: elType, container: "a FixedArray")
                    }
                    let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: el,
                        loweredValue: checkedEl,
                        inferredType: elType,
                        targetType: elemType,
                        isMutableBinding: true,
                        contextDesc: "FixedArray literal element",
                        ctx: &ctx
                    )
                    recordVariableEscape(el, type: elType, context: "FixedArray literal", ctx: &ctx)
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
                let expectedElType = elemType.pointeeType ?? elemType
                for el in elements {
                    let (checkedEl, elType, elIso) = try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
                    if case .selfRef = el, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
                    }
                    if let origin = elIso {
                        throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in an array literal")
                    }
                    if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw DiagnosticBuilder.localTypeCannotBeStored(type: elType, container: "an Array")
                    }
                    let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: el,
                        loweredValue: checkedEl,
                        inferredType: elType,
                        targetType: elemType,
                        isMutableBinding: true,
                        contextDesc: "Array literal element",
                        ctx: &ctx
                    )
                    recordVariableEscape(el, type: elType, context: "Array literal", ctx: &ctx)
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
        let elemType = seedChecked.type
        guard elemType != .void && ctx.program.env.eraseToRuntimeType(elemType) != .void else {
            throw LilaCompileError.invalidArrayLiteral("array element cannot have type 'Void'")
        }
        var loweredElems: [LilaExpr] = []
        let expectedElType = elemType.pointeeType ?? elemType
        for (i, el) in elements.enumerated() {
            let (checkedEl, elType, elIso) = (i == seedIdx)
                ? seedChecked
                : try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
            if case .selfRef = el, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
            }
            if let origin = elIso {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in an array literal")
            }
            if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw DiagnosticBuilder.localTypeCannotBeStored(type: elType, container: "an Array")
            }
            let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: el,
                loweredValue: checkedEl,
                inferredType: elType,
                targetType: elemType,
                isMutableBinding: true,
                contextDesc: "Array literal element",
                ctx: &ctx
            )
            recordVariableEscape(el, type: elType, context: "Array literal", ctx: &ctx)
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

    static func checkReflectCall(
        method: String,
        targetType rawTargetType: LilaType?,
        args rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard ctx.callable.isInComptimeContext else {
            throw LilaCompileError.comptimeUnsupportedOperation("'reflect.\(method)' can only be used in a 'comptime' context")
        }

        func makeReflectArrayType(_ elemType: LilaType) throws -> LilaType {
            let arrType = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
            try ensureTypeReady(arrType, ctx: &ctx)
            return arrType
        }

        func resolveTargetType(_ t: LilaType) throws -> LilaType {
            let r = try ctx.program.env.resolveType(t, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            return try resolveAssociatedType(selfResolved, ctx: ctx)
        }

        func resolveTargetAsTypeHandleExpr(_ t: LilaType?) throws -> LilaExpr? {
            guard case .custom(let name) = t, ctx.callable.activeTypeParams[name] == nil else { return nil }
            if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name),
               binding.type == .reflectDescriptor(.typeInfo) {
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                return .variable(name)
            }
            return nil
        }

        func registerInvocationMetaIfUnique(
            origin: InvocationOrigin?,
            isAbstract: Bool,
            fallbackExpr: LilaExpr
        ) throws -> LilaExpr {
            if isAbstract {
                return fallbackExpr
            }
            if case .unique(let desc)? = origin {
                if ctx.callable.isCheckingAbstractComptimeFunction {
                    return fallbackExpr
                }
                let key = ctx.program.env.freshCanonicalName(for: "__inv_meta")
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

        func resolveTargetAsFunctionOrInvocationExpr(_ t: LilaType?) throws -> (LilaExpr, LilaType)? {
            guard case .custom(let name) = t else { return nil }
            if let paramT = comptimeParamType(name, ctx: ctx), case .function = paramT {
                return (.variable(name), paramT)
            }
            if ctx.callable.activeTypeParams[name] == nil {
                if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) {
                    if case .function = binding.type {
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                        return (.variable(name), binding.type)
                    }
                    if case .pointer(_, .invocation) = binding.type {
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
                        let metaExpr = try registerInvocationMetaIfUnique(
                            origin: binding.invocationOrigin,
                            isAbstract: binding.isAbstractComptimeInvocation,
                            fallbackExpr: .variable(name)
                        )
                        return (metaExpr, binding.type)
                    }
                }
                if let fn = ctx.program.env.lookupFunctionOrAlias(name) {
                    guard fn.typeParams.isEmpty else {
                        throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
                    }
                    let fnEff = effectiveEffects(for: fn)
                    let fnType = LilaType.function(
                        params: fn.params.map(\.type),
                        returnType: fn.returnType,
                        effects: fnEff,
                        isPure: fn.annotations.isPure
                    )
                    return (.functionRef(fn.canonicalName), fnType)
                }
            }
            return nil
        }

        switch method {
        case "name", "kind", "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal", "isUnion", "isNewtype",
             "isFunction", "isPointer", "isArray", "pointee", "pointerAccess",
             "isPointerMutable", "hasDeinit", "isNoDeinit", "isFrozen", "elementType", "underlyingType", "isVoid",
             "isConcrete", "isInvocation", "isThreadHandle", "typeOf",
             "fields", "variants", "getObjSideEffects":
            let resolvedTargetType: LilaType?
            let outArgs: [LilaExpr]
            if let handleExpr = try resolveTargetAsTypeHandleExpr(rawTargetType) {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs = [handleExpr]
            } else if let rawT = rawTargetType {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = try resolveTargetType(rawT)
                outArgs = []
            } else {
                guard rawArgs.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
                }
                let (argExpr, argType) = try checkExpr(rawArgs[0], expectedType: nil, ctx: &ctx)
                guard argType == .reflectDescriptor(.typeInfo) else {
                    throw LilaCompileError.typeMismatch(expected: "ReflectType", actual: argType.descriptionName)
                }
                resolvedTargetType = nil
                outArgs = [argExpr]
            }
            let retType: LilaType
            switch method {
            case "name", "kind": retType = .string
            case "pointerAccess": retType = .custom("ReflectPointerAccess")
            case "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal", "isUnion", "isNewtype",
                 "isFunction", "isPointer", "isArray", "isPointerMutable",
                 "hasDeinit", "isNoDeinit", "isFrozen",
                 "isVoid", "isConcrete", "isInvocation", "isThreadHandle": retType = .bool
            case "pointee", "elementType", "underlyingType", "typeOf": retType = .reflectDescriptor(.typeInfo)
            case "fields": retType = try makeReflectArrayType(.reflectDescriptor(.fieldInfo))
            case "variants": retType = try makeReflectArrayType(.reflectDescriptor(.variantInfo))
            case "getObjSideEffects": retType = try makeReflectArrayType(.custom("ReflectSideEffect"))
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)

        case "params", "args", "returnType", "getFuncSideEffects":
            let fnExpr: LilaExpr
            let fnType: LilaType
            if let resolvedPair = try resolveTargetAsFunctionOrInvocationExpr(rawTargetType) {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                (fnExpr, fnType) = resolvedPair
            } else if rawTargetType == nil {
                guard rawArgs.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
                }
                let (checkedExpr, checkedType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
                if case .pointer(_, .invocation) = checkedType {
                    fnExpr = try registerInvocationMetaIfUnique(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        fallbackExpr: checkedExpr
                    )
                } else {
                    fnExpr = checkedExpr
                }
                fnType = checkedType
            } else {
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: rawTargetType!.descriptionName)
            }
            switch fnType {
            case .function, .pointer(_, .invocation):
                break
            default:
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: fnType.descriptionName)
            }
            let retType: LilaType
            switch method {
            case "params", "args": retType = try makeReflectArrayType(.reflectDescriptor(.paramInfo))
            case "returnType": retType = .reflectDescriptor(.typeInfo)
            case "getFuncSideEffects": retType = try makeReflectArrayType(.custom("ReflectSideEffect"))
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: nil, args: [fnExpr]), retType)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let expectedExtra = (method == "hasAnnotation" || method == "hasSideEffect") ? 1 : 0
            let expectedExtraType: LilaType = (method == "hasSideEffect") ? .custom("ReflectSideEffect") : .string
            let resolvedTargetType: LilaType?
            var outArgs: [LilaExpr] = []
            if let fnPair = try resolveTargetAsFunctionOrInvocationExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(fnPair.0)
                if expectedExtra == 1 {
                    let (effExpr, effType) = try checkExpr(rawArgs[0], expectedType: expectedExtraType, ctx: &ctx)
                    guard effType == expectedExtraType else {
                        throw LilaCompileError.typeMismatch(expected: expectedExtraType.descriptionName, actual: effType.descriptionName)
                    }
                    outArgs.append(effExpr)
                }
            } else if let handleExpr = try resolveTargetAsTypeHandleExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(handleExpr)
                if expectedExtra == 1 {
                    let (effExpr, effType) = try checkExpr(rawArgs[0], expectedType: expectedExtraType, ctx: &ctx)
                    guard effType == expectedExtraType else {
                        throw LilaCompileError.typeMismatch(expected: expectedExtraType.descriptionName, actual: effType.descriptionName)
                    }
                    outArgs.append(effExpr)
                }
            } else if let rawT = rawTargetType {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = try resolveTargetType(rawT)
                if expectedExtra == 1 {
                    let (effExpr, effType) = try checkExpr(rawArgs[0], expectedType: expectedExtraType, ctx: &ctx)
                    guard effType == expectedExtraType else {
                        throw LilaCompileError.typeMismatch(expected: expectedExtraType.descriptionName, actual: effType.descriptionName)
                    }
                    outArgs.append(effExpr)
                }
            } else {
                guard rawArgs.count == 1 + expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: rawArgs.count)
                }
                resolvedTargetType = nil
                let (firstExpr, firstType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
                switch firstType {
                case .function, .reflectDescriptor(.typeInfo):
                    outArgs.append(firstExpr)
                case .pointer(_, .invocation):
                    let metaExpr = try registerInvocationMetaIfUnique(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        fallbackExpr: firstExpr
                    )
                    outArgs.append(metaExpr)
                default:
                    throw LilaCompileError.typeMismatch(expected: "function, Invocation, or ReflectType", actual: firstType.descriptionName)
                }
                if expectedExtra == 1 {
                    let (effExpr, effType) = try checkExpr(rawArgs[1], expectedType: expectedExtraType, ctx: &ctx)
                    guard effType == expectedExtraType else {
                        throw LilaCompileError.typeMismatch(expected: expectedExtraType.descriptionName, actual: effType.descriptionName)
                    }
                    outArgs.append(effExpr)
                }
            }
            let retType: LilaType
            switch method {
            case "annotations":
                retType = try makeReflectArrayType(.string)
            case "sideEffects":
                retType = try makeReflectArrayType(.custom("ReflectSideEffect"))
            case "isPure", "hasAnnotation", "hasSideEffect":
                retType = .bool
            default:
                retType = .void
            }
            return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)

        case "callerSideEffects":
            if rawTargetType != nil || !rawArgs.isEmpty {
                throw LilaCompileError.argumentCountMismatch(
                    expected: 0,
                    actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                )
            }
            return (.reflectCall(method: "callerSideEffects", targetType: nil, args: []), try makeReflectArrayType(.custom("ReflectSideEffect")))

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
            return (.reflectCall(method: "callerPermitsSideEffect", targetType: nil, args: [effExpr]), .bool)

        default:
            throw LilaCompileError.undefinedMember(type: "reflect", member: method)
        }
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

        switch (rType, method) {
        case (.typeInfo, "name"): return try noArgs(.string)
        case (.fieldInfo, "name"), (.fieldInfo, "typeName"): return try noArgs(.string)
        case (.fieldInfo, "type"): return try noArgs(.reflectDescriptor(.typeInfo))
        case (.fieldInfo, "isMutable"), (.fieldInfo, "isPublic"), (.fieldInfo, "isIsolated"): return try noArgs(.bool)
        case (.variantInfo, "name"): return try noArgs(.string)
        case (.variantInfo, "fieldCount"): return try noArgs(.int64)
        case (.variantInfo, "fieldName"), (.variantInfo, "fieldType"): return try oneArg(expected: .int64, returning: .string)
        case (.variantInfo, "fieldTypeHandle"): return try oneArg(expected: .int64, returning: .reflectDescriptor(.typeInfo))
        case (.paramInfo, "name"), (.paramInfo, "typeName"), (.paramInfo, "access"): return try noArgs(.string)
        case (.paramInfo, "type"): return try noArgs(.reflectDescriptor(.typeInfo))
        case (.paramInfo, "isMutable"), (.paramInfo, "isTransferred"): return try noArgs(.bool)
        default:
            throw LilaCompileError.undefinedMember(type: rType.descriptionName, member: method)
        }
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
