// PolicyValidators.swift
//
// Isolated semantic policy validators for pure-read condition restrictions
// (`PureReadConditionValidator`), borrow-lock exclusivity (`BorrowLockValidator`),
// isolation domain transfers (`IsolationTransferValidator`), and effect/purity contracts
// (`EffectContractValidator`).

import Foundation

extension LilaTypeChecker {
    enum VariableAccessKind {
        case read
        case write
        case readWrite
    }

    enum PureReadConditionValidator {
        static func forbidTake(ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            throw DiagnosticBuilder.pureReadConditionTake(
                context: condCtx.description,
                fixHint: condCtx.fixHint
            )
        }

        static func forbidMutArgument(paramName: String, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            throw DiagnosticBuilder.pureReadConditionMutArg(
                paramName: paramName,
                context: condCtx.description,
                fixHint: condCtx.fixHint
            )
        }

        static func forbidMutatingMethod(methodName: String, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            throw DiagnosticBuilder.pureReadConditionMutatingMethod(
                methodName: methodName,
                context: condCtx.description,
                fixHint: condCtx.fixHint
            )
        }

        static func forbidChannelEndpointClone(receiverType: LilaType, methodName: String, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext, methodName == "clone" else { return }
            guard let base = LilaTypeChecker.channelEndpointBaseName(of: receiverType),
                  base == LilaStdlibNames.mpscSender
                    || base == LilaStdlibNames.mpmcSender
                    || base == LilaStdlibNames.mpmcReceiver else {
                return
            }
            throw DiagnosticBuilder.pureReadConditionChannelClone(
                receiverType: receiverType.descriptionName,
                context: condCtx.description,
                fixHint: condCtx.fixHint
            )
        }

        static func forbidEffectsInCondition(
            operation: String,
            required: LilaEffectSet,
            isUnannotatedCalleeDefault: Bool = false,
            ctx: CheckContext
        ) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            let mask: LilaEffectSet = isUnannotatedCalleeDefault
                ? .sharedGlobalBorrowForbidden
                : .pureReadConditionForbidden
            guard required.violatesForbiddenMask(mask) else { return }
            throw DiagnosticBuilder.pureReadConditionGlobalsWrite(
                operation: operation,
                required: required.description,
                context: condCtx.description,
                fixHint: condCtx.fixHint
            )
        }

        static func forbidSyncMethodCall(methodName: String, receiverType: LilaType, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            throw DiagnosticBuilder.pureReadConditionSyncMethodCall(
                methodName: methodName,
                receiverType: receiverType,
                context: condCtx.description
            )
        }

        static func forbidSyncPtrArgument(type: LilaType, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            if let syncHit = LilaTypeChecker.containsSyncPtr(type, ctx: ctx) {
                throw DiagnosticBuilder.pureReadConditionSyncPtrArg(
                    typeName: type.descriptionName,
                    syncHit: syncHit,
                    context: condCtx.description
                )
            }
        }

        static func forbidBuiltInContainerCallbackIfSyncPtr(
            receiverType: LilaType,
            methodName: String,
            params: [LilaParam],
            ctx: CheckContext
        ) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            let base = LilaTypeChecker.unwrapPointerPointee(receiverType)
            guard case .generic(let baseName, let args) = base,
                  [LilaStdlibNames.array, LilaStdlibNames.fixedArray, "Optional", "Result"].contains(baseName) else {
                return
            }
            var foundSyncHit: String? = nil
            for arg in args {
                if let hit = LilaTypeChecker.containsSyncPtr(arg, ctx: ctx) {
                    foundSyncHit = hit
                    break
                }
            }
            guard let syncHit = foundSyncHit else { return }
            let takesCallback = params.contains { param in
                let unwrapped = LilaTypeChecker.unwrapPointerPointee(param.type)
                if unwrapped.functionSignature != nil {
                    return true
                }
                if isAbstractType(unwrapped, ctx: ctx),
                   capabilities(for: unwrapped, ctx: ctx).callable != nil {
                    return true
                }
                if unboxedCallableInfo(for: unwrapped, env: ctx.program.env) != nil {
                    return true
                }
                return false
            }
            if takesCallback {
                throw DiagnosticBuilder.pureReadConditionContainerCallback(
                    containerType: base.descriptionName,
                    syncHit: syncHit,
                    methodName: methodName,
                    context: condCtx.description,
                    fixHint: condCtx.fixHint
                )
            }
        }

        static func forbidCallableTierInCondition(
            tier: CallableTier,
            isExplicitTakeCallee: Bool,
            calleeDesc: String,
            ctx: CheckContext
        ) throws {
            guard let condCtx = ctx.readOnlyConditionContext else { return }
            if isExplicitTakeCallee {
                throw LilaCompileError.pureViolation(
                    reason: "cannot invoke '(take \(calleeDesc))(...)' inside \(condCtx.description) (explicit consuming calls are forbidden in read-only conditions; \(condCtx.fixHint))"
                )
            }
            if tier == .mut {
                throw LilaCompileError.pureViolation(
                    reason: "cannot invoke 'CallableMut' callable '\(calleeDesc)' inside \(condCtx.description) (\(condCtx.fixHint))"
                )
            }
        }
    }

    enum BorrowLockValidator {
        static func checkAccess(
            to path: AccessPath,
            through expr: LilaExpr? = nil,
            throughKey explicitKey: VarKey? = nil,
            isWrite: Bool,
            ctx: CheckContext
        ) throws {
            let rootKey = explicitKey ?? expr.flatMap { syntacticRootVarKey($0, env: ctx.program.env) }
            let startIndex: Int
            if let rootKey,
               let ownerIndex = ctx.flow.activeBorrowLocks.lastIndex(where: {
                   $0.ownerScopeDepth == rootKey.scopeDepth && $0.ownerVarName == rootKey.name
               }) {
                startIndex = ownerIndex + 1
            } else {
                startIndex = 0
            }
            for lock in ctx.flow.activeBorrowLocks.dropFirst(startIndex) {
                for root in lock.roots where root.path.rootScopeDepth != tempRootDepth {
                    guard root.path.overlaps(path), (root.mode == .exclusive || isWrite) else { continue }
                    throw DiagnosticBuilder.borrowLockConflict(
                        pathRootName: path.rootName,
                        ownerVarName: lock.ownerVarName,
                        isWrite: isWrite,
                        isExclusive: root.mode == .exclusive
                    )
                }
            }
        }

        static func checkProvenancePaths(
            _ provenance: TwoComponentProvenance,
            through expr: LilaExpr? = nil,
            isWrite: Bool,
            ctx: CheckContext
        ) throws {
            for root in provenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
                try checkAccess(to: root.path, through: expr, isWrite: isWrite, ctx: ctx)
            }
        }

        static func recordLock(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            provenance: TwoComponentProvenance,
            keepOnMove: Bool = false,
            ctx: inout CheckContext
        ) {
            guard !provenance.isEmpty else { return }
            ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: provenance,
                keepOnMove: keepOnMove
            ))
        }

        static func recordLock(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            roots: [ProvenanceRoot],
            keepOnMove: Bool = false,
            ctx: inout CheckContext
        ) {
            recordLock(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: TwoComponentProvenance(inherited: roots),
                keepOnMove: keepOnMove,
                ctx: &ctx
            )
        }

        static func checkMutableGlobalCallConflict(
            path: AccessPath,
            isExclusive: Bool,
            calleeEffects: LilaEffectSet,
            exclusiveMessage: (String) -> String,
            sharedMessage: (String) -> String,
            ctx: CheckContext
        ) throws {
            let forbiddenMask: LilaEffectSet = isExclusive
                ? .exclusiveGlobalBorrowForbidden
                : .sharedGlobalBorrowForbidden
            guard calleeEffects.violatesForbiddenMask(forbiddenMask) else { return }
            guard path.rootScopeDepth == 0,
                  let globalBinding = ctx.program.env.scopes.first?.variables[path.rootName],
                  globalBinding.isMutable else {
                return
            }
            if isExclusive {
                throw LilaCompileError.pointerError(exclusiveMessage(path.rootName))
            } else {
                throw LilaCompileError.pointerError(sharedMessage(path.rootName))
            }
        }
    }

    enum IsolationTransferValidator {
        private enum IsolatedMemberKind {
            case field
            case method

            var noun: String {
                switch self {
                case .field: return "field"
                case .method: return "method"
                }
            }

            var accessVerb: String {
                switch self {
                case .field: return "accessed"
                case .method: return "called"
                }
            }
        }

        static func checkNoEscape(origin: IsolationOrigin?, action: String) throws {
            if let origin {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: action)
            }
        }

        private static func isolatedAccessError(
            kind: IsolatedMemberKind,
            memberName: String,
            target: LilaExpr,
            objName: String,
            hint: String,
            ctx: CheckContext
        ) -> LilaCompileError {
            let subject = "'isolated' \(kind.noun) '\(memberName)'"
            if ctx.callable.objectType == objName {
                if ctx.callable.selfMode == nil {
                    if case .variable(let paramName) = target {
                        return .isolationError(
                            "\(subject) can only be \(kind.accessVerb) on 'self', not on parameter '\(paramName)'. \(hint)"
                        )
                    }
                    return .isolationError(
                        "\(subject) of '\(objName)' can only be \(kind.accessVerb) on 'self'. \(hint)"
                    )
                }
                return .isolationError(
                    "\(subject) of '\(objName)' can only be \(kind.accessVerb) on 'self', not on another instance. \(hint)"
                )
            }
            return .isolationError(
                "\(kind.noun) '\(memberName)' of object '\(objName)' is 'isolated' and can only be \(kind.accessVerb) on 'self' inside '\(objName)'"
            )
        }

        static func isolatedFieldAccessError(
            target: LilaExpr,
            objName: String,
            fieldName: String,
            ctx: CheckContext
        ) -> LilaCompileError {
            let objDef = ctx.program.env.instantiatedObjects[objName] ?? ctx.program.env.lookupObject(objName)
            let isRestricted = (objDef?.isIsolated == true) || (objDef?.isSynchronized == true)
            let hint = isRestricted
                ? "Access it through a method or declare '\(fieldName)' as 'public let'."
                : "Access it through a method or declare '\(fieldName)' as 'private'."
            return isolatedAccessError(
                kind: .field,
                memberName: fieldName,
                target: target,
                objName: objName,
                hint: hint,
                ctx: ctx
            )
        }

        static func isolatedMethodAccessError(
            target: LilaExpr,
            objName: String,
            methodName: String,
            isRestrictedObject: Bool,
            ctx: CheckContext
        ) -> LilaCompileError {
            let hint = isRestrictedObject
                ? "Declare '\(methodName)' as 'public' if external or cross-instance calls are intended."
                : "Declare '\(methodName)' as 'private' or 'public' if cross-instance calls are intended."
            return isolatedAccessError(
                kind: .method,
                memberName: methodName,
                target: target,
                objName: objName,
                hint: hint,
                ctx: ctx
            )
        }
    }

    enum EffectContractValidator {
        static func requireEffects(
            _ required: LilaEffectSet,
            operation: String,
            enforceGlobalBorrowLocks: Bool = true,
            recordUsage: Bool = true,
            isUnannotatedCalleeDefault: Bool = false,
            allowContainedLocalCallInPure: Bool = false,
            ctx: inout CheckContext
        ) throws {
            if ctx.callable.isAdaptsScope && ctx.callable.adaptsCollector == nil && ctx.callable.checkingAdaptingOperation {
                return
            }
            if let collector = ctx.callable.adaptsCollector,
               !ctx.callable.isCheckingAdaptsDefaultExpression {
                collector.recordEffects(required, source: operation)
            }
            try PureReadConditionValidator.forbidEffectsInCondition(
                operation: operation,
                required: required,
                isUnannotatedCalleeDefault: isUnannotatedCalleeDefault,
                ctx: ctx
            )
            if ctx.callable.isInComptimeContext {
                if required.hasAmbientEffects {
                    if let selector = ctx.callable.comptimeSelectorKind {
                        throw LilaCompileError.comptimeUnsupportedOperation(
                            "comptime \(selector.label) cannot depend on side effect '\(required.description)'."
                        )
                    }
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "\(operation) performs '\(required.description)' which is not allowed at compile time"
                    )
                }
                return
            }
            if allowContainedLocalCallInPure && required == .contained && ctx.callable.isPure {
                // Direct call to a named @effects(Contained) callable whose mutated/taken
                // targets were already proven function-local only; does not violate purity.
                // NOTE: Indirect calls (closures, function values, invocations, abstract typespec
                // requirements) stay strict (`actual ⊆ allowed`). Investigate in the future whether
                // indirect @effects(Contained) calls can also be safely relaxed in @effects(Pure).
                return
            }
            if recordUsage && !required.isPure {
                ctx.callable.usedEffects.formUnion(LilaEffectSet.normalizedAmbient(required))
                if required.hasAmbientEffects {
                    ctx.callable.violatesPurity = true
                }
            }
            if ctx.callable.isPure && !required.isPure {
                throw LilaCompileError.pureViolation(reason: "cannot perform '\(required.description)' via \(operation)")
            }
            guard required.isSubset(of: ctx.callable.allowedEffects) else {
                let opDesc: String
                if ctx.isCheckingUnannotatedUnboxedClosureBody && required.hasAnyGlobals {
                    opDesc = "\(operation) (unannotated closures forbid Globals by default; annotate explicitly with '@effects(\(required.canonicalString))')"
                } else {
                    opDesc = operation
                }
                throw LilaCompileError.sideEffectNotPermitted(
                    operation: opDesc,
                    required: required.description,
                    allowed: ctx.callable.allowedEffects.description
                )
            }
            if enforceGlobalBorrowLocks {
                try checkMutableGlobalLocksForCall(calleeEffects: required, ctx: ctx)
            }
        }

        static func requirePureCall(
            calleeIsPure: Bool,
            operation: String,
            recordUsage: Bool = true,
            ctx: inout CheckContext
        ) throws {
            if ctx.callable.isAdaptsScope && ctx.callable.adaptsCollector == nil && ctx.callable.checkingAdaptingOperation {
                return
            }
            if ctx.callable.isPure && !calleeIsPure {
                throw LilaCompileError.pureViolation(reason: "pure function cannot call non-pure \(operation)")
            }
            if !calleeIsPure {
                ctx.closureInferredImpure = true
                if recordUsage {
                    ctx.callable.violatesPurity = true
                }
            }
        }

        static func checkCallContract(
            effects: LilaEffectSet,
            operation: String,
            pureOperation: String? = nil,
            enforceGlobalBorrowLocks: Bool = true,
            recordUsage: Bool = true,
            isUnannotatedCalleeDefault: Bool = false,
            allowContainedLocalCallInPure: Bool = false,
            ctx: inout CheckContext
        ) throws {
            try requireEffects(
                effects,
                operation: operation,
                enforceGlobalBorrowLocks: enforceGlobalBorrowLocks,
                recordUsage: recordUsage,
                isUnannotatedCalleeDefault: isUnannotatedCalleeDefault,
                allowContainedLocalCallInPure: allowContainedLocalCallInPure,
                ctx: &ctx
            )
            if !allowContainedLocalCallInPure || effects != .contained {
                try requirePureCall(
                    calleeIsPure: effects.isPure,
                    operation: pureOperation ?? operation,
                    recordUsage: recordUsage,
                    ctx: &ctx
                )
            }
        }

        static func checkVariableAccess(
            name: String,
            depth: Int,
            binding: CheckedVarBinding,
            access: VariableAccessKind,
            ctx: inout CheckContext
        ) throws {
            let isWrite = (access != .read)
            let isMutableGlobal = (depth == 0 && binding.isMutable)
            let isNonFrozenLetGlobal: Bool
            if depth == 0 && !binding.isMutable {
                isNonFrozenLetGlobal = !LilaTypeChecker.isFrozenType(binding.type, ctx: ctx)
            } else {
                isNonFrozenLetGlobal = false
            }
            if isMutableGlobal || isNonFrozenLetGlobal {
                let verb = isWrite ? "modify" : "read"
                if ctx.callable.isInComptimeContext {
                    let message: String
                    if isMutableGlobal {
                        message = "cannot \(verb) mutable global variable '\(name)' at compile time"
                    } else {
                        message = "cannot \(verb) non-Frozen global variable '\(name)' at compile time"
                    }
                    throw LilaCompileError.comptimeUnsupportedOperation(message)
                }
                if ctx.callable.returnType != nil {
                    let required: LilaEffectSet
                    let opVerb: String
                    if isMutableGlobal {
                        switch access {
                        case .read:
                            required = LilaEffectSet(effects: [.globalsRead])
                            opVerb = "reading mutable global variable '\(name)'"
                        case .write:
                            required = LilaEffectSet(effects: [.globalsWrite])
                            opVerb = "modifying mutable global variable '\(name)'"
                        case .readWrite:
                            required = LilaEffectSet(effects: [.globalsRead, .globalsWrite])
                            opVerb = "modifying mutable global variable '\(name)'"
                        }
                    } else {
                        switch access {
                        case .read:
                            required = LilaEffectSet(effects: [.globalsRead])
                            opVerb = "reading non-Frozen global variable '\(name)'"
                        case .write:
                            required = LilaEffectSet(effects: [.globalsWrite])
                            opVerb = "modifying non-Frozen global variable '\(name)'"
                        case .readWrite:
                            required = LilaEffectSet(effects: [.globalsRead, .globalsWrite])
                            opVerb = "modifying non-Frozen global variable '\(name)'"
                        }
                    }
                    try requireEffects(
                        required,
                        operation: opVerb,
                        enforceGlobalBorrowLocks: false,
                        ctx: &ctx
                    )
                }
            }
            if isWrite,
               !binding.isTakeParam,
               let paramDepth = ctx.callable.paramScopeDepth,
               depth == paramDepth,
               ctx.callable.paramNames.contains(name) {
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot modify parameter '\(name)'")
                }
            }
            if isWrite && ctx.closureCapturedVarNames.contains(name) {
                if ctx.isCheckingUnboxedClosureBody && ctx.closureMutableCaptureNames.contains(name) {
                    ctx.callable.violatesPurity = true
                    if ctx.callable.isPure {
                        throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
                    }
                    return
                }
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
                }
            }
        }

        private static func memberExceedsObjectEffectsError(
            objectName: String,
            memberName: String,
            memberEffects: LilaEffectSet,
            objectDefault: LilaEffectSet
        ) -> LilaCompileError {
            LilaCompileError.methodExceedsObjectEffects(
                object: objectName,
                member: memberName,
                memberEffects: memberEffects.description,
                objectEffects: objectDefault.description
            )
        }

        static func validateMemberEffects(
            annotations: LilaAnnotations,
            objectName: String,
            memberName: String,
            objectDefault: LilaEffectSet,
            objectIsPure: Bool,
            isMutating: Bool = false,
            allowLifetime: Bool = false,
            allowAdapts: Bool = false
        ) throws -> LilaEffectSet {
            try validateAnnotations(
                annotations,
                context: "\(objectName).\(memberName)",
                isMutating: isMutating,
                allowLifetime: allowLifetime,
                allowAdapts: allowAdapts
            )
            if objectIsPure && isMutating {
                throw LilaCompileError.pureViolation(
                    reason: "mutating method '\(objectName).\(memberName)' is not allowed on '@effects(Pure)' object"
                )
            }
            if annotations.isPure || objectIsPure {
                if let explicit = annotations.sideEffects, !explicit.isPure {
                    throw memberExceedsObjectEffectsError(
                        objectName: objectName,
                        memberName: memberName,
                        memberEffects: explicit,
                        objectDefault: objectDefault
                    )
                }
                return .pure
            }
            if let explicit = annotations.sideEffects {
                guard explicit.isSubset(of: objectDefault) else {
                    throw memberExceedsObjectEffectsError(
                        objectName: objectName,
                        memberName: memberName,
                        memberEffects: explicit,
                        objectDefault: objectDefault
                    )
                }
                return explicit
            }
            return objectDefault
        }
    }
}
