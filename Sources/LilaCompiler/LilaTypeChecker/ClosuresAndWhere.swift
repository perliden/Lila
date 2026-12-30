// ClosuresAndWhere.swift
//
// Closure type inference and capture validation, plus statement-level
// `where` clause declaration resolution and checking for LilaTypeChecker.

import Foundation

// Whether a closure literal lowers to a plain raw fn ptr, erased closure box/view, or unboxed struct.
private enum ClosureLoweringMode {
    case plainFunction
    case erasedSingle
    case erasedView
    case unboxed

    var isErased: Bool {
        switch self {
        case .plainFunction, .erasedSingle, .erasedView: return true
        case .unboxed: return false
        }
    }
}

// Per-closure capture-lowering accumulators shared by the capture handlers below.
private struct ClosureCaptureState {
    var loweredCaptures: [LilaLoweredCapture] = []
    var capturedBindings: [(name: String, type: LilaType)] = []
    var capturedPathMap: [[String]: String] = [:]
    var capturedVarNames: Set<String> = []
    var copyCaptureNames: Set<String> = []
    var mutableCaptureNames: Set<String> = []
    var takeableCaptureNames: Set<String> = []
    var mutVarOwnedNames: Set<String> = []
    var introducedNames: Set<String> = []
    var capturedPathKeys: Set<[String]> = []
    var capturesSinglePtr = false
    var capturesLocalPtr = false
    var capturesLinkSelf = false
    var capturesMutVarOwned = false
    var capturesMutBorrow = false
    var capturesSyncPtr = false
    var accumulatedProvenance: LilaTypeChecker.TwoComponentProvenance = .empty
    var capCounter = 0
}

// Result of checking and validating one capture path expression before it is
// recorded into the closure's capture tables.
private struct ValidatedPathCapture {
    let loweredInit: LilaExpr
    let capType: LilaType
    let erasedType: LilaType
    let isLocalCap: Bool
    let isSingleCap: Bool
    let linksSelf: Bool
    let hasSync: Bool
    let provenance: LilaTypeChecker.TwoComponentProvenance
}

// Result of type-checking a closure body in isolated state.
private struct ClosureBodyCheckResult {
    let loweredBody: [LilaStmt]
    let returnType: LilaType
    let effects: LilaEffectSet
    let usedEffects: LilaEffectSet
    let violatesPurity: Bool
    let mutatedCaptureNames: Set<String>
    let consumedCaptureNames: Set<String>
}

// Statement-level `where` helper accepted eagerly (no captures or type inference).
private struct EagerWhereFunc {
    let visibility: LilaVisibility
    let annotations: LilaAnnotations
    let name: String
    let params: [LilaParam]
    let returnType: LilaType
    let isSingleExprBody: Bool
    let body: [LilaStmt]
    let nestedWhere: [LilaStmt]
}

// Rewrites unshadowed references to captured field names into `__closure_self.<field>`
// inside the lowered body of a capturing unboxed closure.
private struct ClosureSelfRewriter: LilaASTRewriter {
    let selfParamName: String
    let capturedNames: Set<String>
    var shadowed: Set<String> = []

    private static func collectPatternBindings(_ pattern: LilaPattern, into names: inout Set<String>) {
        switch pattern {
        case .wildcard, .identifier, .intLiteral, .boolLiteral, .stringLiteral:
            return
        case .binding(let name), .mutableBinding(let name):
            names.insert(name)
        case .variant(_, _, let subpatterns):
            for sub in subpatterns {
                collectPatternBindings(sub, into: &names)
            }
        case .tuple(let items):
            for item in items {
                collectPatternBindings(item, into: &names)
            }
        }
    }

    private mutating func rewriteScopedStmts(_ stmts: [LilaStmt]) throws -> [LilaStmt] {
        let saved = shadowed
        defer { shadowed = saved }
        return try rewriteStmts(stmts)
    }

    mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
        switch stmt {
        case .letDecl(let vis, let name, let type, let value):
            let newVal = try rewriteExpr(value)
            shadowed.insert(name)
            return .letDecl(visibility: vis, name: name, type: type, value: newVal)
        case .letDestructure(let vis, let pattern, let type, let value):
            let newVal = try rewriteExpr(value)
            Self.collectPatternBindings(pattern, into: &shadowed)
            return .letDestructure(visibility: vis, pattern: pattern, type: type, value: newVal)
        case .varDecl(let name, let type, let value):
            let newVal = try rewriteExpr(value)
            shadowed.insert(name)
            return .varDecl(name: name, type: type, value: newVal)
        case .ifElse(let cond, let thenBranch, let elseBranch, let isElseIf):
            let newCond = try rewriteExpr(cond)
            let newThen = try rewriteScopedStmts(thenBranch)
            let newElse = try elseBranch.map { try rewriteScopedStmts($0) }
            return .ifElse(cond: newCond, thenBranch: newThen, elseBranch: newElse, isElseIf: isElseIf)
        case .whileLoop(let cond, let body):
            let newCond = try rewriteExpr(cond)
            let newBody = try rewriteScopedStmts(body)
            return .whileLoop(cond: newCond, body: newBody)
        case .forLoop(let varName, let start, let end, let body):
            let newStart = try rewriteExpr(start)
            let newEnd = try rewriteExpr(end)
            let saved = shadowed
            shadowed.insert(varName)
            let newBody = try rewriteStmts(body)
            shadowed = saved
            return .forLoop(varName: varName, start: newStart, end: newEnd, body: newBody)
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            let newStart = try rewriteExpr(start)
            let newEnd = try rewriteExpr(end)
            let saved = shadowed
            shadowed.insert(varName)
            let newBody = try rewriteStmts(body)
            shadowed = saved
            return .forRangeLoop(varName: varName, start: newStart, end: newEnd, isInclusive: isInclusive, body: newBody)
        case .forEachLoop(let varName, let mode, let collection, let body):
            let newColl = try rewriteExpr(collection)
            let saved = shadowed
            shadowed.insert(varName)
            let newBody = try rewriteStmts(body)
            shadowed = saved
            return .forEachLoop(varName: varName, mode: mode, collection: newColl, body: newBody)
        case .forEachPatternLoop(let pattern, let mode, let collection, let body):
            let newColl = try rewriteExpr(collection)
            let saved = shadowed
            Self.collectPatternBindings(pattern, into: &shadowed)
            let newBody = try rewriteStmts(body)
            shadowed = saved
            return .forEachPatternLoop(pattern: pattern, mode: mode, collection: newColl, body: newBody)
        case .block(let body):
            return .block(try rewriteScopedStmts(body))
        case .matchStmt(let subject, let arms):
            let newSubject = try rewriteExpr(subject)
            var newArms: [LilaMatchArm] = []
            newArms.reserveCapacity(arms.count)
            for arm in arms {
                let saved = shadowed
                Self.collectPatternBindings(arm.pattern, into: &shadowed)
                for key in arm.borrowedBindings.keys {
                    shadowed.insert(key)
                }
                let newGuard = try arm.guardExpr.map { try rewriteExpr($0) }
                let newBody = try rewriteStmts(arm.body)
                shadowed = saved
                newArms.append(LilaMatchArm(
                    pattern: arm.pattern,
                    guardExpr: newGuard,
                    body: newBody,
                    borrowedBindings: arm.borrowedBindings
                ))
            }
            return .matchStmt(subject: newSubject, arms: newArms)
        case .assignment(let name, let value):
            let newVal = try rewriteExpr(value)
            if capturedNames.contains(name) && !shadowed.contains(name) {
                return .memberAssignment(target: .variable(selfParamName), member: name, value: newVal)
            }
            return .assignment(name: name, value: newVal)
        case .funcDecl(let vis, let ann, let isComptime, let name, let typeParams, let params, let ret, let isSingle, let body, let whereDecls):
            // Nested lowered functions own their own scope and captures.
            let _ = (vis, ann, isComptime, name, typeParams, params, ret, isSingle, body, whereDecls)
            return stmt
        default:
            return try stmt.mapChildren(&self)
        }
    }

    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
        switch expr {
        case .variable(let name):
            if capturedNames.contains(name) && !shadowed.contains(name) {
                return .memberAccess(target: .variable(selfParamName), member: name)
            }
            return expr
        case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
            // Only rewrite capture initializers evaluated in the enclosing closure scope.
            var newCaps: [LilaLoweredCapture] = []
            newCaps.reserveCapacity(captures.count)
            for cap in captures {
                newCaps.append(LilaLoweredCapture(
                    name: cap.name,
                    type: cap.type,
                    initExpr: try rewriteExpr(cap.initExpr),
                    isOwnedMove: cap.isOwnedMove
                ))
            }
            return .loweredClosure(name: name, annotations: ann, captures: newCaps, params: params, returnType: ret, body: body)
        default:
            return try expr.mapChildren(&self)
        }
    }
}

extension LilaTypeChecker {
    // MARK: Closures & Statement-Level `where`

    private static func joinCallableEffects(_ effects: [LilaEffectSet]) -> LilaEffectSet {
        if effects.allSatisfy({ $0.isPure }) {
            return .pure
        }
        if effects.allSatisfy({ !$0.hasAmbientEffects }) {
            return .contained
        }
        var raw: UInt16 = 0
        for e in effects {
            raw |= e.ambientOnly.rawValue
        }
        return LilaEffectSet(rawValue: raw)
    }

    /// Computes a common erased `(P...) -> R` function type when unifying distinct
    /// function items, 0-capture unboxed closures, and/or erased function types.
    /// Returns `nil` if any element is a capturing closure or non-callable, or if
    /// signatures (params/return) do not match identically.
    static func commonErasedFunctionType(
        for types: [LilaType],
        ctx: CheckContext
    ) -> LilaType? {
        guard types.count >= 2 else { return nil }
        let uniqueTypes = Set(types)
        guard uniqueTypes.count >= 2 else { return nil }

        var refParams: [LilaFunctionParam]?
        var refRet: LilaType?
        var effects: [LilaEffectSet] = []
        effects.reserveCapacity(types.count)

        for t in types {
            let params: [LilaFunctionParam]
            let ret: LilaType
            let eff: LilaEffectSet
            if let sig = t.functionSignature {
                params = sig.params
                ret = sig.returnType
                eff = sig.effects
            } else if let info = unboxedCallableInfo(for: t, env: ctx.program.env),
                      info.kind == .functionItem || (info.kind == .closure && !info.takesSelf) {
                params = info.params
                ret = info.returnType
                eff = info.effects
            } else {
                return nil
            }
            if let rp = refParams, let rr = refRet {
                guard rp == params && rr == ret else { return nil }
            } else {
                refParams = params
                refRet = ret
            }
            effects.append(eff)
        }
        guard let params = refParams, let ret = refRet else { return nil }
        return .function(params: params, returnType: ret, effects: joinCallableEffects(effects))
    }

    private static func rewriteUnifiedCallableReturns(
        _ stmts: [LilaStmt],
        env: LilaTypeEnv
    ) -> [LilaStmt] {
        stmts.map { stmt in
            switch stmt {
            case .returnStmt(let expr):
                guard let expr else { return stmt }
                if case .call(let sName, let args) = expr, args.isEmpty,
                   let info = env.lookupStruct(sName)?.callableInfo, !info.takesSelf {
                    return .returnStmt(.functionRef(info.callTargetCanonicalName))
                }
                return stmt
            case .ifElse(let cond, let thenBranch, let elseBranch, let isElseIf):
                return .ifElse(
                    cond: cond,
                    thenBranch: rewriteUnifiedCallableReturns(thenBranch, env: env),
                    elseBranch: elseBranch.map { rewriteUnifiedCallableReturns($0, env: env) },
                    isElseIf: isElseIf
                )
            case .whileLoop(let cond, let body):
                return .whileLoop(cond: cond, body: rewriteUnifiedCallableReturns(body, env: env))
            case .forLoop(let v, let s, let e, let body):
                return .forLoop(varName: v, start: s, end: e, body: rewriteUnifiedCallableReturns(body, env: env))
            case .forRangeLoop(let v, let s, let e, let incl, let body):
                return .forRangeLoop(varName: v, start: s, end: e, isInclusive: incl, body: rewriteUnifiedCallableReturns(body, env: env))
            case .forEachLoop(let v, let m, let c, let body):
                return .forEachLoop(varName: v, mode: m, collection: c, body: rewriteUnifiedCallableReturns(body, env: env))
            case .forEachPatternLoop(let p, let m, let c, let body):
                return .forEachPatternLoop(pattern: p, mode: m, collection: c, body: rewriteUnifiedCallableReturns(body, env: env))
            case .block(let body):
                return .block(rewriteUnifiedCallableReturns(body, env: env))
            case .matchStmt(let subj, let arms):
                let newArms = arms.map { arm in
                    LilaMatchArm(
                        pattern: arm.pattern,
                        guardExpr: arm.guardExpr,
                        body: rewriteUnifiedCallableReturns(arm.body, env: env),
                        borrowedBindings: arm.borrowedBindings
                    )
                }
                return .matchStmt(subject: subj, arms: newArms)
            case .funcDecl, .closureDecl:
                return stmt
            default:
                return stmt
            }
        }
    }

    static func sanitizeFunctionItemSuffix(_ canonicalName: String) -> String {
        var out = ""
        out.reserveCapacity(canonicalName.count)
        for ch in canonicalName {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        return out
    }

    static func synthesizeFunctionItem(
        for sig: CheckedFunctionSig,
        displayName: String,
        paramsOverride: [LilaParam]? = nil,
        returnOverride: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(displayName)' cannot be used as a runtime value"
            )
        }
        let itemName = "__LilaFnItem_\(sanitizeFunctionItemSuffix(sig.canonicalName))"
        let resolvedParams = paramsOverride ?? sig.params
        let resolvedRet = returnOverride ?? sig.returnType
        if ctx.program.env.instantiatedStructs[itemName] == nil {
            let fnEff = effectiveEffectsForFunctionValue(sig, ctx: ctx)
            let info = CheckedUnboxedCallableInfo(
                kind: .functionItem,
                callTargetCanonicalName: sig.canonicalName,
                takesSelf: false,
                params: resolvedParams.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: resolvedRet,
                effects: fnEff,
                annotations: sig.annotations
            )
            let structDef = CheckedStructDef(
                isLocal: false,
                name: itemName,
                typeParams: [],
                conformances: [],
                fields: [],
                deinitBody: nil,
                deinitEffects: .pure,
                definingScopeDepth: 0,
                callableInfo: info
            )
            ctx.program.env.instantiatedStructs[itemName] = structDef
            if ctx.callable.activeTypeParams.isEmpty {
                let decl: LilaStmt = .structDecl(
                    visibility: .private,
                    isLocal: false,
                    name: itemName,
                    typeParams: [],
                    conformances: [],
                    fields: [],
                    deinitBody: nil
                )
                ctx.program.loweredTypeDeclsByCanonical[itemName] = decl
                ctx.program.emittedMonoDeclsByDepth[0, default: []].append(decl)
            }
        }
        return (.call(name: itemName, args: []), .custom(itemName))
    }

    static func tryCoerceUnboxedCallableToErased(
        expr: LilaExpr,
        actualType: LilaType,
        targetType: LilaType,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType)? {
        let targetBase = targetType.pointeeType ?? targetType
        guard let targetSig = targetBase.functionSignature,
              let info = unboxedCallableInfo(for: actualType, env: ctx.program.env) else {
            return nil
        }
        if info.kind == .closure && info.takesSelf {
            throw LilaCompileError.closureError(
                "cannot silently box capturing unboxed closure variable of type '\(actualType.descriptionName)' into erased function type '\(targetType.descriptionName)'; annotate the binding with '\(targetType.descriptionName)' or accept a generic 'Callable' parameter"
            )
        }
        let equivFnType = LilaType.function(
            params: info.params,
            returnType: info.returnType,
            effects: info.effects
        )
        let targetFnType = LilaType.function(
            params: targetSig.params,
            returnType: targetSig.returnType,
            effects: targetSig.effects
        )
        guard isTypeAssignable(equivFnType, to: targetFnType) else {
            throw LilaCompileError.typeMismatch(
                expected: targetType.descriptionName,
                actual: equivFnType.descriptionName
            )
        }
        let _ = expr
        if case .erasedClosure(let ep, let er, let ee) = targetBase {
            let forwardParams = ep.enumerated().map { idx, p in
                LilaParam(name: "_p\(idx)", type: ctx.program.env.eraseToRuntimeType(p.type), isTake: p.isTake)
            }
            let callArgs = forwardParams.map { p in
                LilaCallArg(expr: p.isTake ? .take(.variable(p.name)) : .variable(p.name))
            }
            let callExpr: LilaExpr = .call(name: info.callTargetCanonicalName, args: callArgs)
            let body: [LilaStmt] = (er == .void) ? [.expr(callExpr)] : [.returnStmt(callExpr)]
            let thunk: LilaExpr = .loweredClosure(
                name: ctx.freshSyntheticName(for: "__coerced_fn"),
                annotations: LilaAnnotations(sideEffects: ee),
                captures: [],
                params: forwardParams,
                returnType: ctx.program.env.eraseToRuntimeType(er),
                body: body
            )
            return (thunk, targetBase)
        }
        return (.functionRef(info.callTargetCanonicalName), targetBase)
    }

    static func checkSelfRecursiveClosureCall(
        name: String,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType)? {
        guard let selfInfo = ctx.selfRecursiveClosure, selfInfo.name == name else {
            return nil
        }
        if let idx = args.firstIndex(where: { $0.label != nil }), let label = args[idx].label {
            throw attachCallArgSpan(
                .labeledArgumentOnFunctionValue(functionType: name, label: label),
                argIndex: idx,
                arg: args[idx],
                ctx: ctx
            )
        }
        // Self-recursive edges contribute no additional ambient effects.
        let (loweredArgs, _) = try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: selfInfo.params,
            calleeEffects: .pure,
            defaultContext: nil,
            ctx: &ctx
        )
        var finalArgs: [LilaCallArg] = []
        if selfInfo.takesSelf {
            finalArgs.append(LilaCallArg(expr: .variable(selfInfo.selfParamName)))
        }
        finalArgs.append(contentsOf: loweredArgs)
        return (.call(name: selfInfo.callTargetCanonicalName, args: finalArgs), selfInfo.returnType)
    }

    struct CallableCallSite {
        let isTakeCallee: Bool
        let isFreshRvalue: Bool
        let isMutablePlace: Bool
        let isBorrowedPlace: Bool
        let displayName: String?

        static func rvalue(displayName: String? = nil) -> CallableCallSite {
            CallableCallSite(
                isTakeCallee: false,
                isFreshRvalue: true,
                isMutablePlace: true,
                isBorrowedPlace: false,
                displayName: displayName
            )
        }
    }

    private static func callableDisplayDesc(_ expr: LilaExpr) -> String? {
        switch expr {
        case .variable(let name):
            return name
        case .memberAccess(_, let member):
            return member
        default:
            return nil
        }
    }

    static func classifyCallableCallSite(for expr: LilaExpr, ctx: CheckContext) -> CallableCallSite {
        if case .take(let inner) = expr {
            return CallableCallSite(
                isTakeCallee: true,
                isFreshRvalue: false,
                isMutablePlace: false,
                isBorrowedPlace: false,
                displayName: callableDisplayDesc(inner)
            )
        }
        switch expr {
        case .variable(let name):
            if let binding = ctx.program.env.lookupVariable(name) {
                let isMutPtr = binding.type.pointerKind == .local(isMutable: true)
                let isViewPtr = binding.type.pointerKind == .local(isMutable: false)
                return CallableCallSite(
                    isTakeCallee: false,
                    isFreshRvalue: false,
                    isMutablePlace: binding.isMutable || isMutPtr,
                    isBorrowedPlace: isMutPtr || isViewPtr,
                    displayName: name
                )
            }
            return CallableCallSite(
                isTakeCallee: false,
                isFreshRvalue: false,
                isMutablePlace: false,
                isBorrowedPlace: false,
                displayName: name
            )
        case .memberAccess(let target, let member):
            let isMut = isMutableMemberPlace(target: target, member: member, ctx: ctx)
            return CallableCallSite(
                isTakeCallee: false,
                isFreshRvalue: false,
                isMutablePlace: isMut,
                isBorrowedPlace: false,
                displayName: member
            )
        case .subscriptAccess(let target, _):
            let isMut = isMutablePlaceExpr(target, ctx: ctx)
            return CallableCallSite(
                isTakeCallee: false,
                isFreshRvalue: false,
                isMutablePlace: isMut,
                isBorrowedPlace: false,
                displayName: nil
            )
        default:
            return .rvalue()
        }
    }

    private static func isMutablePlaceExpr(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            guard let binding = ctx.program.env.lookupVariable(name) else { return false }
            return binding.isMutable || binding.type.pointerKind?.isMutable == true
        case .memberAccess(let target, let member):
            return isMutableMemberPlace(target: target, member: member, ctx: ctx)
        case .subscriptAccess(let target, _):
            return isMutablePlaceExpr(target, ctx: ctx)
        default:
            return false
        }
    }

    private static func isMutableMemberPlace(target: LilaExpr, member: String, ctx: CheckContext) -> Bool {
        guard let rootMut = Optional(isMutablePlaceExpr(target, ctx: ctx)), rootMut else { return false }
        if case .variable(let name) = target,
           let binding = ctx.program.env.lookupVariable(name),
           case .custom(let objName) = binding.type.pointeeType ?? binding.type,
           let obj = ctx.program.env.lookupObject(objName),
           let field = obj.fields.first(where: { $0.name == member }) {
            return field.isMutable
        }
        return true
    }

    static func validateCallableTierCallSite(
        tier: CallableTier,
        callSite: CallableCallSite,
        ctx: CheckContext
    ) throws {
        let name = callSite.displayName ?? "callable"
        try PureReadConditionValidator.forbidCallableTierInCondition(
            tier: tier,
            isExplicitTakeCallee: callSite.isTakeCallee,
            calleeDesc: name,
            ctx: ctx
        )
        if callSite.isTakeCallee {
            return
        }
        switch tier {
        case .call:
            return
        case .mut:
            if !callSite.isFreshRvalue && !callSite.isMutablePlace {
                throw LilaCompileError.closureError(
                    "cannot call 'CallableMut' binding '\(name)' on an immutable 'let' variable; declare it as 'var \(name)' or consume it once with '(take \(name))(...)'"
                )
            }
        case .once:
            if !callSite.isFreshRvalue {
                throw LilaCompileError.closureError(
                    "calling a named 'CallableOnce' binding '\(name)' consumes it; write '(take \(name))(...)'"
                )
            }
        }
    }

    static func checkUnboxedOrAbstractCallableCall(
        calleeName: String?,
        loweredCallee: LilaExpr,
        calleeType: LilaType,
        args: [LilaCallArg],
        callSite: CallableCallSite? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType)? {
        let baseType = calleeType.pointeeType ?? calleeType
        let site = callSite ?? .rvalue(displayName: calleeName)
        try PureReadConditionValidator.forbidSyncPtrArgument(type: baseType, ctx: ctx)

        // Type-erased `single const ptr Invocation<R>` satisfies `CallableOnce() -> R`.
        if case .pointer(.single(isMutable: false), .invocation(let invRet, let invEff)) = calleeType {
            if let idx = args.firstIndex(where: { $0.label != nil }), let label = args[idx].label {
                throw attachCallArgSpan(
                    .labeledArgumentOnFunctionValue(functionType: calleeType.descriptionName, label: label),
                    argIndex: idx,
                    arg: args[idx],
                    ctx: ctx
                )
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            try validateCallableTierCallSite(tier: .once, callSite: site, ctx: ctx)
            let allowContainedLocal = ctx.callable.isPure && invEff == .contained
            try EffectContractValidator.checkCallContract(
                effects: invEff,
                operation: "calling '\(calleeName ?? "invocation")'",
                pureOperation: "calling '\(calleeName ?? "invocation")'",
                allowContainedLocalCallInPure: allowContainedLocal,
                ctx: &ctx
            )
            return (.intrinsicCall(name: "__executeInvocation", typeArgs: [invRet], args: [loweredCallee]), invRet)
        }

        if let info = unboxedCallableInfo(for: baseType, env: ctx.program.env) {
            if let idx = args.firstIndex(where: { $0.label != nil }), let label = args[idx].label {
                let displaySig = LilaType.function(
                    params: info.params,
                    returnType: info.returnType,
                    effects: info.annotations.sideEffects ?? .unannotatedDefault
                ).descriptionName
                throw attachCallArgSpan(
                    .labeledArgumentOnFunctionValue(functionType: displaySig, label: label),
                    argIndex: idx,
                    arg: args[idx],
                    ctx: ctx
                )
            }
            try validateCallableTierCallSite(tier: info.tier, callSite: site, ctx: ctx)
            if ctx.isCheckingUnboxedClosureBody,
               info.tier == .mut,
               !site.isTakeCallee,
               let cname = site.displayName,
               ctx.closureCapturedVarNames.contains(cname) {
                if ctx.closureMutableCaptureNames.contains(cname) {
                    ctx.closureMutatedCaptureNames.insert(cname)
                } else if ctx.closureCopyCaptureNames.contains(cname) {
                    throw LilaCompileError.closureError(
                        "cannot call 'CallableMut' on copy-captured '\(cname)'; use '[var \(cname)]' or '[mut \(cname)]'"
                    )
                }
            }
            let allowContainedLocal = ctx.callable.isPure && info.effects == .contained
            if ctx.callable.isAdaptsScope {
                try ctx.withAdaptingOperation { inner in
                    try EffectContractValidator.checkCallContract(
                        effects: info.effects,
                        operation: "calling '\(calleeName ?? info.callTargetCanonicalName)'",
                        pureOperation: "calling '\(calleeName ?? info.callTargetCanonicalName)'",
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                }
            } else {
                try EffectContractValidator.checkCallContract(
                    effects: info.effects,
                    operation: "calling '\(calleeName ?? info.callTargetCanonicalName)'",
                    pureOperation: "calling '\(calleeName ?? info.callTargetCanonicalName)'",
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
            }
            let params = info.params.enumerated().map {
                LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: params,
                calleeEffects: info.effects,
                defaultContext: nil,
                ctx: &ctx,
                allowMonomorphizedViewDeref: ctx.callable.isCheckingMonomorphizedCopy
            )
            let adaptsPureLocalCheck = ctx.callable.isAdaptsScope
                && ctx.callable.adaptsBaseEffects.isPure
                && (allowContainedLocal || info.effects == .contained)
            if (allowContainedLocal || adaptsPureLocalCheck) && !isContainedDirectCallLocalSafe(
                params: params,
                args: args,
                argProvenances: argProvenances,
                ctx: ctx
            ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' callable '\(calleeName ?? info.callTargetCanonicalName)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: params,
                args: args,
                argProvenances: argProvenances,
                ctx: ctx
            )
            var finalArgs: [LilaCallArg] = []
            if info.takesSelf {
                if info.tier == .mut && calleeType.pointerKind != .local(isMutable: true) {
                    finalArgs.append(LilaCallArg(expr: .mutBorrow(loweredCallee)))
                } else {
                    finalArgs.append(LilaCallArg(expr: loweredCallee))
                }
            }
            finalArgs.append(contentsOf: loweredArgs)
            return (.call(name: info.callTargetCanonicalName, args: finalArgs), info.returnType)
        }

        if isAbstractType(baseType, ctx: ctx),
           let callableCap = capabilities(for: baseType, ctx: ctx).callable {
            if let idx = args.firstIndex(where: { $0.label != nil }), let label = args[idx].label {
                throw attachCallArgSpan(
                    .labeledArgumentOnFunctionValue(functionType: calleeName ?? baseType.descriptionName, label: label),
                    argIndex: idx,
                    arg: args[idx],
                    ctx: ctx
                )
            }
            try validateCallableTierCallSite(tier: callableCap.tier, callSite: site, ctx: ctx)
            let effForArgs: LilaEffectSet
            let allowContainedLocal: Bool
            let adaptsScope = ctx.callable.isAdaptsScope
            if adaptsScope { ctx.callable.sawAdaptingOperation = true }
            if let constraint = callableCap.effectConstraint {
                effForArgs = constraint.effects
                allowContainedLocal = ctx.callable.isPure && effForArgs == .contained
                if adaptsScope {
                    try ctx.withAdaptingOperation { inner in
                        try EffectContractValidator.checkCallContract(
                            effects: effForArgs,
                            operation: "calling '\(calleeName ?? baseType.descriptionName)'",
                            pureOperation: "calling '\(calleeName ?? baseType.descriptionName)'",
                            allowContainedLocalCallInPure: allowContainedLocal,
                            ctx: &inner
                        )
                    }
                } else {
                    try EffectContractValidator.checkCallContract(
                        effects: effForArgs,
                        operation: "calling '\(calleeName ?? baseType.descriptionName)'",
                        pureOperation: "calling '\(calleeName ?? baseType.descriptionName)'",
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &ctx
                    )
                }
            } else {
                effForArgs = .pure
                allowContainedLocal = false
                if !adaptsScope {
                    ctx.callable.invokedEffectAgnosticRequirement = true
                }
            }
            let params = callableCap.params.enumerated().map {
                LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: params,
                calleeEffects: effForArgs,
                defaultContext: nil,
                ctx: &ctx
            )
            let adaptsPureLocalCheck = adaptsScope && ctx.callable.adaptsBaseEffects.isPure
            if (allowContainedLocal || adaptsPureLocalCheck) && !isContainedDirectCallLocalSafe(
                params: params,
                args: args,
                argProvenances: argProvenances,
                ctx: ctx
            ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' callable '\(calleeName ?? baseType.descriptionName)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: params,
                args: args,
                argProvenances: argProvenances,
                ctx: ctx
            )
            return (.callValue(callee: loweredCallee, args: loweredArgs), callableCap.returnType)
        }

        return nil
    }

    static func isClosureArgExpr(_ expr: LilaExpr, ctx: CheckContext) -> (isClosure: Bool, hasOmittedParamType: Bool) {
        if case .closureExpr(_, _, let params, _, _, _) = expr {
            return (true, params.contains { $0.type == .inferred })
        }
        if case .variable(let vn) = expr, let pending = ctx.pendingStatementWhereDecls[vn] {
            if case .closureDecl(_, _, _, let params, _, _, _, _) = pending.decl {
                return (true, params.contains { $0.type == .inferred })
            }
            if case .funcDecl(_, _, _, _, _, let params, _, _, _, _) = pending.decl {
                return (true, params.contains { $0.type == .inferred })
            }
            return (true, false)
        }
        return (false, false)
    }

    static func closureShouldDeferForParams(
        pattern: LilaType,
        argExpr: LilaExpr,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> Bool {
        let (isClos, hasOmitted) = isClosureArgExpr(argExpr, ctx: ctx)
        guard isClos && hasOmitted else { return false }
        let fnSig = pattern.pointeeType ?? pattern
        if let sig = fnSig.functionSignature {
            return sig.params.contains { containsAnyTypeParam($0.type, paramNames) }
        }
        if isAbstractType(fnSig, ctx: ctx),
           let callableCap = capabilities(for: fnSig, ctx: ctx).callable {
            return callableCap.params.contains { containsAnyTypeParam($0.type, paramNames) }
        }
        return false
    }

    static func closureExpectedHint(
        from pattern: LilaType,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> LilaType? {
        let base = pattern.pointeeType ?? pattern
        if let sig = base.functionSignature {
            guard !sig.params.contains(where: { containsAnyTypeParam($0.type, paramNames) }) else {
                return nil
            }
            let hintRet: LilaType = containsAnyTypeParam(sig.returnType, paramNames) ? .inferred : sig.returnType
            if case .erasedClosure = base {
                let hintBase: LilaType = .erasedClosure(params: sig.params, returnType: hintRet, effects: sig.effects)
                if case .pointer(let pk, _) = pattern {
                    return .pointer(pk, hintBase)
                }
                return hintBase
            }
            return .function(params: sig.params, returnType: hintRet, effects: sig.effects)
        }
        if isAbstractType(base, ctx: ctx),
           capabilities(for: base, ctx: ctx).callable != nil {
            return nil
        }
        guard !containsAnyTypeParam(pattern, paramNames) && (isConcreteType(pattern, ctx: ctx) || isAbstractType(pattern, ctx: ctx)) else {
            return nil
        }
        return pattern.pointeeType ?? pattern
    }

    static func extractCapturePathSegments(_ expr: LilaExpr) -> [String]? {
        if case .selfRef = expr {
            return ["self"]
        }
        if case .variable(let name) = expr {
            return [name]
        }
        if case .memberAccess(let target, let member) = expr {
            guard let prefix = extractCapturePathSegments(target) else { return nil }
            return prefix + [member]
        }
        return nil
    }

    static func isPathInCapturedPaths(_ segs: [String], ctx: CheckContext) -> Bool {
        guard !ctx.closureCapturedPaths.isEmpty else { return false }
        for len in stride(from: segs.count, through: 1, by: -1) {
            if ctx.closureCapturedPaths[Array(segs.prefix(len))] != nil {
                return true
            }
        }
        return false
    }

    static func resolveCapturedPathExpr(
        _ segs: [String],
        ctx: CheckContext
    ) -> (synName: String, type: LilaType, remaining: [String])? {
        for len in stride(from: segs.count, through: 1, by: -1) {
            let prefix = Array(segs.prefix(len))
            if let synName = ctx.closureCapturedPaths[prefix],
               let binding = ctx.program.env.lookupVariable(synName) {
                return (synName, binding.type, Array(segs.dropFirst(len)))
            }
        }
        return nil
    }

    private static func checkCapturePathExpr(
        _ segs: [String],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if segs.count >= 2 && segs[0] == "self",
           let selfType = ctx.callable.selfType,
           let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
           let fieldDef = objDef.fields.first(where: { $0.name == segs[1] }),
           fieldDef.visibility == .isolated {
            throw LilaCompileError.isolationError(
                "closures in v1 cannot capture isolated field 'self.\(fieldDef.name)' of '\(objDef.name)'"
            )
        }
        var cur: LilaExpr = segs[0] == "self" ? .selfRef : .variable(segs[0])
        for i in 1..<segs.count {
            cur = .memberAccess(target: cur, member: segs[i])
        }
        return try checkExprFull(cur, expectedType: nil, ctx: &ctx)
    }

    private static func validateCopyableOrSharedCapture(
        type capType: LilaType,
        isolation: IsolationOrigin?,
        pathDesc: String,
        isLocalArg: Bool,
        allowDeinit: Bool = false,
        ctx: CheckContext
    ) throws -> (capturesLocalPtr: Bool, capturesSinglePtr: Bool) {
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(pathDesc)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        try PureReadConditionValidator.forbidSyncPtrArgument(type: capType, ctx: ctx)
        if let syncHit = containsSyncPtr(capType, ctx: ctx) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture '\(syncHit)' ('\(pathDesc)')"
            )
        }
        if containsSynchronizedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'synchronized object' value '\(pathDesc)'"
            )
        }
        if containsIsolatedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'isolated object' value '\(pathDesc)'"
            )
        }
        if !allowDeinit && !satisfiesNoDeinit(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            throw LilaCompileError.closureError(
                "erased closures cannot capture value '\(pathDesc)' of type '\(capType.descriptionName)' (does not satisfy 'NoDeinit')"
            )
        }
        if let origin = isolation {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: pathDesc, origin: origin)
        }
        let isCapCopyable = satisfiesCopyable(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        if case .pointer(let pKind, _) = capType {
            if pKind.isLocal {
                if pKind.isMutable {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'mut' borrow ('\(pathDesc)')"
                    )
                }
                if !isCapCopyable {
                    throw LilaCompileError.closureError(
                        "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                    )
                }
                if !isLocalArg {
                    throw LilaCompileError.pointerError("closure capturing '\(pathDesc)' ('\(pKind.modifierDescription)') is strictly local and cannot escape"
                    )
                }
                return (capturesLocalPtr: true, capturesSinglePtr: false)
            }
            if case .multiple(let isMut) = pKind {
                if isMut {
                    if !isCapCopyable {
                        throw LilaCompileError.closureError(
                            "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                        )
                    }
                    if !isLocalArg {
                        throw LilaCompileError.pointerError(
                            "closure capturing '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                        )
                    }
                    return (capturesLocalPtr: true, capturesSinglePtr: false)
                }
                return (capturesLocalPtr: false, capturesSinglePtr: false)
            }
            if case .single = pKind {
                throw LilaCompileError.pointerError("cannot capture 'single' pointer '\(pathDesc)' without 'take'"
                )
            }
        }
        if containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            if !isCapCopyable {
                throw LilaCompileError.closureError(
                    "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                )
            }
            if !isLocalArg {
                throw LilaCompileError.pointerError(
                    "closure capturing '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                )
            }
            return (capturesLocalPtr: true, capturesSinglePtr: false)
        }
        if !satisfiesEscapable(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            if !isCapCopyable {
                throw LilaCompileError.closureError(
                    "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                )
            }
            if !isLocalArg {
                throw LilaCompileError.pointerError("closure capturing local view '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                )
            }
            return (capturesLocalPtr: true, capturesSinglePtr: false)
        }
        if isNonCopyable(capType, ctx: ctx) {
            throw LilaCompileError.pointerError("cannot capture non-copyable value '\(pathDesc)' of type '\(capType.descriptionName)'; wrap in 'single (const | mut) ptr' and capture via 'take'"
            )
        }
        return (capturesLocalPtr: false, capturesSinglePtr: false)
    }

    // Resolve a type annotation written on a closure/where helper, substituting self and associated types.
    private static func resolveClosureAnnotationType(_ raw: LilaType, ctx: CheckContext) throws -> LilaType {
        let r = try ctx.program.env.resolveType(
            raw,
            activeTypeParams: ctx.callable.activeTypeParams,
            allowInternalBuffer: ctx.callable.isInsideStdlib,
            assocNames: Set(ctx.callable.associatedTypes.keys),
            boundAssociatedTypes: ctx.callable.associatedTypes
        )
        let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
        let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
        return try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
    }

    private static func validateUnboxedCopyCapture(
        type capType: LilaType,
        isolation: IsolationOrigin?,
        pathDesc: String,
        ctx: CheckContext
    ) throws -> Bool {
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(pathDesc)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        try PureReadConditionValidator.forbidSyncPtrArgument(type: capType, ctx: ctx)
        if containsBareSynchronizedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures cannot capture bare 'synchronized object' value '\(pathDesc)'; capture a 'sync (const | mut) ptr' handle instead"
            )
        }
        if containsIsolatedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'isolated object' value '\(pathDesc)' without 'take'"
            )
        }
        if let origin = isolation {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: pathDesc, origin: origin)
        }
        if case .pointer(let pKind, _) = capType {
            if pKind.isLocal && pKind.isMutable {
                throw LilaCompileError.closureError(
                    "closures in v1 cannot capture 'mut' borrow ('\(pathDesc)')"
                )
            }
            if case .single = pKind {
                throw LilaCompileError.pointerError(
                    "cannot capture 'single' pointer '\(pathDesc)' without 'take'"
                )
            }
        }
        let isCapCopyable = satisfiesCopyable(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        let isLocalCap = containsLocalType(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams
        ) || (containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil)
        if !isCapCopyable {
            if !isLocalCap {
                throw LilaCompileError.pointerError(
                    "cannot capture non-copyable value '\(pathDesc)' of type '\(capType.descriptionName)'; use 'take \(pathDesc)' to move ownership into the closure"
                )
            }
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture non-copyable local value '\(pathDesc)' of type '\(capType.descriptionName)'"
            )
        }
        return isLocalCap
    }

    private static func validatePathCapture(
        segs: [String],
        pathDesc: String,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext
    ) throws -> ValidatedPathCapture {
        ctx.lastExprProvenance = .empty
        let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
        let capturedProv = ctx.lastExprProvenance
        let isLocalCap: Bool
        let isSingleCap: Bool
        switch mode {
        case .plainFunction, .erasedSingle, .erasedView:
            if mode == .erasedSingle && containsLocalType(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "closure capturing local value '\(pathDesc)' cannot be boxed into 'single const ptr (...) -> R'"
                )
            }
            (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                type: capType,
                isolation: capIso,
                pathDesc: pathDesc,
                isLocalArg: isLocalArg || mode == .erasedView,
                allowDeinit: mode == .erasedSingle,
                ctx: ctx
            )
        case .unboxed:
            isLocalCap = try validateUnboxedCopyCapture(
                type: capType,
                isolation: capIso,
                pathDesc: pathDesc,
                ctx: ctx
            )
            isSingleCap = false
        }
        let linksSelf = containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        let hasSync = containsSyncPointerHandle(capType, env: ctx.program.env)
        var prov = isLocalCap ? capturedProv.downgradedToRead() : .empty
        if isLocalCap && prov.isEmpty && !linksSelf,
           segs.count == 1 && segs[0] != "self",
           let (binding, depth) = ctx.program.env.lookupVariableWithDepth(segs[0]) {
            let rootPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: segs[0], fields: [])
            prov = TwoComponentProvenance(inherited: [ProvenanceRoot(path: rootPath, mode: .read)])
        }
        return ValidatedPathCapture(
            loweredInit: loweredInit,
            capType: capType,
            erasedType: ctx.program.env.eraseToRuntimeType(capType),
            isLocalCap: isLocalCap,
            isSingleCap: isSingleCap,
            linksSelf: linksSelf,
            hasSync: hasSync,
            provenance: prov
        )
    }

    private static func applyPathCapture(
        _ capture: ValidatedPathCapture,
        name: String,
        state: inout ClosureCaptureState
    ) {
        state.capturesLocalPtr = state.capturesLocalPtr || capture.isLocalCap
        state.capturesSinglePtr = state.capturesSinglePtr || capture.isSingleCap
        if capture.linksSelf {
            state.capturesLinkSelf = true
        }
        if capture.hasSync {
            state.capturesSyncPtr = true
        }
        if !capture.provenance.isEmpty {
            state.accumulatedProvenance = TwoComponentProvenance.union([state.accumulatedProvenance, capture.provenance])
        }
        state.loweredCaptures.append(LilaLoweredCapture(
            name: name,
            type: capture.erasedType,
            initExpr: capture.loweredInit,
            isOwnedMove: false
        ))
        state.capturedBindings.append((name: name, type: capture.capType))
        state.capturedVarNames.insert(name)
        state.copyCaptureNames.insert(name)
    }

    private static func validateMoveVarCaptureCommon(
        varName: String,
        paramNameSet: Set<String>,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws -> (binding: CheckedVarBinding, depth: Int, varKey: VarKey) {
        try PureReadConditionValidator.forbidTake(ctx: ctx)
        guard state.introducedNames.insert(varName).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: varName, isAlias: false)
        }
        if paramNameSet.contains(varName) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: varName, isAlias: false)
        }
        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
            throw LilaCompileError.undefinedVariable(varName)
        }
        try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
        if ctx.closureCapturedVarNames.contains(varName) {
            throw LilaCompileError.closureError(
                "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
            )
        }
        if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(varName) {
            throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single' pointer type"
            )
        }
        let varKey = VarKey(scopeDepth: depth, name: varName)
        if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
            throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
            )
        }
        let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
        if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
            throw LilaCompileError.pointerError("cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
            )
        }
        if depth == 0 {
            try checkGlobalWritePath(.variable(varName), ctx: &ctx)
        } else {
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
        }
        try checkBorrowLocks(
            accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
            isWrite: true,
            ctx: ctx
        )
        if let isoOrigin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: varName, origin: isoOrigin)
        }
        if containsBareSynchronizedObject(binding.type, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures cannot capture bare 'synchronized object' value '\(varName)'; capture a 'sync (const | mut) ptr' handle instead"
            )
        }
        if mode.isErased, let syncHit = containsSyncPtr(binding.type, ctx: ctx) {
            throw LilaCompileError.closureError(
                "erased closures cannot capture '\(syncHit)' ('\(varName)')"
            )
        }
        return (binding, depth, varKey)
    }

    private static func handleUnboxedMoveVarCapture(
        varName: String,
        paramNameSet: Set<String>,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        let (binding, depth, varKey) = try validateMoveVarCaptureCommon(
            varName: varName,
            paramNameSet: paramNameSet,
            mode: .unboxed,
            ctx: &ctx,
            state: &state
        )
        if optionalNonCopyableEscapablePayload(binding.type, ctx: ctx) != nil {
            let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: .variable(varName), expectedType: nil, ctx: &ctx)
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
            let erasedType = ctx.program.env.eraseToRuntimeType(optType)
            state.loweredCaptures.append(LilaLoweredCapture(
                name: varName,
                type: erasedType,
                initExpr: optTakeExpr,
                isOwnedMove: true
            ))
            state.capturedBindings.append((name: varName, type: optType))
            state.capturedVarNames.insert(varName)
            state.mutableCaptureNames.insert(varName)
            state.takeableCaptureNames.insert(varName)
            if containsSyncPointerHandle(optType, env: ctx.program.env) {
                state.capturesSyncPtr = true
            }
            return
        }
        if containsLocalType(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.closureError(
                "closures cannot capture local '!Escapable' value '\(varName)' via 'take'"
            )
        }
        guard isNonCopyable(binding.type, ctx: ctx) else {
            throw LilaCompileError.pointerError(
                "'take' capture requires a non-copyable '!Copyable & Escapable' value or 'Optional<T>' place, found '\(binding.type.descriptionName)'; use '[var \(varName)]' to own a mutable copy"
            )
        }
        ctx.flow.markMoved(varKey)
        ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
        let erasedType = ctx.program.env.eraseToRuntimeType(binding.type)
        state.loweredCaptures.append(LilaLoweredCapture(
            name: varName,
            type: erasedType,
            initExpr: .take(.variable(varName)),
            isOwnedMove: true
        ))
        state.capturedBindings.append((name: varName, type: binding.type))
        state.capturedVarNames.insert(varName)
        state.mutableCaptureNames.insert(varName)
        state.takeableCaptureNames.insert(varName)
        if containsSyncPointerHandle(binding.type, env: ctx.program.env) {
            state.capturesSyncPtr = true
        }
    }

    private static func handleMoveVarCapture(
        varName: String,
        paramNameSet: Set<String>,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        if mode == .erasedView {
            throw LilaCompileError.closureError(
                "local erased closures ('view (...) -> R') cannot use '[take \(varName)]'; use 'single const ptr (...) -> R' or an unboxed closure"
            )
        }
        let (binding, depth, varKey) = try validateMoveVarCaptureCommon(
            varName: varName,
            paramNameSet: paramNameSet,
            mode: mode,
            ctx: &ctx,
            state: &state
        )
        if optionalNonCopyableEscapablePayload(binding.type, ctx: ctx) != nil {
            let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: .variable(varName), expectedType: nil, ctx: &ctx)
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
            state.capturesSinglePtr = true
            let erasedType = ctx.program.env.eraseToRuntimeType(optType)
            state.loweredCaptures.append(LilaLoweredCapture(
                name: varName,
                type: erasedType,
                initExpr: optTakeExpr,
                isOwnedMove: true
            ))
            state.capturedBindings.append((name: varName, type: optType))
            state.capturedVarNames.insert(varName)
            return
        }
        if containsLocalType(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "local access '\(varName)' cannot escape via 'take'"
            )
        }
        guard isNonCopyable(binding.type, ctx: ctx) else {
            throw LilaCompileError.pointerError(
                "'take' capture requires a non-copyable '!Copyable & Escapable' value or 'Optional<T>' place, found '\(binding.type.descriptionName)'"
            )
        }
        ctx.flow.markMoved(varKey)
        ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
        state.capturesSinglePtr = true
        let erasedType = ctx.program.env.eraseToRuntimeType(binding.type)
        state.loweredCaptures.append(LilaLoweredCapture(
            name: varName,
            type: erasedType,
            initExpr: .take(.variable(varName)),
            isOwnedMove: true
        ))
        state.capturedBindings.append((name: varName, type: binding.type))
        state.capturedVarNames.insert(varName)
    }

    private static func handleAliasPathCapture(
        alias: String,
        segs: [String],
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        guard state.introducedNames.insert(alias).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: alias, isAlias: true)
        }
        if paramNameSet.contains(alias) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: alias, isAlias: true)
        }
        let pathDesc = segs.joined(separator: ".")
        let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, mode: mode, ctx: &ctx)
        applyPathCapture(capture, name: alias, state: &state)
    }

    private static func handleAliasExprCapture(
        alias: String,
        initExpr: LilaExpr,
        isMutable: Bool,
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        if isMutable && mode.isErased {
            throw LilaCompileError.closureError(
                "erased closures cannot use mutable owned capture '[var \(alias) := ...]'; use an unboxed closure"
            )
        }
        guard state.introducedNames.insert(alias).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: alias, isAlias: true)
        }
        if paramNameSet.contains(alias) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: alias, isAlias: true)
        }
        ctx.lastExprProvenance = .empty
        let (loweredInit, capType, capIso) = try checkExprFull(initExpr, expectedType: nil, ctx: &ctx)
        let capturedProv = ctx.lastExprProvenance
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(alias)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        try PureReadConditionValidator.forbidSyncPtrArgument(type: capType, ctx: ctx)
        if containsBareSynchronizedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures cannot capture bare 'synchronized object' value '\(alias)'; capture a 'sync (const | mut) ptr' handle instead"
            )
        }
        if let origin = capIso, !isMutable {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: alias, origin: origin)
        }
        let isLocalCap = containsLocalType(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            || (containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil)
        let hasSync = containsSyncPointerHandle(capType, env: ctx.program.env)
        if mode.isErased {
            if hasSync {
                throw LilaCompileError.closureError(
                    "erased closures cannot capture 'sync' pointer value '\(alias)'"
                )
            }
            if isLocalCap && !(isLocalArg || mode == .erasedView) {
                throw LilaCompileError.pointerError("closure capturing local value '\(alias)' is strictly local and cannot escape")
            }
        }
        let isOwned = isNonCopyable(capType, ctx: ctx)
        if !isMutable && isOwned {
            throw LilaCompileError.pointerError(
                "cannot capture non-copyable value '\(alias)' of type '\(capType.descriptionName)' by copy; use '[var \(alias) := ...]' or '[take ...]'"
            )
        }
        if isMutable && isLocalCap {
            throw LilaCompileError.closureError(
                "mutable owned capture '[var \(alias) := ...]' requires an 'Escapable' type, found '\(capType.descriptionName)'"
            )
        }
        let erasedType = ctx.program.env.eraseToRuntimeType(capType)
        state.capturesLocalPtr = state.capturesLocalPtr || isLocalCap
        if hasSync { state.capturesSyncPtr = true }
        if isLocalCap && !capturedProv.isEmpty {
            state.accumulatedProvenance = TwoComponentProvenance.union([state.accumulatedProvenance, capturedProv.downgradedToRead()])
        }
        state.loweredCaptures.append(LilaLoweredCapture(
            name: alias,
            type: erasedType,
            initExpr: loweredInit,
            isOwnedMove: isOwned,
            isMutable: isMutable
        ))
        state.capturedBindings.append((name: alias, type: capType))
        state.capturedVarNames.insert(alias)
        if isMutable {
            state.capturesMutVarOwned = true
            state.mutVarOwnedNames.insert(alias)
            state.mutableCaptureNames.insert(alias)
            state.takeableCaptureNames.insert(alias)
        } else {
            state.copyCaptureNames.insert(alias)
        }
    }

    private static func handleMutVarCopyCapture(
        varName: String,
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        if mode.isErased {
            throw LilaCompileError.closureError(
                "erased closures cannot use mutable owned capture '[var \(varName)]'; use an unboxed closure"
            )
        }
        guard state.introducedNames.insert(varName).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: varName, isAlias: false)
        }
        if paramNameSet.contains(varName) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: varName, isAlias: false)
        }
        let (loweredInit, capType, capIso) = try checkCapturePathExpr([varName], ctx: &ctx)
        let isLocalCap = try validateUnboxedCopyCapture(type: capType, isolation: capIso, pathDesc: varName, ctx: ctx)
        if isLocalCap {
            throw LilaCompileError.closureError(
                "mutable owned capture '[var \(varName)]' requires a 'Copyable & Escapable' variable, found '\(capType.descriptionName)'"
            )
        }
        let erasedType = ctx.program.env.eraseToRuntimeType(capType)
        if containsSyncPointerHandle(capType, env: ctx.program.env) {
            state.capturesSyncPtr = true
        }
        state.capturesMutVarOwned = true
        state.mutVarOwnedNames.insert(varName)
        state.loweredCaptures.append(LilaLoweredCapture(
            name: varName,
            type: erasedType,
            initExpr: loweredInit,
            isOwnedMove: false,
            isMutable: true
        ))
        state.capturedBindings.append((name: varName, type: capType))
        state.capturedVarNames.insert(varName)
        state.mutableCaptureNames.insert(varName)
        state.takeableCaptureNames.insert(varName)
    }

    private static func handleMutBorrowPathCapture(
        segs: [String],
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        let pathDesc = segs.joined(separator: ".")
        if mode.isErased {
            throw LilaCompileError.closureError(
                "erased closures cannot capture mutable borrow '[mut \(pathDesc)]'; use an unboxed closure"
            )
        }
        if let condCtx = ctx.readOnlyConditionContext {
            throw LilaCompileError.pureViolation(
                reason: "cannot capture mutable borrow '[mut \(pathDesc)]' inside \(condCtx.description) (\(condCtx.fixHint))"
            )
        }
        guard state.capturedPathKeys.insert(segs).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: pathDesc, isAlias: false)
        }
        let synName: String
        if segs.count == 1 && segs[0] != "self" {
            guard state.introducedNames.insert(segs[0]).inserted else {
                throw DiagnosticBuilder.duplicateClosureCapture(name: segs[0], isAlias: false)
            }
            if paramNameSet.contains(segs[0]) {
                throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: segs[0], isAlias: false)
            }
            synName = segs[0]
        } else {
            state.capCounter += 1
            synName = "__cap_\(state.capCounter)"
            state.capturedPathMap[segs] = synName
        }
        var targetExpr: LilaExpr = segs[0] == "self" ? .selfRef : .variable(segs[0])
        for i in 1..<segs.count {
            targetExpr = .memberAccess(target: targetExpr, member: segs[i])
        }
        let mutRes = try checkMutBorrowAlias(
            inner: targetExpr,
            targetType: nil,
            varName: pathDesc,
            ctx: &ctx
        )
        let loweredInit = mutRes.loweredVal
        let borrowType = mutRes.targetType
        let capturedProv = mutRes.provenance
        try forbidComptimeOnlyTypeAtRuntime(borrowType, contextDesc: "closure capture 'mut \(pathDesc)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        if containsBareSynchronizedObject(borrowType, env: ctx.program.env)
            || containsSyncPointerHandle(borrowType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures cannot capture mutable borrow of synchronized value '\(pathDesc)'"
            )
        }
        let erasedType = ctx.program.env.eraseToRuntimeType(borrowType)
        state.capturesLocalPtr = true
        state.capturesMutBorrow = true
        var prov = capturedProv
        if prov.isEmpty, segs[0] != "self",
           let (binding, depth) = ctx.program.env.lookupVariableWithDepth(segs[0]) {
            let rootPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: segs[0], fields: Array(segs.dropFirst()))
            prov = TwoComponentProvenance(inherited: [ProvenanceRoot(path: rootPath, mode: .exclusive)])
        }
        if !prov.isEmpty {
            state.accumulatedProvenance = TwoComponentProvenance.union([state.accumulatedProvenance, prov])
        }
        state.loweredCaptures.append(LilaLoweredCapture(
            name: synName,
            type: erasedType,
            initExpr: loweredInit,
            isOwnedMove: false,
            isMutable: true
        ))
        state.capturedBindings.append((name: synName, type: borrowType))
        state.capturedVarNames.insert(synName)
        state.mutableCaptureNames.insert(synName)
    }

    private static func handleCopyPathCapture(
        segs: [String],
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        let pathDesc = segs.joined(separator: ".")
        guard state.capturedPathKeys.insert(segs).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: pathDesc, isAlias: false)
        }
        if segs.count == 1 && segs[0] != "self" {
            let varName = segs[0]
            guard state.introducedNames.insert(varName).inserted else {
                throw DiagnosticBuilder.duplicateClosureCapture(name: varName, isAlias: false)
            }
            if paramNameSet.contains(varName) {
                throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: varName, isAlias: false)
            }
            if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) {
                try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
                let varKey = VarKey(scopeDepth: depth, name: varName)
                if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                    throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                    )
                }
                try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .read, ctx: &ctx)
                try checkBorrowLocks(
                    accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                    isWrite: false,
                    ctx: ctx
                )
            }
            let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, mode: mode, ctx: &ctx)
            applyPathCapture(capture, name: varName, state: &state)
        } else {
            let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, mode: mode, ctx: &ctx)
            let synName = "__cap_\(state.capCounter)_\(segs.joined(separator: "_"))"
            state.capCounter += 1
            applyPathCapture(capture, name: synName, state: &state)
            state.capturedPathMap[segs] = synName
        }
    }

    private static func resolveClosureParams(
        _ params: [LilaParam],
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        expectedFunction: (params: [LilaFunctionParam], ret: LilaType, effects: LilaEffectSet)?,
        unboxedHint: UnboxedCallableHint?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> [LilaParam] {
        var resolvedParams: [LilaParam] = []
        resolvedParams.reserveCapacity(params.count)
        for (i, param) in params.enumerated() {
            let pType: LilaType
            var pIsTake = param.isTake
            if param.type == .inferred {
                let canInfer = isLocalArg || (mode == .unboxed && unboxedHint != nil)
                if !canInfer {
                    throw LilaCompileError.closureError(
                        "standalone closure parameter '\(param.name)' must have an explicit type"
                    )
                }
                if let exp = expectedFunction {
                    guard i < exp.params.count else {
                        throw LilaCompileError.argumentCountMismatch(expected: exp.params.count, actual: params.count)
                    }
                    let candidate = exp.params[i]
                    if candidate.type == .inferred {
                        throw LilaCompileError.closureError(
                            "cannot infer type for closure parameter '\(param.name)'"
                        )
                    }
                    pType = candidate.type
                    if candidate.isTake || param.isTake {
                        let needsOwnership = isNonCopyable(pType, ctx: ctx) || isAbstractType(pType, ctx: ctx)
                        if candidate.isTake && !param.isTake && needsOwnership {
                            throw LilaCompileError.closureError(
                                "closure parameter '\(param.name)' must declare 'take' to match 'take \(pType.descriptionName)'; write 'fn (take \(param.name)) = ...'"
                            )
                        }
                        if param.isTake && !needsOwnership {
                            pIsTake = false
                        }
                    }
                } else if let hint = unboxedHint {
                    guard i < hint.params.count else {
                        throw LilaCompileError.argumentCountMismatch(expected: hint.params.count, actual: params.count)
                    }
                    let candidate = hint.params[i]
                    if candidate.type == .inferred {
                        throw LilaCompileError.closureError(
                            "cannot infer type for closure parameter '\(param.name)'"
                        )
                    }
                    pType = candidate.type
                    if candidate.isTake {
                        let needsOwnership = isNonCopyable(pType, ctx: ctx) || isAbstractType(pType, ctx: ctx)
                        if param.isTake {
                            pIsTake = needsOwnership
                        } else if needsOwnership {
                            throw LilaCompileError.closureError(
                                "closure parameter '\(param.name)' must declare 'take' to match 'take \(pType.descriptionName)'; write 'fn (take \(param.name)) = ...'"
                            )
                        } else {
                            pIsTake = false
                        }
                    }
                } else {
                    throw LilaCompileError.closureError(
                        "cannot infer type for closure parameter '\(param.name)'"
                    )
                }
            } else {
                pType = try resolveClosureAnnotationType(param.type, ctx: ctx)
            }
            if pType == .void || ctx.program.env.eraseToRuntimeType(pType) == .void {
                throw LilaCompileError.voidVariable(param.name)
            }
            try forbidComptimeOnlyTypeAtRuntime(pType, contextDesc: "closure parameter '\(param.name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
            try validatePointerType(pType, position: .param(callable: nameHint ?? "closure", name: param.name), isTake: pIsTake, isMutable: param.isMutable, ctx: ctx)
            try ensureTypeReady(pType, ctx: &ctx)
            resolvedParams.append(LilaParam(name: param.name, type: pType, isTake: pIsTake, isComptime: param.isComptime, isMutable: param.isMutable))
        }
        return resolvedParams
    }

    private static func resolveClosureReturnType(
        _ returnType: LilaType?,
        isLocalArg: Bool,
        mode: ClosureLoweringMode,
        isSingleExprBody: Bool,
        expectedReturn: LilaType?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> LilaType? {
        if let rawRet = returnType {
            let subRet = try resolveClosureAnnotationType(rawRet, ctx: ctx)
            try forbidComptimeOnlyTypeAtRuntime(subRet, contextDesc: "closure return type", allowComptimeOnly: ctx.callable.isInComptimeContext)
            if subRet != .void {
                try validatePointerType(subRet, position: .returnType(callable: nameHint ?? "closure"), isTake: false, ctx: ctx)
                try ensureTypeReady(subRet, ctx: &ctx)
            }
            return subRet
        }
        if !isLocalArg && !(mode == .unboxed && ctx.unboxedCallableHint != nil) {
            if isSingleExprBody {
                throw LilaCompileError.closureError(
                    "standalone single-expression closure must declare an explicit return type '-> ReturnType'"
                )
            }
            return .void
        }
        if let expR = expectedReturn, expR != .inferred {
            return expR
        }
        return nil
    }

    private static func checkClosureBody(
        annotations: LilaAnnotations,
        mode: ClosureLoweringMode,
        resolvedParams: [LilaParam],
        resolvedExplicitReturnType: LilaType?,
        capturedBindings: [(name: String, type: LilaType)],
        capturedPathMap: [[String]: String],
        capturedVarNames: Set<String>,
        closureAllowedEffects: LilaEffectSet,
        copyCaptureNames: Set<String> = [],
        mutableCaptureNames: Set<String> = [],
        takeableCaptureNames: Set<String> = [],
        selfRecursive: SelfRecursiveClosureInfo?,
        whereDecls: [LilaStmt],
        body: [LilaStmt],
        isLocalArg: Bool,
        nameHint: String?,
        closureFnName: String,
        ctx: inout CheckContext
    ) throws -> ClosureBodyCheckResult {
        var finalEffects: LilaEffectSet = closureAllowedEffects
        var finalReturnType: LilaType = resolvedExplicitReturnType ?? .void
        var loweredBody: [LilaStmt] = []
        var bodyUsedEffects: LilaEffectSet = .pure
        var bodyViolatesPurity: Bool = false
        var mutatedCaptureNames: Set<String> = []
        var consumedCaptureNames: Set<String> = []

        try ctx.withSavedState { bodyCtx in
            bodyCtx.resetStatementWhereState()

            let inheritedAdaptsScope = bodyCtx.callable.isAdaptsScope
            let inheritedAdaptsBase = bodyCtx.callable.adaptsBaseEffects
            let inheritedCollectorActive = bodyCtx.callable.adaptsCollector != nil
            let closureAdaptsCollector: LilaAdaptsEffectCollector?
            if inheritedAdaptsScope && !annotations.hasExplicitEffectAnnotation && inheritedCollectorActive {
                closureAdaptsCollector = LilaAdaptsEffectCollector(baseEffects: inheritedAdaptsBase)
            } else {
                closureAdaptsCollector = nil
            }
            if inheritedAdaptsScope {
                if annotations.hasExplicitEffectAnnotation && inheritedCollectorActive {
                    // Explicit closure annotation is a hard contract: enforce concrete
                    // adapting callee effects against it at monomorphization.
                    bodyCtx.callable.isAdaptsScope = false
                    bodyCtx.callable.adaptsCollector = nil
                } else {
                    bodyCtx.callable.isAdaptsScope = true
                    bodyCtx.callable.adaptsBaseEffects = inheritedAdaptsBase
                    bodyCtx.callable.adaptsCollector = closureAdaptsCollector
                }
            }

            let hadLocalSelf = (bodyCtx.callable.selfMode == .initializing || bodyCtx.callable.selfMode == .deinitializing || bodyCtx.callable.enclosingLocalSelfContext)
            bodyCtx.flow.resetForCallable()
            bodyCtx.callable.key = nil
            bodyCtx.callable.syncObjectName = nil
            bodyCtx.callable.isInsideSyncContext = false
            bodyCtx.callable.selfMode = nil
            bodyCtx.callable.enclosingLocalSelfContext = hadLocalSelf
            bodyCtx.callable.isInStructDeinit = false
            bodyCtx.lastExprProvenance = .empty
            bodyCtx.callable.lifetime = nil
            bodyCtx.isCheckingLocalClosureArg = false
            bodyCtx.unboxedCallableHint = nil
            bodyCtx.selfRecursiveClosure = selfRecursive
            bodyCtx.isCheckingUnannotatedUnboxedClosureBody = (mode == .unboxed && !annotations.hasExplicitEffectAnnotation)
            bodyCtx.isCheckingUnboxedClosureBody = (mode == .unboxed)
            bodyCtx.readOnlyConditionContext = nil
            bodyCtx.closureCapturedVarNames = capturedVarNames
            bodyCtx.closureCopyCaptureNames = copyCaptureNames
            bodyCtx.closureMutableCaptureNames = mutableCaptureNames
            bodyCtx.closureTakeableCaptureNames = takeableCaptureNames
            bodyCtx.closureMutatedCaptureNames = []
            bodyCtx.closureConsumedCaptureNames = []
            bodyCtx.closureCapturedPaths = capturedPathMap
            bodyCtx.closureInferredImpure = false
            bodyCtx.callable.allowedEffects = (closureAdaptsCollector != nil) ? .all : closureAllowedEffects
            bodyCtx.callable.usedEffects = .pure
            bodyCtx.callable.invokedEffectAgnosticRequirement = false
            bodyCtx.callable.violatesPurity = paramsHavePurityViolation(resolvedParams, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
            try validatePureSignature(params: resolvedParams, context: nameHint ?? closureFnName, isPure: closureAllowedEffects.isPure, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
            bodyCtx.callable.returnType = resolvedExplicitReturnType ?? .inferred
            bodyCtx.closureInferredReturnTypes = (resolvedExplicitReturnType == nil) ? [] : nil

            var preWhereStmts: [LilaStmt] = []
            var pushedWhereScope = false
            defer {
                if pushedWhereScope {
                    let wScopeIdx = bodyCtx.program.env.scopes.count - 1
                    _ = bodyCtx.program.emittedMonoDeclsByDepth.removeValue(forKey: wScopeIdx)
                    bodyCtx.popScope()
                }
            }
            if !whereDecls.isEmpty {
                bodyCtx.program.env.pushScope()
                pushedWhereScope = true
                let wScopeIdx = bodyCtx.program.env.scopes.count - 1
                bodyCtx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: wScopeIdx,
                    enclosingDisplayName: nameHint ?? closureFnName
                )
                bodyCtx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: nameHint ?? closureFnName,
                    enclosingAllowedEffects: closureAllowedEffects
                )
                preWhereStmts = try checkStatementListWithDeclarations(
                    whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &bodyCtx
                )
            }

            bodyCtx.program.env.pushScope()
            defer { bodyCtx.popScope() }
            let bodyScopeIdx = bodyCtx.program.env.scopes.count - 1
            bodyCtx.callable.scopeDepth = bodyScopeIdx
            bodyCtx.callable.paramNames = Set(resolvedParams.map(\.name))
            bodyCtx.callable.params = resolvedParams
            bodyCtx.callable.paramScopeDepth = bodyScopeIdx

            // Bind captures first (params shadow or conflict already checked)
            for capBinding in capturedBindings {
                let isLocal = capBinding.type.pointerKind?.isLocal ?? containsLocalType(capBinding.type, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
                let isLinkCap = containsLinkPtr(capBinding.type, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams) != nil
                let isMutCap = mode == .unboxed && mutableCaptureNames.contains(capBinding.name)
                bodyCtx.program.env.scopes[bodyScopeIdx].variables[capBinding.name] = CheckedVarBinding(
                    type: capBinding.type,
                    isMutable: isMutCap,
                    containsLocalAccess: isLocal,
                    derivedThroughLink: isLinkCap
                )
                let suppressUnused = capBinding.name.hasPrefix("__cap_")
                bodyCtx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: capBinding.name,
                    callable: nameHint ?? closureFnName,
                    type: capBinding.type,
                    level: suppressUnused ? .easy : bodyCtx.callable.strictness,
                    allowedWarnings: bodyCtx.callable.allowedWarnings
                )
            }

            // Bind closure parameters
            for param in resolvedParams {
                let isLocal = param.type.pointerKind?.isLocal ?? containsLocalType(param.type, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
                bodyCtx.program.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                    for: param,
                    containsLocalAccess: isLocal
                )
                bodyCtx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: param.name,
                    callable: nameHint ?? closureFnName,
                    type: param.type,
                    level: bodyCtx.callable.strictness,
                    allowedWarnings: bodyCtx.callable.allowedWarnings
                )
            }

            let pendingDeinitStart = bodyCtx.program.pendingLocalDeinitChecks.count
            let checkedBody = try checkStatementList(body, ctx: &bodyCtx)
            try drainPendingLocalDeinitChecks(from: pendingDeinitStart, ctx: &bodyCtx)
            loweredBody = preWhereStmts + checkedBody

            if let explicitRet = resolvedExplicitReturnType {
                finalReturnType = explicitRet
            } else if let collectedRets = bodyCtx.closureInferredReturnTypes {
                if collectedRets.isEmpty {
                    finalReturnType = .void
                } else if let commonFn = commonErasedFunctionType(for: collectedRets, ctx: bodyCtx) {
                    finalReturnType = commonFn
                    let rewritten = rewriteUnifiedCallableReturns(checkedBody, env: bodyCtx.program.env)
                    loweredBody = preWhereStmts + rewritten
                } else {
                    let firstRet = collectedRets[0]
                    for r in collectedRets.dropFirst() {
                        guard isTypeAssignable(r, to: firstRet) else {
                            throw LilaCompileError.typeMismatch(
                                expected: firstRet.descriptionName,
                                actual: r.descriptionName
                            )
                        }
                    }
                    finalReturnType = firstRet
                }
            }
            if finalReturnType != .void {
                if containsLocalType(finalReturnType, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("closure cannot return local view '\(finalReturnType.descriptionName)'"
                    )
                }
            }
            try enforceDefiniteReturn(body: checkedBody, returnType: finalReturnType, callableName: nameHint ?? "<closure>")

            bodyUsedEffects = bodyCtx.callable.usedEffects
            bodyViolatesPurity = bodyCtx.callable.violatesPurity
            mutatedCaptureNames = bodyCtx.closureMutatedCaptureNames
            consumedCaptureNames = bodyCtx.closureConsumedCaptureNames
            if let explicitEffects = annotations.sideEffects {
                finalEffects = explicitEffects
            } else if let collector = closureAdaptsCollector {
                bodyUsedEffects.formUnion(collector.collectedEffects)
                if !bodyUsedEffects.hasAmbientEffects {
                    if collector.collectedEffects.isPure
                        && !collector.pureDeinitFailed
                        && !bodyCtx.callable.violatesPurity
                        && !bodyCtx.closureInferredImpure {
                        finalEffects = .pure
                    } else {
                        finalEffects = .contained
                    }
                } else {
                    finalEffects = LilaEffectSet.normalizedAmbient(bodyUsedEffects)
                }
            } else if mode == .unboxed || isLocalArg {
                if !bodyCtx.callable.violatesPurity && !bodyCtx.callable.usedEffects.hasAmbientEffects && !bodyCtx.closureInferredImpure {
                    finalEffects = .pure
                } else if !bodyCtx.callable.usedEffects.hasAmbientEffects {
                    finalEffects = .contained
                } else {
                    finalEffects = LilaEffectSet.normalizedAmbient(bodyCtx.callable.usedEffects)
                }
            } else {
                finalEffects = .unannotatedDefault
            }
        }
        return ClosureBodyCheckResult(
            loweredBody: loweredBody,
            returnType: finalReturnType,
            effects: finalEffects,
            usedEffects: bodyUsedEffects,
            violatesPurity: bodyViolatesPurity,
            mutatedCaptureNames: mutatedCaptureNames,
            consumedCaptureNames: consumedCaptureNames
        )
    }

    private static func validateClosureAnnotations(
        _ annotations: LilaAnnotations,
        isUnboxed: Bool
    ) throws {
        if annotations.adaptsEffects {
            throw LilaCompileError.invalidAnnotation(
                "'Adapts' is not allowed on closure literals"
            )
        }
        if let badAnnotation = annotations.rawNames.first(where: { $0 != "effects" }) {
            throw LilaCompileError.closureError(
                "unsupported annotation '@\(badAnnotation)' on closure; only '@effects(...)' is supported on concrete closure literals"
            )
        }
    }

    private static func synthesizeUnboxedClosureStruct(
        structName: String,
        callFnName: String,
        selfParamName: String,
        annotations: LilaAnnotations,
        captureState: ClosureCaptureState,
        resolvedParams: [LilaParam],
        bodyResult: ClosureBodyCheckResult,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        let takesSelf = !captureState.loweredCaptures.isEmpty
        let isLocalStruct = captureState.capturesLocalPtr
            || captureState.capturesLinkSelf
            || captureState.capturedBindings.contains {
                containsLocalType($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            }

        var inferredTier: CallableTier
        if !bodyResult.consumedCaptureNames.isEmpty {
            inferredTier = .once
        } else if captureState.capturesMutBorrow
            || captureState.capturesMutVarOwned
            || !bodyResult.mutatedCaptureNames.isEmpty {
            inferredTier = .mut
        } else {
            inferredTier = .call
        }
        let capturesContainSync = captureState.capturedBindings.contains {
            containsSyncPtr($0.type, ctx: ctx) != nil
        }
        if capturesContainSync {
            if inferredTier == .mut {
                throw LilaCompileError.closureError(
                    "unboxed closure capturing a sync-bearing value cannot be mutable ('CallableMut'); containsSync closures cannot be mutably borrowed"
                )
            }
            let capturesAreCopyable = captureState.capturedBindings.allSatisfy {
                satisfiesCopyable(
                    $0.type,
                    env: ctx.program.env,
                    activeTypeParams: ctx.callable.activeTypeParams,
                    localTypeParams: ctx.callable.localTypeParams
                )
            }
            if inferredTier == .call && !capturesAreCopyable {
                inferredTier = .once
            }
        }

        let finalEffects: LilaEffectSet
        if annotations.hasExplicitEffectAnnotation {
            finalEffects = bodyResult.effects
        } else if inferredTier != .call && bodyResult.effects.isPure {
            finalEffects = .contained
        } else {
            finalEffects = bodyResult.effects
        }

        let captureFieldMutabilities: [Bool] = captureState.capturedBindings.map { binding in
            captureState.mutVarOwnedNames.contains(binding.name)
                || captureState.capturesMutBorrow && captureState.mutableCaptureNames.contains(binding.name) && !captureState.takeableCaptureNames.contains(binding.name)
                || bodyResult.mutatedCaptureNames.contains(binding.name)
        }

        let semanticFields = captureState.capturedBindings.map { LilaStructField(name: $0.name, type: $0.type) }
        let erasedFields = captureState.capturedBindings.map {
            LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type))
        }
        let fnParams = resolvedParams.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) }
        let callableInfo = CheckedUnboxedCallableInfo(
            kind: .closure,
            tier: inferredTier,
            callTargetCanonicalName: callFnName,
            takesSelf: takesSelf,
            params: fnParams,
            returnType: bodyResult.returnType,
            effects: finalEffects,
            annotations: annotations,
            captureFieldMutabilities: captureFieldMutabilities
        )
        let structDef = CheckedStructDef(
            isLocal: isLocalStruct,
            name: structName,
            typeParams: [],
            conformances: [],
            fields: semanticFields,
            deinitBody: nil,
            deinitEffects: .pure,
            definingScopeDepth: 0,
            callableInfo: callableInfo
        )
        ctx.program.env.instantiatedStructs[structName] = structDef

        let loweredStructDecl: LilaStmt = .structDecl(
            visibility: .private,
            isLocal: isLocalStruct,
            name: structName,
            typeParams: [],
            conformances: [],
            fields: erasedFields,
            deinitBody: nil
        )
        if ctx.callable.activeTypeParams.isEmpty {
            ctx.program.loweredTypeDeclsByCanonical[structName] = loweredStructDecl
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredStructDecl)
        }

        var rewrittenBody = bodyResult.loweredBody
        if takesSelf && inferredTier != .once {
            var rewriter = ClosureSelfRewriter(
                selfParamName: selfParamName,
                capturedNames: captureState.capturedVarNames
            )
            rewrittenBody = try rewriter.rewriteStmts(bodyResult.loweredBody)
        }

        let structType = LilaType.custom(structName)
        var callParams: [LilaParam] = []
        if takesSelf {
            switch inferredTier {
            case .call:
                callParams.append(LilaParam(name: selfParamName, type: structType))
            case .mut:
                callParams.append(LilaParam(name: selfParamName, type: .pointer(.local(isMutable: true), structType)))
            case .once:
                callParams.append(LilaParam(name: selfParamName, type: structType, isTake: true))
            }
        }
        callParams.append(contentsOf: resolvedParams)
        let erasedCallParams = callParams.map {
            LilaParam(
                name: $0.name,
                type: ctx.program.env.eraseToRuntimeType($0.type),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable
            )
        }
        let erasedReturn = ctx.program.env.eraseToRuntimeType(bodyResult.returnType)
        let callAnnotations = LilaAnnotations(sideEffects: finalEffects)
        let callSig = CheckedFunctionSig(
            annotations: callAnnotations,
            isComptime: false,
            canonicalName: callFnName,
            callGraphID: callFnName,
            typeParams: [],
            params: callParams,
            returnType: bodyResult.returnType,
            isSingleExprBody: false,
            definingScopeDepth: 0
        )
        ctx.program.env.instantiatedFunctions[callFnName] = callSig
        let loweredFuncDecl: LilaStmt = .funcDecl(
            visibility: .private,
            annotations: callAnnotations,
            isComptime: false,
            name: callFnName,
            typeParams: [],
            params: erasedCallParams,
            returnType: erasedReturn,
            isSingleExprBody: false,
            body: rewrittenBody,
            whereDecls: []
        )
        if ctx.callable.activeTypeParams.isEmpty {
            ctx.program.loweredFuncDeclsByCanonical[callFnName] = loweredFuncDecl
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredFuncDecl)
        }

        let ctorArgs = captureState.loweredCaptures.map { LilaCallArg(expr: $0.initExpr) }
        ctx.lastExprProvenance = captureState.accumulatedProvenance
        if captureState.capturesLinkSelf {
            let selfRoot = ProvenanceRoot(path: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), mode: .read)
            ctx.lastExprProvenance = TwoComponentProvenance.union([ctx.lastExprProvenance, TwoComponentProvenance(inherited: [selfRoot])])
            ctx.lastExprDerivedThroughLink = true
        } else {
            ctx.lastExprDerivedThroughLink = false
        }
        return (.call(name: structName, args: ctorArgs), structType)
    }

    static func checkClosureExpr(
        annotations: LilaAnnotations,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        isLocalArg: Bool,
        expectedType: LilaType?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        let expFn: (params: [LilaFunctionParam], ret: LilaType, effects: LilaEffectSet)?
        let mode: ClosureLoweringMode
        if let exp = expectedType {
            if case .pointer(.single(isMutable: false), .erasedClosure(let p, let r, let e)) = exp {
                expFn = (p, r, e)
                mode = .erasedSingle
            } else if case .pointer(.local(isMutable: false), .erasedClosure(let p, let r, let e)) = exp {
                expFn = (p, r, e)
                mode = .erasedView
            } else if case .function(let p, let r, let e) = exp {
                expFn = (p, r, e)
                mode = .plainFunction
            } else if case .pointer(_, .function(let p, let r, let e)) = exp {
                expFn = (p, r, e)
                mode = .plainFunction
            } else {
                expFn = nil
                mode = .unboxed
            }
        } else {
            expFn = nil
            mode = .unboxed
        }

        if mode == .plainFunction && !captures.isEmpty {
            throw LilaCompileError.closureError(
                "capturing closure cannot be converted to plain function pointer '\(expectedType?.descriptionName ?? "(...) -> R")'; use a generic 'Callable'/'CallableMut'/'CallableOnce' bound (zero allocation) or explicit 'single const ptr (...)' / 'view (...)'"
            )
        }

        try validateClosureAnnotations(annotations, isUnboxed: mode == .unboxed)
        ctx.program.strictness.checkRedundantSideEffects(
            annotations: annotations,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings.union(annotations.allowedWarnings)
        )

        let closureAllowedEffects: LilaEffectSet = annotations.sideEffects ?? .unannotatedDefault
        let unboxedHint = (mode == .unboxed) ? ctx.unboxedCallableHint : nil

        let resolvedParams = try resolveClosureParams(
            params,
            isLocalArg: isLocalArg,
            mode: mode,
            expectedFunction: expFn,
            unboxedHint: unboxedHint,
            nameHint: nameHint,
            ctx: &ctx
        )
        let resolvedExplicitReturnType = try resolveClosureReturnType(
            returnType,
            isLocalArg: isLocalArg,
            mode: mode,
            isSingleExprBody: isSingleExprBody,
            expectedReturn: expFn?.ret ?? unboxedHint?.returnType,
            nameHint: nameHint,
            ctx: &ctx
        )

        // Evaluate and validate captures in caller scope BEFORE entering closure scope
        var captureState = ClosureCaptureState()
        let paramNameSet = Set(resolvedParams.map(\.name))
        for cap in captures {
            switch cap {
            case .moveVar(let varName):
                switch mode {
                case .plainFunction, .erasedSingle, .erasedView:
                    try handleMoveVarCapture(
                        varName: varName,
                        paramNameSet: paramNameSet,
                        mode: mode,
                        ctx: &ctx,
                        state: &captureState
                    )
                case .unboxed:
                    try handleUnboxedMoveVarCapture(
                        varName: varName,
                        paramNameSet: paramNameSet,
                        ctx: &ctx,
                        state: &captureState
                    )
                }
            case .aliasExpr(let alias, let initExpr, let isMutable):
                if !isMutable, case .variable(let vn) = initExpr {
                    try handleAliasPathCapture(
                        alias: alias,
                        segs: [vn],
                        paramNameSet: paramNameSet,
                        isLocalArg: isLocalArg,
                        mode: mode,
                        ctx: &ctx,
                        state: &captureState
                    )
                } else {
                    try handleAliasExprCapture(
                        alias: alias,
                        initExpr: initExpr,
                        isMutable: isMutable,
                        paramNameSet: paramNameSet,
                        isLocalArg: isLocalArg,
                        mode: mode,
                        ctx: &ctx,
                        state: &captureState
                    )
                }
            case .mutVarCopy(let varName):
                try handleMutVarCopyCapture(
                    varName: varName,
                    paramNameSet: paramNameSet,
                    isLocalArg: isLocalArg,
                    mode: mode,
                    ctx: &ctx,
                    state: &captureState
                )
            case .mutBorrowPath(let segs):
                try handleMutBorrowPathCapture(
                    segs: segs,
                    paramNameSet: paramNameSet,
                    isLocalArg: isLocalArg,
                    mode: mode,
                    ctx: &ctx,
                    state: &captureState
                )
            case .copyPath(let segs):
                try handleCopyPathCapture(
                    segs: segs,
                    paramNameSet: paramNameSet,
                    isLocalArg: isLocalArg,
                    mode: mode,
                    ctx: &ctx,
                    state: &captureState
                )
            }
        }

        if mode.isErased && captureState.capturesLocalPtr && captureState.capturesSinglePtr {
            throw LilaCompileError.closureError(
                "local closures ('view (...) -> R') require 'Copyable & NoDeinit' captures and cannot combine a local/link capture with 'take'"
            )
        }
        if mode == .erasedSingle, let expFn {
            try validateErasedBoxDeinitCeiling(
                fieldTypes: captureState.capturedBindings.map(\.type),
                boxEffects: expFn.effects,
                boxDesc: expectedType?.descriptionName ?? "single const ptr (...) -> R",
                ctx: ctx
            )
        }

        let closureFnName: String
        let unboxedStructName: String?
        let selfParamName = "__closure_self"
        let selfRecursiveInfo: SelfRecursiveClosureInfo?
        switch mode {
        case .plainFunction, .erasedSingle, .erasedView:
            closureFnName = ctx.freshSyntheticName(for: "__closure")
            unboxedStructName = nil
            selfRecursiveInfo = nil
        case .unboxed:
            let sName = ctx.freshSyntheticName(for: "__LilaClosure")
            unboxedStructName = sName
            closureFnName = "\(sName).__call"
            if let nameHint, let explicitRet = resolvedExplicitReturnType {
                selfRecursiveInfo = SelfRecursiveClosureInfo(
                    name: nameHint,
                    structName: sName,
                    callTargetCanonicalName: closureFnName,
                    takesSelf: !captureState.loweredCaptures.isEmpty,
                    selfParamName: selfParamName,
                    params: resolvedParams,
                    returnType: explicitRet
                )
            } else {
                selfRecursiveInfo = nil
            }
        }

        // Type-check closure body in isolated state
        let bodyResult = try ctx.withAllowedWarnings(annotations.allowedWarnings) { ctx in
            try checkClosureBody(
                annotations: annotations,
                mode: mode,
                resolvedParams: resolvedParams,
                resolvedExplicitReturnType: resolvedExplicitReturnType,
                capturedBindings: captureState.capturedBindings,
                capturedPathMap: captureState.capturedPathMap,
                capturedVarNames: captureState.capturedVarNames,
                closureAllowedEffects: closureAllowedEffects,
                copyCaptureNames: captureState.copyCaptureNames,
                mutableCaptureNames: captureState.mutableCaptureNames,
                takeableCaptureNames: captureState.takeableCaptureNames,
                selfRecursive: selfRecursiveInfo,
                whereDecls: whereDecls,
                body: body,
                isLocalArg: isLocalArg,
                nameHint: nameHint,
                closureFnName: closureFnName,
                ctx: &ctx
            )
        }

        if mode == .unboxed && annotations.hasExplicitEffectAnnotation {
            ctx.program.strictness.checkBroadUmbrellaWarning(
                name: nameHint ?? "<closure>",
                annotations: annotations,
                usedEffects: bodyResult.usedEffects,
                violatesPurity: bodyResult.violatesPurity,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings.union(annotations.allowedWarnings)
            )
        }

        switch mode {
        case .plainFunction, .erasedSingle, .erasedView:
            let explicitKind: LilaPointerKind?
            switch mode {
            case .plainFunction: explicitKind = nil
            case .erasedSingle: explicitKind = .single(isMutable: false)
            case .erasedView: explicitKind = .local(isMutable: false)
            case .unboxed: explicitKind = nil
            }
            let builtClosure = ClosureLifter.buildLoweredClosure(
                name: closureFnName,
                effects: bodyResult.effects,
                captures: captureState.loweredCaptures,
                params: resolvedParams,
                returnType: bodyResult.returnType,
                body: bodyResult.loweredBody,
                capturesLocalPtr: captureState.capturesLocalPtr,
                capturesSinglePtr: captureState.capturesSinglePtr,
                explicitPointerKind: explicitKind,
                env: ctx.program.env
            )
            if captureState.capturesLinkSelf {
                let selfRoot = ProvenanceRoot(path: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), mode: .read)
                ctx.lastExprProvenance = TwoComponentProvenance(inherited: [selfRoot])
                ctx.lastExprDerivedThroughLink = true
            }
            return builtClosure
        case .unboxed:
            guard let structName = unboxedStructName else {
                throw LilaCompileError.invalidControlFlow("missing synthesized unboxed closure struct name")
            }
            return try synthesizeUnboxedClosureStruct(
                structName: structName,
                callFnName: closureFnName,
                selfParamName: selfParamName,
                annotations: annotations,
                captureState: captureState,
                resolvedParams: resolvedParams,
                bodyResult: bodyResult,
                ctx: &ctx
            )
        }
    }

    static func checkClosureDeclStmt(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.program.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if ctx.program.env.scopes[scopeIdx].variables[name] != nil || ctx.program.env.scopes[scopeIdx].functions[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }

        let (loweredClosure, closureType) = try checkClosureExpr(
            annotations: annotations,
            captures: captures,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls,
            isLocalArg: false,
            expectedType: nil,
            nameHint: name,
            ctx: &ctx
        )
        let closureProv = ctx.lastExprProvenance
        let closureLink = ctx.lastExprDerivedThroughLink
        return try ClosureLifter.lowerClosureDeclBinding(
            name: name,
            loweredClosure: loweredClosure,
            closureType: closureType,
            provenance: closureProv,
            derivedThroughLink: closureLink,
            ctx: &ctx
        )
    }

    static func resolvePendingStmtWhereDecl(
        name: String,
        expectedType: LilaType?,
        isLocalArg: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard var pending = ctx.pendingStatementWhereDecls[name] else {
            throw LilaCompileError.undefinedVariable(name)
        }
        if let resolvedType = pending.resolvedType {
            guard let (_, depth) = ctx.program.env.lookupVariableWithDepth(pending.mangledName) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            let varKey = VarKey(scopeDepth: depth, name: pending.mangledName)
            if ctx.flow.movedVariables.contains(varKey) {
                throw LilaCompileError.pointerError("use of moved closure '\(name)' after 'take'"
                )
            }
            if resolvedType.pointerKind?.isLocal == true && !isLocalArg {
                throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
                )
            }
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: pending.mangledName)
            return (.variable(pending.mangledName), resolvedType, nil)
        }

        let loweredExpr: LilaExpr
        let resolvedType: LilaType

        switch pending.decl {
        case .closureDecl(let annotations, let declName, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            for cap in captures {
                if case .moveVar(let movedVar) = cap {
                    ctx.pendingWhereMovedVars.remove(movedVar)
                }
            }
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: {
                    if isLocalArg { return expectedType }
                    if let exp = expectedType, (exp.pointeeType ?? exp).functionSignature != nil { return exp }
                    return nil
                }(),
                nameHint: declName,
                ctx: &ctx
            )

        case .funcDecl(_, let annotations, _, let declName, _, let params, let returnType, let isSingleExpr, let body, let whereDecls):
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: [],
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExpr,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: {
                    if isLocalArg { return expectedType }
                    if let exp = expectedType, (exp.pointeeType ?? exp).functionSignature != nil { return exp }
                    return nil
                }(),
                nameHint: declName,
                ctx: &ctx
            )

        default:
            throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
        }

        let isUnboxed = unboxedCallableInfo(for: resolvedType, env: ctx.program.env) != nil
        if !isUnboxed && resolvedType.pointerKind?.isLocal == true && !isLocalArg {
            throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
            )
        }

        let scopeIdx = ctx.program.env.scopes.count - 1
        let prov = ctx.lastExprProvenance
        let derivedThroughLink = ctx.lastExprDerivedThroughLink
        let isLocal = containsLocalType(resolvedType, ctx: ctx) || !prov.isEmpty
        ctx.program.env.scopes[scopeIdx].variables[pending.mangledName] = CheckedVarBinding(
            type: resolvedType,
            isMutable: false,
            localProvenance: prov,
            containsLocalAccess: isLocal,
            derivedThroughLink: derivedThroughLink
        )
        if !prov.isEmpty {
            BorrowLockValidator.recordLock(
                ownerScopeDepth: scopeIdx,
                ownerVarName: pending.mangledName,
                provenance: prov,
                ctx: &ctx
            )
        }
        ctx.program.strictness.registerLocal(
            scopeDepth: scopeIdx,
            name: pending.mangledName,
            isMutable: false,
            isEntryGlobal: (scopeIdx == 0),
            type: resolvedType,
            level: ctx.callable.strictness,
            trackUnexaminedResult: false,
            allowedWarnings: ctx.callable.allowedWarnings
        )
        ctx.program.strictness.markVariableRead(scopeDepth: scopeIdx, name: pending.mangledName)

        let erasedType = ctx.program.env.eraseToRuntimeType(resolvedType)
        let declStmt = LilaStmt.letDecl(name: pending.mangledName, type: erasedType, value: loweredExpr)
        ctx.emittedStatementWhereStmts.append(declStmt)

        pending.resolvedType = resolvedType
        ctx.pendingStatementWhereDecls[name] = pending

        return (.variable(pending.mangledName), resolvedType, nil)
    }

    private static func registerDeferredWhereClosure(
        decl: LilaStmt,
        name: String,
        ctx: inout CheckContext,
        deferredNames: inout [String]
    ) {
        let mangled = ctx.freshSyntheticName(for: "__stmt_closure_\(name)")
        ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
            mangledName: mangled,
            decl: decl
        )
        deferredNames.append(name)
    }

    private static func checkEagerWhereFuncs(
        _ eagerFuncs: [EagerWhereFunc],
        scopeIdx: Int,
        savedFunctions: inout [String: CheckedFunctionSig?],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        guard !eagerFuncs.isEmpty else { return [] }
        let savedGuard = ctx.whereCaptureGuard
        let savedWhereCtx = ctx.whereCheckContext
        ctx.whereCaptureGuard = WhereCaptureGuard(
            minAllowedScopeDepth: scopeIdx + 1,
            enclosingDisplayName: "<statement where>"
        )
        ctx.whereCheckContext = WhereCheckContext(
            enclosingDisplayName: "<statement where>",
            enclosingAllowedEffects: ctx.callable.allowedEffects
        )
        defer {
            ctx.whereCaptureGuard = savedGuard
            ctx.whereCheckContext = savedWhereCtx
        }

        var preResolvedEager: [(vis: LilaVisibility, localName: String, sig: CheckedFunctionSig, body: [LilaStmt], nestedWhere: [LilaStmt])] = []
        for fn in eagerFuncs {
            let canonical = ctx.freshSyntheticName(for: "__stmt_where_\(fn.name)")
            let resolvedParams: [LilaParam] = try fn.params.map { p in
                let t = try resolveClosureAnnotationType(p.type, ctx: ctx)
                try validatePointerType(t, position: .param(callable: fn.name, name: p.name), isTake: p.isTake, ctx: ctx)
                try ensureTypeReady(t, ctx: &ctx)
                return LilaParam(name: p.name, type: t, isTake: p.isTake, isComptime: p.isComptime)
            }
            let resolvedRet = try resolveClosureAnnotationType(fn.returnType, ctx: ctx)
            if resolvedRet != .void {
                try validatePointerType(resolvedRet, position: .returnType(callable: fn.name), isTake: false, ctx: ctx)
                try ensureTypeReady(resolvedRet, ctx: &ctx)
            }
            let sig = CheckedFunctionSig(
                annotations: fn.annotations,
                isComptime: false,
                canonicalName: canonical,
                callGraphID: canonical,
                typeParams: [],
                params: resolvedParams,
                returnType: resolvedRet,
                isSingleExprBody: fn.isSingleExprBody,
                definingScopeDepth: scopeIdx
            )
            savedFunctions[fn.name] = ctx.program.env.scopes[scopeIdx].functions[fn.name]
            ctx.program.env.scopes[scopeIdx].functions[fn.name] = sig
            preResolvedEager.append((vis: fn.visibility, localName: fn.name, sig: sig, body: fn.body, nestedWhere: fn.nestedWhere))
        }

        var eagerLoweredDecls: [LilaStmt] = []
        for item in preResolvedEager {
            let sig = item.sig
            if let loweredFn = try checkStatement(
                .funcDecl(
                    visibility: item.vis,
                    annotations: sig.annotations,
                    isComptime: sig.isComptime,
                    name: item.localName,
                    typeParams: [],
                    params: sig.params,
                    returnType: sig.returnType,
                    isSingleExprBody: sig.isSingleExprBody,
                    body: item.body,
                    whereDecls: item.nestedWhere
                ),
                ctx: &ctx
            ) {
                if ctx.callable.activeTypeParams.isEmpty {
                    ctx.program.env.instantiatedFunctions[sig.canonicalName] = sig
                    ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredFn)
                } else {
                    eagerLoweredDecls.append(loweredFn)
                }
            }
        }
        return eagerLoweredDecls
    }

    static func checkStmtWithWhere(
        _ innerStmt: LilaStmt,
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let savedPending = ctx.pendingStatementWhereDecls
        let savedMoved = ctx.pendingWhereMovedVars
        defer {
            ctx.pendingStatementWhereDecls = savedPending
            ctx.pendingWhereMovedVars = savedMoved
        }

        let scopeIdx = ctx.program.env.scopes.count - 1
        var seenNames: Set<String> = []
        var eagerFuncs: [EagerWhereFunc] = []
        var deferredNames: [String] = []

        for decl in whereDecls {
            switch decl {
            case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let nestedWhere):
                try validateClosureAnnotations(annotations, isUnboxed: false)
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if captures.isEmpty && params.allSatisfy({ $0.type != .inferred }),
                   let explicitRet = returnType, explicitRet != .inferred {
                    eagerFuncs.append(EagerWhereFunc(
                        visibility: .private,
                        annotations: annotations,
                        name: name,
                        params: params,
                        returnType: explicitRet,
                        isSingleExprBody: isSingleExprBody,
                        body: body,
                        nestedWhere: nestedWhere
                    ))
                    continue
                }
                for cap in captures {
                    if case .moveVar(let movedVar) = cap {
                        if !ctx.pendingWhereMovedVars.insert(movedVar).inserted {
                            throw LilaCompileError.pointerError("use of moved variable '\(movedVar)' after 'take'"
                            )
                        }
                    }
                }
                registerDeferredWhereClosure(decl: decl, name: name, ctx: &ctx, deferredNames: &deferredNames)

            case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let isSingleExprBody, let body, let nestedWhere):
                if isComptime {
                    throw LilaCompileError.closureError("statement-level 'where' does not support 'comptime fn'")
                }
                if !typeParams.isEmpty {
                    throw LilaCompileError.closureError("statement-level 'where' functions cannot declare generic type parameters in v1")
                }
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if params.allSatisfy({ $0.type != .inferred }) && returnType != .inferred {
                    eagerFuncs.append(EagerWhereFunc(
                        visibility: vis,
                        annotations: annotations,
                        name: name,
                        params: params,
                        returnType: returnType,
                        isSingleExprBody: isSingleExprBody,
                        body: body,
                        nestedWhere: nestedWhere
                    ))
                } else {
                    registerDeferredWhereClosure(decl: decl, name: name, ctx: &ctx, deferredNames: &deferredNames)
                }

            default:
                throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
            }
        }

        // Handle eager non-capturing typed helper functions in temporary scope bindings
        var savedFunctions: [String: CheckedFunctionSig?] = [:]
        defer {
            for (fnName, prev) in savedFunctions {
                if let prevFn = prev {
                    ctx.program.env.scopes[scopeIdx].functions[fnName] = prevFn
                } else {
                    ctx.program.env.scopes[scopeIdx].functions.removeValue(forKey: fnName)
                }
            }
        }
        let eagerLoweredDecls = try checkEagerWhereFuncs(
            eagerFuncs,
            scopeIdx: scopeIdx,
            savedFunctions: &savedFunctions,
            ctx: &ctx
        )

        let priorEmitted = ctx.emittedStatementWhereStmts
        ctx.emittedStatementWhereStmts = eagerLoweredDecls
        defer { ctx.emittedStatementWhereStmts = priorEmitted + ctx.emittedStatementWhereStmts }
        let loweredInner = try checkStatement(innerStmt, ctx: &ctx)

        // Ensure any unreferenced pending statement-where closures still get checked and moved
        for name in deferredNames {
            if let pending = ctx.pendingStatementWhereDecls[name], pending.resolvedType == nil {
                _ = try resolvePendingStmtWhereDecl(
                    name: name,
                    expectedType: nil,
                    isLocalArg: false,
                    ctx: &ctx
                )
            }
        }

        return loweredInner
    }
}
