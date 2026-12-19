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

        static func forbidGlobalsWrite(operation: String, required: LilaEffectSet, ctx: CheckContext) throws {
            guard let condCtx = ctx.readOnlyConditionContext,
                  required.violatesForbiddenMask(.pureReadConditionForbidden) else { return }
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
            if let syncHit = LilaTypeChecker.containsSyncPtr(
                type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams
            ) {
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
                if let hit = LilaTypeChecker.containsSyncPtr(
                    arg,
                    env: ctx.program.env,
                    activeTypeParams: ctx.callable.activeTypeParams
                ) {
                    foundSyncHit = hit
                    break
                }
            }
            guard let syncHit = foundSyncHit else { return }
            let takesCallback = params.contains { param in
                if case .function = LilaTypeChecker.unwrapPointerPointee(param.type) {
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
            ctx: inout CheckContext
        ) {
            guard !provenance.isEmpty else { return }
            ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: provenance
            ))
        }

        static func recordLock(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            roots: [ProvenanceRoot],
            ctx: inout CheckContext
        ) {
            recordLock(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                provenance: TwoComponentProvenance(inherited: roots),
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
            ctx: inout CheckContext
        ) throws {
            try PureReadConditionValidator.forbidGlobalsWrite(
                operation: operation,
                required: required,
                ctx: ctx
            )
            if ctx.callable.isInComptimeContext {
                if required != .none {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "\(operation) performs '\(required.description)' which is not allowed at compile time"
                    )
                }
                return
            }
            if recordUsage && !required.isEmpty {
                ctx.callable.usedEffects.formUnion(required)
                ctx.callable.violatesPurity = true
            }
            if ctx.callable.isPure && required != .none {
                throw LilaCompileError.pureViolation(reason: "cannot perform '\(required.description)' via \(operation)")
            }
            guard required.isSubset(of: ctx.callable.allowedEffects) else {
                throw LilaCompileError.sideEffectNotPermitted(
                    operation: operation,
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
            isPure: Bool,
            operation: String,
            pureOperation: String? = nil,
            enforceGlobalBorrowLocks: Bool = true,
            recordUsage: Bool = true,
            ctx: inout CheckContext
        ) throws {
            try requireEffects(
                effects,
                operation: operation,
                enforceGlobalBorrowLocks: enforceGlobalBorrowLocks,
                recordUsage: recordUsage,
                ctx: &ctx
            )
            try requirePureCall(
                calleeIsPure: isPure,
                operation: pureOperation ?? operation,
                recordUsage: recordUsage,
                ctx: &ctx
            )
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
            let isLetGlobalSingleMutPtr: Bool
            if depth == 0 && !binding.isMutable && isWrite,
               case .pointer(.single(isMutable: true), _) = binding.type {
                isLetGlobalSingleMutPtr = true
            } else {
                isLetGlobalSingleMutPtr = false
            }
            if isMutableGlobal || isLetGlobalSingleMutPtr {
                let verb = isWrite ? "modify" : "read"
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        isMutableGlobal
                            ? "cannot \(verb) mutable global variable '\(name)' at compile time"
                            : "cannot \(verb) global 'single mut ptr' variable '\(name)' at compile time"
                    )
                }
                if ctx.callable.returnType != nil {
                    let required: LilaEffectSet
                    let opVerb: String
                    if isLetGlobalSingleMutPtr {
                        required = LilaEffectSet(effects: [.globalsWrite])
                        opVerb = "modifying through global 'single mut ptr' '\(name)'"
                    } else {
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
               let paramDepth = ctx.callable.paramScopeDepth,
               depth == paramDepth,
               ctx.callable.paramNames.contains(name) {
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot modify parameter '\(name)'")
                }
            }
            if isWrite && ctx.closureCapturedVarNames.contains(name) {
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
            allowLifetime: Bool = false
        ) throws -> (effects: LilaEffectSet, isPure: Bool) {
            try validateAnnotations(
                annotations,
                context: "\(objectName).\(memberName)",
                isMutating: isMutating,
                allowLifetime: allowLifetime
            )
            if objectIsPure && isMutating {
                throw LilaCompileError.pureViolation(
                    reason: "mutating method '\(objectName).\(memberName)' is not allowed on '@pure' object"
                )
            }
            if annotations.isPure || objectIsPure {
                if let explicit = annotations.sideEffects, explicit != .none {
                    throw memberExceedsObjectEffectsError(
                        objectName: objectName,
                        memberName: memberName,
                        memberEffects: explicit,
                        objectDefault: objectDefault
                    )
                }
                return (.none, true)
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
                return (explicit, false)
            }
            return (objectDefault, false)
        }
    }
}
