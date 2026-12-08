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
                let isCopyableConfinedInDomain = objDef.isIsolated
                    && !isNonCopyable(fieldDef.type, ctx: ctx)
                    && containsIsolatedPtr(fieldDef.type, ctx: ctx) != nil
                let origin: IsolationOrigin? = (fieldDef.visibility == .isolated && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx) && !isCopyableConfinedInDomain)
                    ? IsolationOrigin(objectName: objDef.name, fieldName: member, pathDescription: "self.\(member)")
                    : nil
                return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: selfType.descriptionName)
            }
        }
        ctx.lastExprProvenance = []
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
        if !ctx.isCheckingMemberAccessBase, let accessPath = resolveAccessPath(for: fullExpr, ctx: ctx) {
            try checkBorrowLocks(accessing: accessPath, through: fullExpr, isWrite: false, ctx: ctx)
        }
        let targetType = unwrapPointerPointee(rawTargetType)
        func setMemberProvenance(for fieldType: LilaType) {
            if containsLocalType(fieldType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                if !targetProvenance.isEmpty {
                    ctx.lastExprProvenance = targetProvenance
                } else if let p = resolveAccessPath(for: targetExpr, ctx: ctx) {
                    let mode: BorrowLockMode = containsLocalMutPtr(fieldType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) ? .exclusive : .read
                    ctx.lastExprProvenance = [ProvenanceRoot(path: p, mode: mode)]
                } else {
                    ctx.lastExprProvenance = []
                }
            } else {
                ctx.lastExprProvenance = []
            }
        }
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            guard let fieldCap = caps.fields[member] else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldCap.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldCap.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldCap.type, fieldIso)
        }
        if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldDef.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldDef.type, fieldIso)
        } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            if fieldDef.visibility == .isolated {
                throw isolatedFieldAccessError(target: targetExpr, objName: objDef.name, fieldName: member, ctx: ctx)
            } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldDef.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldDef.type, fieldIso)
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
        preCheckedTarget: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?, provenance: [ProvenanceRoot])? = nil,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedArgProvenances: [[ProvenanceRoot]]? = nil,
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
        let receiverProvenance: [ProvenanceRoot]
        if let preT = preCheckedTarget {
            loweredTarget = preT.expr
            rawTargetType = preT.type
            receiverProvenance = preT.provenance
        } else {
            ctx.lastExprProvenance = []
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
                throw LilaCompileError.pointerError(
                    "cannot borrow elements of '\(targetType.descriptionName)' (containing '\(syncHit)') via '\(methodName)'"
                )
            }
            let isMut = (methodName == "withMutSlice")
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
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: isMut, ctx: ctx)
                if isMut && ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                    throw LilaCompileError.pointerError("cannot call '\(methodName)' on collection while iterating over it in 'for..in'"
                    )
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
                    roots: [ProvenanceRoot(path: rPath, mode: isMut ? .exclusive : .read)]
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
            try requireEffects(bEffects, operation: "calling '\(methodName)' callback", ctx: ctx)
            try requirePureCall(calleeIsPure: bPure, operation: "'\(methodName)' callback", ctx: &ctx)
            if containsLocalType(bRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError("'\(methodName)' callback cannot return local view '\(bRet.descriptionName)'"
                )
            }
            ctx.lastExprProvenance = []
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
            let reqEffects = method.annotations.effectiveEffects(default: .none)
            try requireEffects(reqEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: method.annotations.isPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            if method.isMutating {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw LilaCompileError.pointerError("cannot call mutating method '\(methodName)' on collection while iterating over it in 'for..in'"
                )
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
                activeTypeParams: ctx.callable.activeTypeParams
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
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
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
                    "at", "atMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                    "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut"
                ]
                if borrowMethodsForSync.contains(methodName),
                   let syncHit = containsSyncPtr(elemType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot borrow elements of '\(targetType.descriptionName)' (containing '\(syncHit)') via '\(methodName)'"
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
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: objDef)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            let isLiteralSelf: Bool
            if case .selfRef = targetExpr { isLiteralSelf = true } else { isLiteralSelf = false }
            if objDef.isIsolated {
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "isolated object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                    )
                }
                if method.visibility == .private && !isLiteralSelf {
                    let touchesConfined = method.params.contains { containsIsolatedPtr($0.type, ctx: ctx) != nil }
                        || containsIsolatedPtr(method.returnType, ctx: ctx) != nil
                    if touchesConfined {
                        throw LilaCompileError.isolationError(
                            "private method '\(objDef.name).\(methodName)' referencing 'isolated ptr' can only be called on 'self', not on another instance"
                        )
                    }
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
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.flow.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw LilaCompileError.pointerError("cannot call mutating method '\(methodName)' on collection while iterating over it in 'for..in'"
                )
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
                activeTypeParams: ctx.callable.activeTypeParams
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
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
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

        // 2b2. `isSome()` / `isNone()` for non-copyable `Optional<T>`
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx),
           uInfo.baseName == "Optional" {
            if (methodName == "isSome" || methodName == "isNone") && uInfo.def.methods[methodName] == nil {
                guard args.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
                let someResult = (methodName == "isSome")
                let matchAst: LilaExpr = .matchExpr(
                    subject: loweredTarget,
                    arms: [
                        LilaMatchExprArm(
                            pattern: .variant(typeName: uInfo.runtimeName, name: "Some", subpatterns: [.wildcard]),
                            guardExpr: nil,
                            statements: [],
                            valueExpr: .boolean(someResult)
                        ),
                        LilaMatchExprArm(
                            pattern: .variant(typeName: uInfo.runtimeName, name: "None", subpatterns: []),
                            guardExpr: nil,
                            statements: [],
                            valueExpr: .boolean(!someResult)
                        ),
                    ]
                )
                return (matchAst, .bool, nil)
            }
        }

        // 2c. Concrete or generic union own method
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx), let method = uInfo.def.methods[methodName] {
            if method.visibility == .private && ctx.callable.objectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
            }
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: uInfo.def)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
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
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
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
                activeTypeParams: ctx.callable.activeTypeParams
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
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams),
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
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).compare'", ctx: ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                let loweredArgs = try checkCallArguments(
                    args,
                    params: [LilaParam(name: "other", type: targetType)],
                    ctx: &ctx,
                    stripMismatchedLabels: true
                )
                return (.intrinsicCall(name: "__builtinCompare", typeArgs: [targetType], args: [loweredTarget, loweredArgs[0].expr]), .int64, nil)
            case "hash":
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).hash'", ctx: ctx)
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
        let defaultEff: LilaEffectSet = (sig.canonicalName == "main" && sig.definingScopeDepth == 0) ? .all : .none
        return sig.annotations.effectiveEffects(default: defaultEff)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on obj: CheckedObjectDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || obj.annotations.isPure {
            return (.none, true)
        }
        let objDefault = obj.annotations.effectiveEffects(default: .none)
        return (ann.effectiveEffects(default: objDefault), false)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on unionDef: CheckedUnionDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || unionDef.annotations.isPure {
            return (.none, true)
        }
        let uDefault = unionDef.annotations.effectiveEffects(default: .none)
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
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = elIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                        )
                    }
                    if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in a FixedArray"
                        )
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
                try ensureIsolatedPtrAllowedInContext(exp, contextDesc: "array literal", ctx: ctx)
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
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = elIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                        )
                    }
                    if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in an Array"
                        )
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
                try ensureIsolatedPtrAllowedInContext(exp, contextDesc: "array literal", ctx: ctx)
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
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = elIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                )
            }
            if containsLocalType(elType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in an Array"
                )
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
        try ensureIsolatedPtrAllowedInContext(arrType, contextDesc: "array literal", ctx: ctx)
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
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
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
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                        return (.variable(name), binding.type)
                    }
                    if case .pointer(_, .invocation) = binding.type {
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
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
             "isPointerMutable", "hasDeinit", "isFrozen", "elementType", "underlyingType", "isVoid",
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
                 "hasDeinit", "isFrozen",
                 "isVoid", "isConcrete", "isInvocation", "isThreadHandle": retType = .bool
            case "pointee", "elementType", "underlyingType", "typeOf": retType = .reflectDescriptor(.typeInfo)
            case "fields": retType = try makeReflectArrayType(.reflectDescriptor(.fieldInfo))
            case "variants": retType = try makeReflectArrayType(.reflectDescriptor(.variantInfo))
            case "getObjSideEffects": retType = try makeReflectArrayType(.string)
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
            case "getFuncSideEffects": retType = try makeReflectArrayType(.string)
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: nil, args: [fnExpr]), retType)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let expectedExtra = (method == "hasAnnotation" || method == "hasSideEffect") ? 1 : 0
            let resolvedTargetType: LilaType?
            var outArgs: [LilaExpr] = []
            if let fnPair = try resolveTargetAsFunctionOrInvocationExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(fnPair.0)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            } else if let handleExpr = try resolveTargetAsTypeHandleExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(handleExpr)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            } else if let rawT = rawTargetType {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = try resolveTargetType(rawT)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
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
                    let (strExpr, strType) = try checkExpr(rawArgs[1], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            }
            let retType: LilaType
            switch method {
            case "annotations", "sideEffects":
                retType = try makeReflectArrayType(.string)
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
            return (.reflectCall(method: "callerSideEffects", targetType: nil, args: []), try makeReflectArrayType(.string))

        case "callerPermitsSideEffect":
            if rawTargetType != nil || rawArgs.count != 1 {
                throw LilaCompileError.argumentCountMismatch(
                    expected: 1,
                    actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                )
            }
            let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
            guard strType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
            }
            return (.reflectCall(method: "callerPermitsSideEffect", targetType: nil, args: [strExpr]), .bool)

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
        let key = OperatorKey(op: op, arity: 1)

        if isAbstractType(operandType, ctx: ctx) {
            let caps = capabilities(for: operandType, ctx: ctx)
            if let sigs = caps.operators[key] {
                for sig in sigs where sig.params == [operandType] {
                    let reqEffects = sig.annotations.effectiveEffects(default: .none)
                    try requireEffects(reqEffects, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
                    return (.unary(op: op.unaryOp!, expr: operandExpr), sig.returnType)
                }
            }
            return nil
        }

        if let objDef = try lookupCheckedObject(for: operandType, ctx: &ctx), let opDecl = objDef.operators[key] {
            if opDecl.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: operandType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = operandIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalOperand, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawOperand,
                loweredValue: operandExpr,
                inferredType: operandType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawOperand, type: operandType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 1)
            return (.methodCall(target: finalOperand, method: methodName, args: []), opDecl.returnType)
        }

        if let uInfo = try lookupCheckedUnionInfo(for: operandType, ctx: &ctx), let opDecl = uInfo.def.operators[key] {
            if opDecl.visibility == .private && ctx.callable.objectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: operandType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: uInfo.def)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = operandIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalOperand, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawOperand,
                loweredValue: operandExpr,
                inferredType: operandType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawOperand, type: operandType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                let opKey = "op:\(uInfo.def.callGraphID).\(op.mangledName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(uInfo.def.name).operator \(op.rawValue)", for: opKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 1)
            return (.methodCall(target: finalOperand, method: methodName, args: []), opDecl.returnType)
        }

        return nil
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
        let key = OperatorKey(op: op, arity: 2)

        // Abstract types: look up operator capability from typespec bounds
        if isAbstractType(lhsType, ctx: ctx) || isAbstractType(rhsType, ctx: ctx) {
            if isAbstractType(lhsType, ctx: ctx) {
                let caps = capabilities(for: lhsType, ctx: ctx)
                if let sigs = caps.operators[key] {
                    for sig in sigs where sig.params == [lhsType, rhsType] {
                        let reqEffects = sig.annotations.effectiveEffects(default: .none)
                        try requireEffects(reqEffects, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
                        return (.binary(op: op.binaryOp!, lhs: lhs, rhs: rhs), sig.returnType)
                    }
                }
            }
            if isAbstractType(rhsType, ctx: ctx) {
                let caps = capabilities(for: rhsType, ctx: ctx)
                if let sigs = caps.operators[key] {
                    for sig in sigs where sig.params == [lhsType, rhsType] {
                        let reqEffects = sig.annotations.effectiveEffects(default: .none)
                        try requireEffects(reqEffects, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
                        return (.binary(op: op.binaryOp!, lhs: lhs, rhs: rhs), sig.returnType)
                    }
                }
            }
            return nil
        }

        // Check `object`-declared operator on lhs, then rhs
        if let objDef = try lookupCheckedObject(for: lhsType, ctx: &ctx),
           let opDecl = objDef.operators[key],
           opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
            if opDecl.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: lhsType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(lhsType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: finalLhs, method: methodName, args: [LilaCallArg(expr: finalRhs)]), opDecl.returnType)
        }
        if let objDef = try lookupCheckedObject(for: rhsType, ctx: &ctx),
           let opDecl = objDef.operators[key],
           opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
            if opDecl.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: rhsType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(rhsType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: finalRhs, method: methodName, args: [LilaCallArg(expr: finalLhs)]), opDecl.returnType)
        }

        // Check `union`-declared operator on lhs, then rhs
        func checkUnionBinaryOp(ownerType: LilaType, targetOperand: Bool) throws -> (LilaExpr, LilaType)? {
            guard let uInfo = try lookupCheckedUnionInfo(for: ownerType, ctx: &ctx),
                  let opDecl = uInfo.def.operators[key],
                  opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType else {
                return nil
            }
            if opDecl.visibility == .private && ctx.callable.objectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: ownerType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: uInfo.def)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(ownerType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                let opKey = "op:\(uInfo.def.callGraphID).\(op.mangledName)"
                ctx.program.env.syncCallGraph.setDisplayName("\(uInfo.def.name).operator \(op.rawValue)", for: opKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            let target = targetOperand ? finalLhs : finalRhs
            let arg = targetOperand ? finalRhs : finalLhs
            return (.methodCall(target: target, method: methodName, args: [LilaCallArg(expr: arg)]), opDecl.returnType)
        }
        if let res = try checkUnionBinaryOp(ownerType: lhsType, targetOperand: true) {
            return res
        }
        if let res = try checkUnionBinaryOp(ownerType: rhsType, targetOperand: false) {
            return res
        }

        return nil
    }

}
