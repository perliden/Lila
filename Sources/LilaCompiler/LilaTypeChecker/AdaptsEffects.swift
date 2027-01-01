// AdaptsEffects.swift
//
// Compile-time specialization summaries for `@effects(<Base>, Adapts)`
// generic declarations. The declaration-time pass checks everything except
// effect allowance for adapting operations; the monomorphization pass collects
// concrete adapting effects and mutation provenance to compute the summary that
// every caller then checks with the existing effect rules.

import Foundation


enum LilaAdaptsMutationTarget {
    case param(Int)
    case selfRef
}

struct LilaAdaptsPendingEdge {
    let argTargets: [LilaAdaptsMutationTarget?]
    let receiverTarget: LilaAdaptsMutationTarget?
}

struct LilaAdaptsSummaryRecipe {
    let baseEffects: LilaEffectSet
    let params: [LilaParam]
    let selfIsMutatingOrConsuming: Bool
}

public struct LilaAdaptsSummary: Equatable, Hashable, Sendable {
    public var effectiveEffects: LilaEffectSet
    /// Signature-conservative parameter mutation/take indices (matching
    /// `isContainedDirectCallLocalSafe`) plus actual body mutations.
    public var mutatedParamIndices: Set<Int>
    public var mutatesSelf: Bool
    /// Actual body/target mutations only (used by Pure-Read Condition gating).
    public var bodyMutatedParamIndices: Set<Int>
    public var bodyMutatesSelf: Bool
    /// Descriptions of adapting callees/drops that contributed non-pure effects.
    public var originDescriptions: [String]

    public var isPure: Bool { effectiveEffects.isPure }

    public init(
        effectiveEffects: LilaEffectSet,
        mutatedParamIndices: Set<Int> = [],
        mutatesSelf: Bool = false,
        bodyMutatedParamIndices: Set<Int> = [],
        bodyMutatesSelf: Bool = false,
        originDescriptions: [String] = []
    ) {
        self.effectiveEffects = effectiveEffects
        self.mutatedParamIndices = mutatedParamIndices
        self.mutatesSelf = mutatesSelf
        self.bodyMutatedParamIndices = bodyMutatedParamIndices
        self.bodyMutatesSelf = bodyMutatesSelf
        self.originDescriptions = originDescriptions
    }

    public static let pureIdentity = LilaAdaptsSummary(effectiveEffects: .pure)
}

final class LilaAdaptsEffectCollector {
    let baseEffects: LilaEffectSet
    var collectedEffects: LilaEffectSet = .pure
    var bodyMutatedParamIndices: Set<Int> = []
    var bodyMutatesSelf: Bool = false
    var pureDeinitFailed: Bool = false
    var sawAdaptingOperation: Bool = false
    var origins: Set<String> = []

    init(baseEffects: LilaEffectSet) {
        self.baseEffects = baseEffects
    }

    func recordEffects(_ effects: LilaEffectSet, source: String? = nil) {
        collectedEffects.formUnion(effects)
        if let source, !effects.isPure {
            origins.insert(source)
        }
    }

    func recordOrigins(_ sources: [String]) {
        origins.formUnion(sources)
    }

    func recordMutatedParam(_ index: Int) {
        bodyMutatedParamIndices.insert(index)
    }

    func recordMutatedSelf() {
        bodyMutatesSelf = true
    }
}

private struct AdaptingSyntaxDetector: LilaASTVisitor {
    var found = false

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        if found { return false }
        return true
    }

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        if found { return false }
        switch expr {
        case .methodCall, .genericMethodCall, .call, .genericCall, .callValue, .take, .optionalTake, .binary, .unary:
            found = true
            return false
        case .interpolatedString(let parts):
            if parts.contains(where: {
                if case .expression = $0 { return true }
                return false
            }) {
                found = true
                return false
            }
            return true
        default:
            return true
        }
    }
}

extension LilaTypeChecker {
    static func recordAdaptsTemplateSyntaxIfNeeded(
        templateKey: String,
        annotations: LilaAnnotations,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: CheckContext
    ) {
        guard annotations.adaptsEffects else { return }
        var detector = AdaptingSyntaxDetector()
        try! detector.walk(body + whereDecls)
        ctx.program.adaptsTemplateMayAdapt[templateKey] = detector.found
    }

    static func configureAdaptsCallableContext(
        annotations: LilaAnnotations,
        baseEffects: LilaEffectSet,
        collector: LilaAdaptsEffectCollector?,
        ctx: inout CheckContext
    ) {
        let isAdapts = annotations.adaptsEffects
        ctx.callable.isAdaptsScope = isAdapts
        ctx.callable.adaptsBaseEffects = isAdapts ? baseEffects : .pure
        ctx.callable.adaptsCollector = isAdapts ? collector : nil
        ctx.callable.checkingAdaptingOperation = false
        ctx.callable.sawAdaptingOperation = false
        ctx.callable.isCheckingAdaptsDefaultExpression = false
    }

    static func conservativeMutatedParamIndices(
        params: [LilaParam],
        ctx: CheckContext
    ) -> Set<Int> {
        var indices = Set<Int>()
        for (idx, param) in params.enumerated() {
            if param.isTake
                || param.isMutable
                || param.type.pointerKind?.isMutable == true
                || containsMutableLocal(param.type, ctx: ctx) {
                indices.insert(idx)
            }
        }
        return indices
    }

    static func computeAdaptsSummary(
        baseEffects: LilaEffectSet,
        collector: LilaAdaptsEffectCollector,
        params: [LilaParam],
        selfIsMutatingOrConsuming: Bool,
        ctx: CheckContext
    ) -> LilaAdaptsSummary {
        var mutated = conservativeMutatedParamIndices(params: params, ctx: ctx)
        mutated.formUnion(collector.bodyMutatedParamIndices)
        let mutatesSelf = selfIsMutatingOrConsuming || collector.bodyMutatesSelf
        let collected = collector.collectedEffects
        let ambient = baseEffects.ambientOnly.union(collected.ambientOnly)
        let effective: LilaEffectSet
        if !ambient.isEmpty {
            effective = LilaEffectSet.normalizedAmbient(ambient)
        } else if baseEffects.isPure {
            let canStayPure = !collector.pureDeinitFailed
                && mutated.isEmpty
                && !mutatesSelf
            effective = canStayPure ? .pure : .contained
        } else if baseEffects.isContained {
            effective = .contained
        } else {
            effective = baseEffects
        }
        return LilaAdaptsSummary(
            effectiveEffects: effective,
            mutatedParamIndices: mutated,
            mutatesSelf: mutatesSelf,
            bodyMutatedParamIndices: collector.bodyMutatedParamIndices,
            bodyMutatesSelf: collector.bodyMutatesSelf,
            originDescriptions: collector.origins.sorted()
        )
    }

    static func storedAdaptsSummary(forKey key: String, ctx: CheckContext) -> LilaAdaptsSummary? {
        ctx.program.adaptsSummaries[key]
    }

    static func recordAdaptsMutationIfNeeded(
        expr: LilaExpr,
        provenance: TwoComponentProvenance = .empty,
        ctx: CheckContext
    ) {
        guard let collector = ctx.callable.adaptsCollector,
              !ctx.callable.isCheckingAdaptsDefaultExpression else { return }
        if hasExternalMutableProvenance(expr, provenance: provenance, ctx: ctx) {
            if case .selfRef = expr {
                collector.recordMutatedSelf()
                return
            }
            if let path = resolveAccessPath(for: expr, ctx: ctx) {
                if path.rootScopeDepth == -1 && path.rootName == "self" {
                    collector.recordMutatedSelf()
                    return
                }
                if let idx = ctx.callable.params.firstIndex(where: { $0.name == path.rootName }),
                   path.rootScopeDepth == ctx.callable.paramScopeDepth {
                    collector.recordMutatedParam(idx)
                }
            }
            if case .variable(let name) = expr,
               let idx = ctx.callable.params.firstIndex(where: { $0.name == name }),
               ctx.callable.paramScopeDepth != nil {
                // Parameter bindings live at param scope depth; verify before recording.
                if let (_, depth) = ctx.program.env.lookupVariableWithDepth(name),
                   depth == ctx.callable.paramScopeDepth {
                    collector.recordMutatedParam(idx)
                }
            }
        }
    }

    static func recordAdaptsCallMutationTargets(
        params: [LilaParam],
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsMutating: Bool = false,
        ctx: CheckContext
    ) {
        guard let collector = ctx.callable.adaptsCollector,
              !ctx.callable.isCheckingAdaptsDefaultExpression else { return }
        if receiverIsMutating, let recv = receiverExpr {
            recordAdaptsMutationIfNeeded(expr: recv, provenance: receiverProvenance, ctx: ctx)
        }
        for (idx, param) in params.enumerated() where idx < args.count {
            let arg = args[idx]
            let mayMutateOrTake = param.isTake
                || arg.marker == .mut
                || arg.marker == .take
                || (param.type.pointerKind?.isMutable == true)
                || containsMutableLocal(param.type, ctx: ctx)
            guard mayMutateOrTake else { continue }
            let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
            recordAdaptsMutationIfNeeded(expr: arg.expr, provenance: prov, ctx: ctx)
        }
        _ = collector
    }

    /// Rebases a nested Adapts specialization's mutation summary onto S's actual arguments.
    static func propagateAdaptsSummary(
        _ summary: LilaAdaptsSummary,
        calleeKey: String = "",
        params: [LilaParam]?,
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        ctx: CheckContext
    ) {
        guard ctx.callable.isAdaptsScope else { return }
        if !calleeKey.isEmpty {
            registerAdaptsDependencyEdge(
                calleeKey: calleeKey,
                args: args,
                argProvenances: argProvenances,
                receiverExpr: receiverExpr,
                receiverProvenance: receiverProvenance,
                ctx: ctx
            )
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression {
            collector.recordEffects(summary.effectiveEffects, source: "nested Adapts call")
            collector.recordOrigins(summary.originDescriptions)
        }
        if summary.mutatesSelf, let recv = receiverExpr {
            recordAdaptsMutationIfNeeded(expr: recv, provenance: receiverProvenance, ctx: ctx)
        }
        let mutated = summary.mutatedParamIndices.union(summary.bodyMutatedParamIndices)
        for idx in mutated where idx < args.count {
            let arg = args[idx]
            let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
            recordAdaptsMutationIfNeeded(expr: arg.expr, provenance: prov, ctx: ctx)
        }
        _ = params
    }

    static func isAdaptsContainedCallLocalSafe(
        _ summary: LilaAdaptsSummary,
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsMutating: Bool = false,
        ctx: CheckContext
    ) -> Bool {
        if summary.mutatesSelf || receiverIsMutating {
            if let recv = receiverExpr {
                if hasExternalMutableProvenance(recv, provenance: receiverProvenance, ctx: ctx) {
                    return false
                }
            } else if summary.mutatesSelf {
                return false
            }
        }
        let mutated = summary.mutatedParamIndices.union(summary.bodyMutatedParamIndices)
        for idx in mutated where idx < args.count {
            let arg = args[idx]
            let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
            if hasExternalMutableProvenance(arg.expr, provenance: prov, ctx: ctx) {
                return false
            }
        }
        for (idx, arg) in args.enumerated() where arg.marker == .mut || arg.marker == .take {
            let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
            if hasExternalMutableProvenance(arg.expr, provenance: prov, ctx: ctx) {
                return false
            }
        }
        return true
    }

    static func enforceAdaptsSpecializationAtCallSite(
        summary: LilaAdaptsSummary,
        calleeDisplayName: String,
        params: [LilaParam],
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsMutating: Bool = false,
        ctx: inout CheckContext
    ) throws {
        if let condCtx = ctx.readOnlyConditionContext {
            if !summary.bodyMutatedParamIndices.isEmpty || summary.bodyMutatesSelf {
                throw LilaCompileError.pureReadConditionViolation(
                    "cannot call '\(calleeDisplayName)' inside \(condCtx.description) because its specialized body mutates a parameter or receiver; \(condCtx.fixHint)"
                )
            }
        }
        let effects = summary.effectiveEffects
        let originSuffix = summary.originDescriptions.isEmpty
            ? ""
            : " (via \(summary.originDescriptions.joined(separator: ", ")))"
        if effects.isPure {
            try requirePureCall(calleeIsPure: true, operation: "calling '\(calleeDisplayName)'", ctx: &ctx)
            return
        }
        if effects == .contained && ctx.callable.isPure {
            if !isAdaptsContainedCallLocalSafe(
                summary,
                args: args,
                argProvenances: argProvenances,
                receiverExpr: receiverExpr,
                receiverProvenance: receiverProvenance,
                receiverIsMutating: receiverIsMutating,
                ctx: ctx
            ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '\(calleeDisplayName)' (specializes to '@effects(Contained)') on external mutable state\(originSuffix)"
                )
            }
            return
        }
        try requireEffects(
            effects,
            operation: "calling '\(calleeDisplayName)'\(originSuffix)",
            ctx: &ctx
        )
        try requirePureCall(
            calleeIsPure: summary.isPure,
            operation: "'\(calleeDisplayName)'",
            ctx: &ctx
        )
    }

    static func adaptsObjectHeaderBound(_ objDef: CheckedObjectDef) -> LilaEffectSet {
        if objDef.annotations.isPure { return .pure }
        return objDef.annotations.effectiveEffects(
            default: objDef.isSynchronized ? .contained : .unannotatedDefault
        )
    }

    static func adaptsUnionHeaderBound(_ unionDef: CheckedUnionDef) -> LilaEffectSet {
        if unionDef.annotations.isPure { return .pure }
        return unionDef.annotations.effectiveEffects(default: .unannotatedDefault)
    }

    static func baseNominalDisplayName(_ name: String) -> String {
        if let r = name.range(of: "__mono<") {
            return String(name[..<r.lowerBound])
        }
        return name
    }

    static func enforceAdaptsMemberHeaderBound(
        summary: LilaAdaptsSummary,
        objectDisplayName: String,
        memberName: String,
        memberEffects: LilaEffectSet,
        objectBound: LilaEffectSet
    ) throws {
        guard memberEffects.isSubset(of: objectBound) else {
            throw LilaCompileError.methodExceedsObjectEffects(
                object: objectDisplayName,
                member: memberName,
                memberEffects: memberEffects.description,
                objectEffects: objectBound.description
            )
        }
    }

    static func effectiveEffectsForFunctionValue(
        _ fn: CheckedFunctionSig,
        ctx: CheckContext
    ) -> LilaEffectSet {
        if fn.annotations.adaptsEffects,
           let summary = ctx.program.adaptsSummaries["func:\(fn.canonicalName)"] {
            return summary.effectiveEffects
        }
        return effectiveEffects(for: fn)
    }

    private static func constraintContainsExplicitRequirement(
        _ expr: LilaTypespecExpr,
        env: LilaTypeEnv,
        visited: inout Set<String>
    ) -> Bool {
        switch expr {
        case .callable(_, let ann, _, _):
            return ann.hasExplicitEffectAnnotation
        case .behavioral(let members):
            for m in members {
                switch m {
                case .method(let ann, _, _, _, _, _, _, _), .operatorReq(let ann, _, _, _, _), .staticMethod(let ann, _, _, _, _, _):
                    if ann.hasExplicitEffectAnnotation { return true }
                case .field, .associatedType, .staticConstant:
                    break
                }
            }
            return false
        case .intersection(let l, let r), .union(let l, let r):
            return constraintContainsExplicitRequirement(l, env: env, visited: &visited)
                || constraintContainsExplicitRequirement(r, env: env, visited: &visited)
        case .named(let name, _):
            guard visited.insert(name).inserted,
                  let def = env.lookupTypespec(name),
                  let body = def.body else { return false }
            return constraintContainsExplicitRequirement(body, env: env, visited: &visited)
        }
    }

    private static func verifyAdaptsExplicitRequirementExpr(
        type: LilaType,
        expr: LilaTypespecExpr,
        displayName: String,
        ctx: inout CheckContext,
        visited: inout Set<String>
    ) throws {
        switch expr {
        case .callable:
            return
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(let ann, _, _, let name, _, _, _, _):
                    guard let req = ann.typespecEffectConstraint else { continue }
                    guard let (implEff, isAdapts) = try adaptsImplementationEffectsForMethod(
                        type: type,
                        methodName: name,
                        params: memberParamsForRequirement(member),
                        ctx: &ctx
                    ), isAdapts else { continue }
                    try verifyExplicitContractEffects(
                        implEff: implEff,
                        req: req,
                        type: type,
                        displayName: displayName,
                        memberDescription: "method '\(name)'"
                    )
                case .operatorReq(let ann, let op, let params, _, _):
                    guard let req = ann.typespecEffectConstraint else { continue }
                    guard let (implEff, isAdapts) = try adaptsImplementationEffectsForOperator(
                        type: type,
                        op: op,
                        arity: params.count,
                        ctx: &ctx
                    ), isAdapts else { continue }
                    try verifyExplicitContractEffects(
                        implEff: implEff,
                        req: req,
                        type: type,
                        displayName: displayName,
                        memberDescription: "operator '\(op.rawValue)'"
                    )
                case .staticMethod, .staticConstant, .field, .associatedType:
                    continue
                }
            }
        case .intersection(let l, let r):
            try verifyAdaptsExplicitRequirementExpr(type: type, expr: l, displayName: displayName, ctx: &ctx, visited: &visited)
            try verifyAdaptsExplicitRequirementExpr(type: type, expr: r, displayName: displayName, ctx: &ctx, visited: &visited)
        case .union(let l, let r):
            if typeSatisfies(type, l, ctx: ctx) {
                try verifyAdaptsExplicitRequirementExpr(type: type, expr: l, displayName: displayName, ctx: &ctx, visited: &visited)
            }
            if typeSatisfies(type, r, ctx: ctx) {
                try verifyAdaptsExplicitRequirementExpr(type: type, expr: r, displayName: displayName, ctx: &ctx, visited: &visited)
            }
        case .named(let name, let args):
            guard visited.insert(name).inserted,
                  let def = ctx.program.env.lookupTypespec(name),
                  let body = def.body else { return }
            let map = Dictionary(uniqueKeysWithValues: zip(def.typeParams.map(\.name), args))
            var subBody = substituteTypespecExprRaw(body, map: map, selfType: type)
            subBody = substituteAssociatedTypesInTypespecExpr(subBody, type: type, ctx: ctx)
            try verifyAdaptsExplicitRequirementExpr(
                type: type,
                expr: subBody,
                displayName: def.name,
                ctx: &ctx,
                visited: &visited
            )
        }
    }

    private static func memberParamsForRequirement(_ member: LilaTypespecMember) -> [LilaParam] {
        switch member {
        case .method(_, _, _, _, _, let params, _, _):
            return params
        case .operatorReq(_, _, let params, _, _):
            return params
        case .staticMethod(_, _, _, let params, _, _):
            return params
        case .field, .associatedType, .staticConstant:
            return []
        }
    }

    private static func substituteAssociatedTypesInTypespecExpr(
        _ expr: LilaTypespecExpr,
        type: LilaType,
        ctx: CheckContext
    ) -> LilaTypespecExpr {
        let assoc = allAssociatedTypes(for: type, ctx: ctx)
        guard !assoc.isEmpty else { return expr }
        func mapType(_ t: LilaType) -> LilaType {
            if case .associated(let base, let member) = t, base == .selfType, let resolved = assoc[member] {
                return resolved
            }
            return t
        }
        return rewriteTypespecExprTypes(expr, mapType)
    }

    private static func rewriteTypeParamTypes(
        _ tp: LilaTypeParam,
        _ transform: (LilaType) -> LilaType
    ) -> LilaTypeParam {
        rewriteMethodTypeParams(
            [tp],
            transformType: transform,
            transformExpr: { rewriteTypespecExprTypes($0, transform) }
        )[0]
    }

    private static func rewriteTypespecExprTypes(
        _ expr: LilaTypespecExpr,
        _ transform: (LilaType) -> LilaType
    ) -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            return .named(name: name, typeArgs: args.map(transform))
        case .behavioral(let members):
            return .behavioral(members: members.map { member in
                switch member {
                case .associatedType(let name, let constraint):
                    return .associatedType(name: name, constraint: constraint.map { rewriteTypespecExprTypes($0, transform) })
                case .field(let isMutable, let name, let type):
                    return .field(isMutable: isMutable, name: name, type: transform(type))
                case .method(let ann, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, _):
                    return .method(
                        annotations: ann,
                        isMutating: isMutating,
                        isConsuming: isConsuming,
                        name: name,
                        typeParams: typeParams.map { rewriteTypeParamTypes($0, transform) },
                        params: params.map { LilaParam(name: $0.name, type: transform($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable, isGenericTake: $0.isGenericTake) },
                        returnType: transform(ret),
                        defaultImpl: nil
                    )
                case .operatorReq(let ann, let op, let params, let ret, _):
                    return .operatorReq(
                        annotations: ann,
                        op: op,
                        params: params.map { LilaParam(name: $0.name, type: transform($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable, isGenericTake: $0.isGenericTake) },
                        returnType: transform(ret),
                        defaultImpl: nil
                    )
                case .staticConstant(let name, let type):
                    return .staticConstant(name: name, type: transform(type))
                case .staticMethod(let ann, let name, let typeParams, let params, let ret, _):
                    return .staticMethod(
                        annotations: ann,
                        name: name,
                        typeParams: typeParams.map { rewriteTypeParamTypes($0, transform) },
                        params: params.map { LilaParam(name: $0.name, type: transform($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable, isGenericTake: $0.isGenericTake) },
                        returnType: transform(ret),
                        defaultImpl: nil
                    )
                }
            })
        case .callable(let tier, let ann, let params, let ret):
            return .callable(
                tier: tier,
                annotations: ann,
                params: params.map { LilaFunctionParam(type: transform($0.type), isTake: $0.isTake) },
                returnType: transform(ret)
            )
        case .intersection(let l, let r):
            return .intersection(rewriteTypespecExprTypes(l, transform), rewriteTypespecExprTypes(r, transform))
        case .union(let l, let r):
            return .union(rewriteTypespecExprTypes(l, transform), rewriteTypespecExprTypes(r, transform))
        }
    }

    private static func verifyExplicitContractEffects(
        implEff: LilaEffectSet,
        req: LilaEffectConstraint,
        type: LilaType,
        displayName: String,
        memberDescription: String
    ) throws {
        if req.isPure && !implEff.isPure {
            throw LilaCompileError.conformanceViolation(
                type: type.descriptionName,
                typespec: displayName,
                reason: "\(memberDescription) must be '@effects(Pure)' for this specialization"
            )
        }
        if !implEff.isSubset(of: req.effects) {
            throw LilaCompileError.conformanceViolation(
                type: type.descriptionName,
                typespec: displayName,
                reason: "\(memberDescription) permits side effects '\(implEff.description)', exceeding requirement '\(req.effects.description)' for this specialization"
            )
        }
    }

    private static func adaptsImplementationEffectsForMethod(
        type: LilaType,
        methodName: String,
        params: [LilaParam],
        ctx: inout CheckContext
    ) throws -> (effects: LilaEffectSet, isAdapts: Bool)? {
        if let objDef = try lookupCheckedObject(for: type, ctx: &ctx),
           let method = objDef.methods[methodName] {
            if !method.annotations.adaptsEffects { return (effectiveMemberEffects(method.annotations, on: objDef), false) }
            let key = "method:\(objDef.callGraphID).\(methodName)"
            if let summary = ctx.program.adaptsSummaries[key] {
                return (summary.effectiveEffects, true)
            }
            return (effectiveMemberEffects(method.annotations, on: objDef), true)
        }
        if let uInfo = try lookupCheckedUnionInfo(for: type, ctx: &ctx),
           let method = uInfo.def.methods[methodName] {
            if !method.annotations.adaptsEffects { return (effectiveMemberEffects(method.annotations, on: uInfo.def), false) }
            let key = "method:\(uInfo.def.callGraphID).\(methodName)"
            if let summary = ctx.program.adaptsSummaries[key] {
                return (summary.effectiveEffects, true)
            }
            return (effectiveMemberEffects(method.annotations, on: uInfo.def), true)
        }
        _ = params
        return nil
    }

    private static func adaptsImplementationEffectsForOperator(
        type: LilaType,
        op: LilaOperatorSymbol,
        arity: Int,
        ctx: inout CheckContext
    ) throws -> (effects: LilaEffectSet, isAdapts: Bool)? {
        let key = OperatorKey(op: op, arity: arity)
        if let objDef = try lookupCheckedObject(for: type, ctx: &ctx),
           let opDecl = objDef.operators[key] {
            if !opDecl.annotations.adaptsEffects {
                let base = objDef.annotations.isPure ? LilaEffectSet.pure
                    : opDecl.annotations.effectiveEffects(default: objDef.annotations.effectiveEffects(default: objDef.isSynchronized ? .contained : .unannotatedDefault))
                return (base, false)
            }
            let summaryKey = "op:\(objDef.callGraphID).\(opDecl.op.mangledName)"
            if let summary = ctx.program.adaptsSummaries[summaryKey] {
                return (summary.effectiveEffects, true)
            }
            let base = objDef.annotations.isPure ? LilaEffectSet.pure
                : opDecl.annotations.effectiveEffects(default: objDef.annotations.effectiveEffects(default: objDef.isSynchronized ? .contained : .unannotatedDefault))
            return (base, true)
        }
        if let uInfo = try lookupCheckedUnionInfo(for: type, ctx: &ctx),
           let opDecl = uInfo.def.operators[key] {
            if !opDecl.annotations.adaptsEffects {
                let base = uInfo.def.annotations.isPure ? LilaEffectSet.pure
                    : opDecl.annotations.effectiveEffects(default: uInfo.def.annotations.effectiveEffects(default: .unannotatedDefault))
                return (base, false)
            }
            let summaryKey = "op:\(uInfo.def.callGraphID).\(opDecl.op.mangledName)"
            if let summary = ctx.program.adaptsSummaries[summaryKey] {
                return (summary.effectiveEffects, true)
            }
            let base = uInfo.def.annotations.isPure ? LilaEffectSet.pure
                : opDecl.annotations.effectiveEffects(default: uInfo.def.annotations.effectiveEffects(default: .unannotatedDefault))
            return (base, true)
        }
        return nil
    }

    static func verifyAdaptsExplicitContractConformance(
        type: LilaType,
        constraint: LilaTypespecExpr,
        ctx: inout CheckContext
    ) throws {
        guard !containsAbstractTypeParam(type, ctx: ctx) else { return }
        var visitedNames = Set<String>()
        guard constraintContainsExplicitRequirement(constraint, env: ctx.program.env, visited: &visitedNames) else {
            return
        }
        var visited = Set<String>()
        try verifyAdaptsExplicitRequirementExpr(
            type: type,
            expr: constraint,
            displayName: constraint.descriptionName,
            ctx: &ctx,
            visited: &visited
        )
    }

    static func registerAdaptsCollectorForRecipe(
        key: String,
        baseEffects: LilaEffectSet,
        params: [LilaParam],
        selfIsMutatingOrConsuming: Bool,
        collector: LilaAdaptsEffectCollector,
        ctx: CheckContext
    ) {
        ctx.program.adaptsCollectors[key] = collector
        ctx.program.adaptsSummaryRecipes[key] = LilaAdaptsSummaryRecipe(
            baseEffects: baseEffects,
            params: params,
            selfIsMutatingOrConsuming: selfIsMutatingOrConsuming
        )
    }

    private static func adaptsMutationTarget(
        expr: LilaExpr,
        provenance: TwoComponentProvenance,
        ctx: CheckContext
    ) -> LilaAdaptsMutationTarget? {
        guard hasExternalMutableProvenance(expr, provenance: provenance, ctx: ctx) else { return nil }
        if case .selfRef = expr { return .selfRef }
        if let path = resolveAccessPath(for: expr, ctx: ctx) {
            if path.rootScopeDepth == -1 || path.rootName == "self" { return .selfRef }
            if path.rootScopeDepth == ctx.callable.paramScopeDepth,
               let idx = ctx.callable.params.firstIndex(where: { $0.name == path.rootName }) {
                return .param(idx)
            }
        }
        if case .variable(let name) = expr,
           let idx = ctx.callable.params.firstIndex(where: { $0.name == name }),
           let (_, depth) = ctx.program.env.lookupVariableWithDepth(name),
           depth == ctx.callable.paramScopeDepth {
            return .param(idx)
        }
        return nil
    }

    static func registerAdaptsDependencyEdge(
        calleeKey: String,
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        ctx: CheckContext
    ) {
        guard let collector = ctx.callable.adaptsCollector,
              !ctx.callable.isCheckingAdaptsDefaultExpression,
              let dependentKey = ctx.callable.key,
              calleeKey != dependentKey else { return }
        _ = collector
        let targets: [LilaAdaptsMutationTarget?] = args.enumerated().map { idx, arg in
            let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
            return adaptsMutationTarget(expr: arg.expr, provenance: prov, ctx: ctx)
        }
        let recvTarget: LilaAdaptsMutationTarget? = receiverExpr.map {
            adaptsMutationTarget(expr: $0, provenance: receiverProvenance, ctx: ctx)
        } ?? nil
        let edge = LilaAdaptsPendingEdge(argTargets: targets, receiverTarget: recvTarget)
        ctx.program.adaptsPendingEdges[calleeKey, default: [:]][dependentKey, default: []].append(edge)
    }

    static func applyAdaptsMutationTarget(
        _ target: LilaAdaptsMutationTarget,
        to collector: LilaAdaptsEffectCollector
    ) {
        switch target {
        case .param(let idx): collector.recordMutatedParam(idx)
        case .selfRef: collector.recordMutatedSelf()
        }
    }

    static func finalizeAdaptsSummary(
        key: String,
        summary: LilaAdaptsSummary,
        ctx: CheckContext
    ) {
        var queue: [(String, LilaAdaptsSummary)] = [(key, summary)]
        var safety = 0
        while !queue.isEmpty, safety < 1024 {
            safety += 1
            let (calleeKey, calleeSummary) = queue.removeFirst()
            if ctx.program.adaptsSummaries[calleeKey] == calleeSummary { continue }
            ctx.program.adaptsSummaries[calleeKey] = calleeSummary
            guard let dependents = ctx.program.adaptsPendingEdges[calleeKey] else { continue }
            for (dependentKey, edges) in dependents.sorted(by: { $0.key < $1.key }) {
                guard let collector = ctx.program.adaptsCollectors[dependentKey],
                      let recipe = ctx.program.adaptsSummaryRecipes[dependentKey] else { continue }
                let mutated = calleeSummary.mutatedParamIndices.union(calleeSummary.bodyMutatedParamIndices)
                for edge in edges {
                    collector.recordEffects(calleeSummary.effectiveEffects, source: "nested Adapts call")
                    collector.recordOrigins(calleeSummary.originDescriptions)
                    for (argIdx, target) in edge.argTargets.enumerated()
                        where argIdx < (mutated.max() ?? -1) + 1 && mutated.contains(argIdx) {
                        if let target { applyAdaptsMutationTarget(target, to: collector) }
                    }
                    if calleeSummary.mutatesSelf, let target = edge.receiverTarget {
                        applyAdaptsMutationTarget(target, to: collector)
                    }
                }
                let updated = computeAdaptsSummary(
                    baseEffects: recipe.baseEffects,
                    collector: collector,
                    params: recipe.params,
                    selfIsMutatingOrConsuming: recipe.selfIsMutatingOrConsuming,
                    ctx: ctx
                )
                if updated != ctx.program.adaptsSummaries[dependentKey] {
                    queue.append((dependentKey, updated))
                }
            }
        }
    }

    static func adaptsCallExprName(_ expr: LilaExpr) -> String? {
        switch expr {
        case .call(let n, _):
            return n
        case .genericCall(let n, _, _):
            return n
        default:
            return nil
        }
    }

    static func adaptsSummaryFromCallExpr(
        _ expr: LilaExpr,
        ctx: CheckContext
    ) -> (name: String, summary: LilaAdaptsSummary)? {
        guard let name = adaptsCallExprName(expr),
              let summary = ctx.program.adaptsSummaries["func:\(name)"] else {
            return nil
        }
        return (name, summary)
    }
}
