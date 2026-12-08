// PolicyValidators.swift
//
// Isolated semantic policy validators for borrow-lock exclusivity (`BorrowLockValidator`),
// isolation domain transfers (`IsolationTransferValidator`), and effect/purity contracts
// (`EffectContractValidator`).

import Foundation

extension LilaTypeChecker {
    enum BorrowLockValidator {
        static func checkAccess(
            to path: AccessPath,
            through expr: LilaExpr? = nil,
            throughKey explicitKey: VarKey? = nil,
            isWrite: Bool,
            ctx: CheckContext
        ) throws {
            let rootKey = explicitKey ?? expr.flatMap { syntacticRootVarKey($0, env: ctx.program.env) }
            let startIdx: Int
            if let k = rootKey,
               let ownerIdx = ctx.flow.activeBorrowLocks.lastIndex(where: { $0.ownerScopeDepth == k.scopeDepth && $0.ownerVarName == k.name }) {
                startIdx = ownerIdx + 1
            } else {
                startIdx = 0
            }
            for lock in ctx.flow.activeBorrowLocks.dropFirst(startIdx) {
                for root in lock.roots {
                    guard root.path.rootScopeDepth != tempRootDepth else { continue }
                    if root.path.overlaps(path) {
                        if root.mode == .exclusive {
                            throw DiagnosticBuilder.borrowLockConflict(
                                pathRootName: path.rootName,
                                ownerVarName: lock.ownerVarName,
                                isWrite: isWrite,
                                isExclusive: true
                            )
                        } else if isWrite {
                            throw DiagnosticBuilder.borrowLockConflict(
                                pathRootName: path.rootName,
                                ownerVarName: lock.ownerVarName,
                                isWrite: true,
                                isExclusive: false
                            )
                        }
                    }
                }
            }
        }

        static func checkProvenancePaths(
            _ roots: [ProvenanceRoot],
            through expr: LilaExpr? = nil,
            isWrite: Bool,
            ctx: CheckContext
        ) throws {
            for root in roots where root.path.rootScopeDepth != tempRootDepth {
                try checkAccess(to: root.path, through: expr, isWrite: isWrite, ctx: ctx)
            }
        }

        static func checkCallSiteExclusivity(
            receiverPath: AccessPath?,
            receiverProvenance: [ProvenanceRoot] = [],
            receiverCapability: BorrowCapability,
            args: [CallAccessRecord],
            calleeEffects: LilaEffectSet,
            ctx: CheckContext
        ) throws {
            try checkCallSiteBorrowExclusivity(
                receiverPath: receiverPath,
                receiverProvenance: receiverProvenance,
                receiverCapability: receiverCapability,
                args: args,
                calleeEffects: calleeEffects,
                ctx: ctx
            )
        }

        static func recordLock(
            ownerScopeDepth: Int,
            ownerVarName: String,
            ownerPath: AccessPath? = nil,
            roots: [ProvenanceRoot],
            ctx: inout CheckContext
        ) {
            guard !roots.isEmpty else { return }
            ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                ownerScopeDepth: ownerScopeDepth,
                ownerVarName: ownerVarName,
                ownerPath: ownerPath,
                roots: roots
            ))
        }
    }

    enum IsolationTransferValidator {
        static func checkNoEscape(origin: IsolationOrigin?, action: String) throws {
            if let origin {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: action)
            }
        }

        static func checkNoIsolatedPtrInContext(
            _ type: LilaType,
            contextDesc: String,
            ctx: CheckContext
        ) throws {
            guard ctx.callable.isolatedObjectName == nil && !ctx.callable.isCheckingConfinedGenericContainer && ctx.callable.activeTypeParams.isEmpty else {
                return
            }
            if let hit = containsIsolatedPtr(type, ctx: ctx) {
                throw DiagnosticBuilder.isolatedConfinedToObject(
                    type: type,
                    hit: hit,
                    verb: "be used in",
                    context: contextDesc
                )
            }
        }

        static func forbidIsolatedPtrEverywhere(
            _ type: LilaType,
            contextDesc: String,
            ctx: CheckContext
        ) throws {
            if let hit = containsIsolatedPtr(type, ctx: ctx) {
                throw DiagnosticBuilder.isolatedConfinedToObject(
                    type: type,
                    hit: hit,
                    verb: "cross",
                    context: contextDesc
                )
            }
        }

        static func isolatedFieldAccessError(
            target: LilaExpr,
            objName: String,
            fieldName: String,
            ctx: CheckContext
        ) -> LilaCompileError {
            if ctx.callable.objectType == objName {
                if ctx.callable.selfMode == nil {
                    if case .variable(let paramName) = target {
                        return .isolationError(
                            "'isolated' field '\(fieldName)' can only be accessed on 'self', not on parameter '\(paramName)'. Access it through a method or declare '\(fieldName)' as 'private'."
                        )
                    }
                    return .isolationError(
                        "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self'. Access it through a method or declare '\(fieldName)' as 'private'."
                    )
                }
                return .isolationError(
                    "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self', not on another instance. Access it through a method or declare '\(fieldName)' as 'private'."
                )
            }
            return .isolationError(
                "field '\(fieldName)' of object '\(objName)' is 'isolated' and can only be accessed on 'self' inside '\(objName)'"
            )
        }
    }

    enum EffectContractValidator {
        static func requireEffects(
            _ required: LilaEffectSet,
            operation: String,
            enforceGlobalBorrowLocks: Bool = true,
            ctx: CheckContext
        ) throws {
            if ctx.callable.isInComptimeContext {
                if required != .none {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "\(operation) performs '\(required.description)' which is not allowed at compile time"
                    )
                }
                return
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

        static func requirePureCall(calleeIsPure: Bool, operation: String, ctx: inout CheckContext) throws {
            if ctx.callable.isPure && !calleeIsPure {
                throw LilaCompileError.pureViolation(reason: "pure function cannot call non-pure \(operation)")
            }
            if !calleeIsPure {
                ctx.closureInferredImpure = true
            }
        }

        static func checkCallContract(
            effects: LilaEffectSet,
            isPure: Bool,
            operation: String,
            pureOperation: String? = nil,
            enforceGlobalBorrowLocks: Bool = true,
            ctx: inout CheckContext
        ) throws {
            try requireEffects(
                effects,
                operation: operation,
                enforceGlobalBorrowLocks: enforceGlobalBorrowLocks,
                ctx: ctx
            )
            try requirePureCall(
                calleeIsPure: isPure,
                operation: pureOperation ?? operation,
                ctx: &ctx
            )
        }

        static func checkVariableAccess(
            name: String,
            depth: Int,
            binding: CheckedVarBinding,
            isWrite: Bool,
            ctx: CheckContext
        ) throws {
            if depth == 0 && binding.isMutable {
                let verb = isWrite ? "modify" : "read"
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "cannot \(verb) mutable global variable '\(name)' at compile time"
                    )
                }
                if ctx.callable.returnType != nil {
                    try requireEffects(
                        LilaEffectSet(effects: [.state]),
                        operation: "\(isWrite ? "modifying" : "reading") mutable global variable '\(name)'",
                        enforceGlobalBorrowLocks: false,
                        ctx: ctx
                    )
                }
            }
            if isWrite && ctx.callable.isPure,
               let paramDepth = ctx.callable.paramScopeDepth,
               depth == paramDepth,
               ctx.callable.paramNames.contains(name) {
                throw LilaCompileError.pureViolation(reason: "pure function cannot modify parameter '\(name)'")
            }
            if isWrite && ctx.callable.isPure && ctx.closureCapturedVarNames.contains(name) {
                throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
            }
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
                isMutating: isMutating || (objectIsPure && isMutating),
                allowLifetime: allowLifetime
            )
            if objectIsPure && isMutating {
                throw LilaCompileError.pureViolation(
                    reason: "mutating method '\(objectName).\(memberName)' is not allowed on '@pure' object"
                )
            }
            if annotations.isPure || objectIsPure {
                if let explicit = annotations.sideEffects, explicit != .none {
                    throw LilaCompileError.methodExceedsObjectEffects(
                        object: objectName,
                        member: memberName,
                        memberEffects: explicit.description,
                        objectEffects: objectDefault.description
                    )
                }
                return (.none, true)
            }
            if let explicit = annotations.sideEffects {
                guard explicit.isSubset(of: objectDefault) else {
                    throw LilaCompileError.methodExceedsObjectEffects(
                        object: objectName,
                        member: memberName,
                        memberEffects: explicit.description,
                        objectEffects: objectDefault.description
                    )
                }
                return (explicit, false)
            }
            return (objectDefault, false)
        }
    }
}
