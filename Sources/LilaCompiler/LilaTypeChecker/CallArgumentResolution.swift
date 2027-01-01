// CallArgumentResolution.swift
//
// Shared labeled-argument resolution, declaration-time parameter default
// validation, callee-scoped default evaluation helpers, and generic typespec
// call sanitization for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    struct ResolvedCallArgSlot {
        let paramIndex: Int
        let param: LilaParam
        let arg: LilaCallArg
        /// Index into the caller's original `args` array, or `nil` for omitted defaults.
        let sourceArgIndex: Int?
    }

    struct DefaultArgEvalContext {
        let definingScopeDepth: Int
        let objectType: String?
        let includeObjectWhereOwner: String?
        let isInsideStdlib: Bool
        let isInsideStdThreadsModule: Bool
        let isInsideStdParallelPipeModule: Bool
        let isInsideStdParallelModule: Bool

        static func forFunction(_ sig: CheckedFunctionSig) -> DefaultArgEvalContext {
            let whereOwner: String?
            if let r = sig.canonicalName.range(of: ".where.") {
                whereOwner = String(sig.canonicalName[..<r.lowerBound])
            } else {
                whereOwner = nil
            }
            return DefaultArgEvalContext(
                definingScopeDepth: sig.definingScopeDepth,
                objectType: nil,
                includeObjectWhereOwner: whereOwner,
                isInsideStdlib: false,
                isInsideStdThreadsModule: sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix),
                isInsideStdParallelPipeModule: sig.canonicalName.hasPrefix(LilaStdlibNames.parallelPipePrefix),
                isInsideStdParallelModule: LilaStdlibNames.isDirectStdParallelSymbol(sig.canonicalName)
            )
        }

        static func forObjectMember(
            _ objDef: CheckedObjectDef,
            visibility: LilaVisibility
        ) -> DefaultArgEvalContext {
            DefaultArgEvalContext(
                definingScopeDepth: objDef.definingScopeDepth,
                objectType: objDef.name,
                includeObjectWhereOwner: visibility == .isolated ? objDef.name : nil,
                isInsideStdlib: false,
                isInsideStdThreadsModule: objDef.name.hasPrefix(LilaStdlibNames.threadsPrefix),
                isInsideStdParallelPipeModule: objDef.name.hasPrefix(LilaStdlibNames.parallelPipePrefix),
                isInsideStdParallelModule: LilaStdlibNames.isDirectStdParallelSymbol(objDef.name)
            )
        }

        static func forUnionMember(_ unionDef: CheckedUnionDef) -> DefaultArgEvalContext {
            DefaultArgEvalContext(
                definingScopeDepth: unionDef.definingScopeDepth,
                objectType: unionDef.name,
                includeObjectWhereOwner: nil,
                isInsideStdlib: false,
                isInsideStdThreadsModule: false,
                isInsideStdParallelPipeModule: false,
                isInsideStdParallelModule: false
            )
        }
    }

    /// Resolves positional-then-labeled call arguments against `params`, preserving strict
    /// declaration order, forbidding defaulted parameters passed positionally, and filling
    /// omitted defaulted parameters with `.defaultArg` synthetic entries.
    static func resolveCallArguments(
        args: [LilaCallArg],
        params: [LilaParam],
        callableName: String,
        bypassRulesForTypespec: Bool = false,
        ctx: CheckContext
    ) throws -> [ResolvedCallArgSlot] {
        if bypassRulesForTypespec {
            guard args.count == params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
            }
            return params.enumerated().map { idx, param in
                ResolvedCallArgSlot(paramIndex: idx, param: param, arg: args[idx], sourceArgIndex: idx)
            }
        }

        var matched: [(arg: LilaCallArg, sourceIndex: Int)?] = Array(repeating: nil, count: params.count)
        var seenLabeled = false
        var lastLabel: String? = nil
        var lastMatchedParamIndex = -1
        var nextPositionalIndex = 0
        let hasAnyDefaults = params.contains { $0.defaultValue != nil }

        for (argIdx, arg) in args.enumerated() {
            if let label = arg.label {
                seenLabeled = true
                guard let paramIdx = params.firstIndex(where: { $0.name == label }) else {
                    throw attachCallArgSpan(
                        .unknownArgumentLabel(callable: callableName, label: label),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                if matched[paramIdx] != nil {
                    throw attachCallArgSpan(
                        .duplicateCallArgumentLabel(callable: callableName, label: label),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                if paramIdx < lastMatchedParamIndex {
                    let expectedBefore = params[lastMatchedParamIndex].name
                    throw attachCallArgSpan(
                        .outOfOrderArgumentLabel(label: label, expectedBefore: expectedBefore),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                matched[paramIdx] = (arg: arg, sourceIndex: argIdx)
                lastMatchedParamIndex = paramIdx
                lastLabel = label
            } else {
                if seenLabeled {
                    let expectedParam: String? = (lastMatchedParamIndex + 1 < params.count)
                        ? params[lastMatchedParamIndex + 1].name
                        : nil
                    throw attachCallArgSpan(
                        .positionalArgumentAfterLabeled(
                            previousLabel: lastLabel ?? "",
                            expectedParam: expectedParam
                        ),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                guard nextPositionalIndex < params.count else {
                    throw attachCallArgSpan(
                        .argumentCountMismatch(expected: params.count, actual: args.count),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                if params[nextPositionalIndex].defaultValue != nil {
                    throw attachCallArgSpan(
                        .defaultedParameterPassedPositionally(param: params[nextPositionalIndex].name),
                        argIndex: argIdx,
                        arg: arg,
                        ctx: ctx
                    )
                }
                matched[nextPositionalIndex] = (arg: arg, sourceIndex: argIdx)
                lastMatchedParamIndex = nextPositionalIndex
                nextPositionalIndex += 1
            }
        }

        var slots: [ResolvedCallArgSlot] = []
        slots.reserveCapacity(params.count)
        for (idx, param) in params.enumerated() {
            if let explicit = matched[idx] {
                let clearedArg = LilaCallArg(
                    label: nil,
                    marker: explicit.arg.marker,
                    expr: explicit.arg.expr,
                    origin: explicit.arg.origin
                )
                slots.append(ResolvedCallArgSlot(
                    paramIndex: idx,
                    param: param,
                    arg: clearedArg,
                    sourceArgIndex: explicit.sourceIndex
                ))
            } else if let defaultExpr = param.defaultValue {
                slots.append(ResolvedCallArgSlot(
                    paramIndex: idx,
                    param: param,
                    arg: LilaCallArg(label: nil, marker: .none, expr: defaultExpr, origin: .defaultArg),
                    sourceArgIndex: nil
                ))
            } else {
                if !seenLabeled && !hasAnyDefaults {
                    throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
                }
                throw LilaCompileError.missingRequiredArgument(param: param.name, callable: callableName)
            }
        }
        return slots
    }

    static func attachCallArgSpan(
        _ error: LilaCompileError,
        argIndex: Int,
        arg: LilaCallArg,
        ctx: CheckContext
    ) -> LilaCompileError {
        guard error.span == nil else { return error }
        if var syntaxCtx = ctx.syntaxContext {
            let container = ctx.currentExpression.flatMap { syntaxCtx.resolve(expr: $0, consume: false) }
            if let span = syntaxCtx.callArgumentSpan(index: argIndex, label: arg.label, within: container) {
                return error.withSpan(span)
            }
            if let span = syntaxCtx.resolve(expr: arg.expr, consume: false) {
                return error.withSpan(span)
            }
        }
        return error
    }

    static func validateDefaultParamPosition(
        _ param: LilaParam,
        isTopLevelEntryMain: Bool
    ) throws {
        guard param.defaultValue != nil else { return }
        if isTopLevelEntryMain {
            throw LilaCompileError.disallowedDefaultParameter(context: "fn main", param: param.name)
        }
        if param.isTake && param.isComptime {
            throw LilaCompileError.disallowedDefaultParameter(context: "take comptime parameters", param: param.name)
        }
        if param.isMutable {
            throw LilaCompileError.disallowedDefaultParameter(context: "mut parameters", param: param.name)
        }
        if case .pointer(.local(isMutable: true), _) = param.type {
            throw LilaCompileError.disallowedDefaultParameter(context: "mut parameters", param: param.name)
        }
    }

    static func withCalleeDefaultScope<T>(
        _ defaultContext: DefaultArgEvalContext,
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> T
    ) throws -> T {
        let depth = min(defaultContext.definingScopeDepth, max(0, ctx.program.env.scopes.count - 1))
        let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
        ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
        var pushedWhere = false
        if let owner = defaultContext.includeObjectWhereOwner,
           let ws = ctx.program.env.objectWhereScopes[owner] {
            ctx.program.env.scopes.append(ws)
            pushedWhere = true
        }
        let savedObjType = ctx.callable.objectType
        let savedSelfMode = ctx.callable.selfMode
        let savedStdlib = ctx.callable.isInsideStdlib
        let savedThreads = ctx.callable.isInsideStdThreadsModule
        let savedPipe = ctx.callable.isInsideStdParallelPipeModule
        let savedParallel = ctx.callable.isInsideStdParallelModule
        var savedSyntax = ctx.syntaxContext
        let savedCallSpan = ctx.currentExpression.flatMap { savedSyntax?.resolve(expr: $0, consume: false) }
        ctx.callable.objectType = defaultContext.objectType
        ctx.callable.selfMode = nil
        ctx.callable.isInsideStdlib = defaultContext.isInsideStdlib || savedStdlib
        ctx.callable.isInsideStdThreadsModule = defaultContext.isInsideStdThreadsModule || savedThreads
        ctx.callable.isInsideStdParallelPipeModule = defaultContext.isInsideStdParallelPipeModule || savedPipe
        ctx.callable.isInsideStdParallelModule = defaultContext.isInsideStdParallelModule || savedParallel
        ctx.syntaxContext = nil
        defer {
            if pushedWhere {
                ctx.program.env.popScope()
            }
            ctx.program.env.scopes.append(contentsOf: savedScopes)
            ctx.callable.objectType = savedObjType
            ctx.callable.selfMode = savedSelfMode
            ctx.callable.isInsideStdlib = savedStdlib
            ctx.callable.isInsideStdThreadsModule = savedThreads
            ctx.callable.isInsideStdParallelPipeModule = savedPipe
            ctx.callable.isInsideStdParallelModule = savedParallel
            ctx.syntaxContext = savedSyntax
        }
        do {
            return try body(&ctx)
        } catch let error as LilaCompileError {
            if error.span == nil, let savedCallSpan {
                throw error.withSpan(savedCallSpan)
            }
            throw error
        }
    }

    /// Declaration-time check of all parameter default expressions on a callable.
    /// Validates no param/`self` references, type/pointer transferability, declared effect
    /// bounds, `@lifetime(immortal)` provenance for local/`<local? T>` params, and folds
    /// default-expression effects into the callee's `usedEffects` (for `@strictness`).
    static func checkCallableParamDefaults(
        params: [LilaParam],
        displayName: String,
        allowObjectWhereScope: String? = nil,
        ctx: inout CheckContext
    ) throws {
        guard params.contains(where: { $0.defaultValue != nil }) else { return }
        let allParamNames = Set(params.map(\.name))
        let paramSyntax = ctx.syntaxContext
        var pushedWhere = false
        if let owner = allowObjectWhereScope,
           let ws = ctx.program.env.objectWhereScopes[owner] {
            ctx.program.env.scopes.append(ws)
            pushedWhere = true
        }
        defer {
            if pushedWhere {
                ctx.program.env.popScope()
            }
        }
        for (idx, param) in params.enumerated() {
            guard let defaultExpr = param.defaultValue else { continue }
            let paramSpan = paramSyntax?.parameterSpan(index: idx, name: param.name)
            do {
                try ModuleResolutionContext.validateDefaultExprNoParamOrSelfRefs(
                    defaultExpr,
                    paramName: param.name,
                    allParamNames: allParamNames
                )
                try validateSingleParamDefault(
                    defaultExpr: defaultExpr,
                    param: param,
                    displayName: displayName,
                    ctx: &ctx
                )
            } catch let error as LilaCompileError {
                if error.span == nil, let paramSpan {
                    throw error.withSpan(paramSpan)
                }
                throw error
            }
        }
    }

    private static func paramUsesLocalTypeParam(
        _ type: LilaType,
        localTypeParams: Set<String>
    ) -> Bool {
        if case .custom(let name) = type, localTypeParams.contains(name) {
            return true
        }
        return type.anyChild { paramUsesLocalTypeParam($0, localTypeParams: localTypeParams) }
    }

    private static func validateSingleParamDefault(
        defaultExpr: LilaExpr,
        param: LilaParam,
        displayName: String,
        ctx: inout CheckContext
    ) throws {
        let savedSelfMode = ctx.callable.selfMode
        let savedInitState = ctx.flow.initState
        let savedCondCtx = ctx.readOnlyConditionContext
        let savedUsed = ctx.callable.usedEffects
        let savedViolatesPurity = ctx.callable.violatesPurity
        let savedMoved = ctx.flow.movedVariables
        let savedDefMoved = ctx.flow.definitelyMovedVariables
        let savedEmptied = ctx.flow.definitelyEmptiedCollections
        let savedLocks = ctx.flow.activeBorrowLocks
        let savedPendingDeinit = ctx.program.pendingLocalDeinitChecks.count

        ctx.callable.selfMode = nil
        ctx.flow.initState = nil
        ctx.readOnlyConditionContext = nil
        ctx.callable.usedEffects = .pure
        ctx.callable.violatesPurity = false
        ctx.flow.activeBorrowLocks = []

        defer {
            let defUsed = ctx.callable.usedEffects
            let defViolatesPurity = ctx.callable.violatesPurity
            ctx.callable.selfMode = savedSelfMode
            ctx.flow.initState = savedInitState
            ctx.readOnlyConditionContext = savedCondCtx
            ctx.callable.usedEffects = savedUsed.union(defUsed)
            ctx.callable.violatesPurity = savedViolatesPurity || defViolatesPurity
            ctx.flow.movedVariables = savedMoved
            ctx.flow.definitelyMovedVariables = savedDefMoved
            ctx.flow.definitelyEmptiedCollections = savedEmptied
            ctx.flow.activeBorrowLocks = savedLocks
            if ctx.program.pendingLocalDeinitChecks.count > savedPendingDeinit {
                ctx.program.pendingLocalDeinitChecks.removeSubrange(savedPendingDeinit...)
            }
        }

        let expectedExprType = param.type.pointeeType ?? param.type
        ctx.lastExprProvenance = .empty
        let (checkedExpr, actualType, actualIso) = try checkExprFull(
            defaultExpr,
            expectedType: expectedExprType,
            ctx: &ctx
        )
        let defaultProv = ctx.lastExprProvenance
        let paramArg = LilaCallArg(label: nil, marker: .none, expr: defaultExpr, origin: .defaultArg)
        _ = try checkPointerAwareCallArgumentsWithProvenance(
            [paramArg],
            params: [param],
            preChecked: [(checkedExpr, actualType, actualIso)],
            preCheckedProvenances: [defaultProv],
            calleeEffects: ctx.callable.allowedEffects,
            ctx: &ctx
        )

        let isLocalParam = containsLocalType(param.type, ctx: ctx)
            || paramUsesLocalTypeParam(param.type, localTypeParams: ctx.callable.localTypeParams)
        if isLocalParam {
            if containsMutableLocal(param.type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "default value for local parameter '\(param.name)' of '\(displayName)' cannot have mutable local type '\(param.type.descriptionName)'"
                )
            }
            if case .pointer(.local(isMutable: false), _) = param.type,
               !containsLocalType(actualType, ctx: ctx) {
                guard isImmortalExpr(defaultExpr, ctx: ctx) else {
                    throw LilaCompileError.pointerError(
                        "default value for local parameter '\(param.name)' of '\(displayName)' must carry '@lifetime(immortal)' provenance"
                    )
                }
            } else {
                for root in defaultProv.allRoots {
                    guard root.path.rootScopeDepth != tempRootDepth,
                          isImmortalAccessPath(root.path, ctx: ctx) else {
                        throw LilaCompileError.pointerError(
                            "default value for local parameter '\(param.name)' of '\(displayName)' must carry '@lifetime(immortal)' provenance"
                        )
                    }
                }
            }
        }
    }

    /// Rewrites method calls dispatched against abstract `typespec` requirements in generic
    /// templates so monomorphizations bypass concrete parameter-label and default checks (A2).
    struct TypespecCallSanitizer: LilaASTRewriter {
        let targetCalls: [LilaExpr]

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            let isTarget: Bool
            switch expr {
            case .methodCall, .genericMethodCall:
                isTarget = targetCalls.contains(expr)
            default:
                isTarget = false
            }
            let mapped = try expr.mapChildren(&self)
            if isTarget {
                switch mapped {
                case .methodCall(let target, let method, let args):
                    let sanitized = args.map {
                        LilaCallArg(label: nil, marker: $0.marker, expr: $0.expr, origin: .typespecResolved)
                    }
                    return .methodCall(target: target, method: method, args: sanitized)
                case .genericMethodCall(let target, let method, let typeArgs, let args):
                    let sanitized = args.map {
                        LilaCallArg(label: nil, marker: $0.marker, expr: $0.expr, origin: .typespecResolved)
                    }
                    return .genericMethodCall(target: target, method: method, typeArgs: typeArgs, args: sanitized)
                default:
                    break
                }
            }
            return mapped
        }
    }

    static func sanitizeGenericFunctionTemplate(
        canonicalName: String,
        scopeIdx: Int,
        targetCalls: [LilaExpr],
        ctx: inout CheckContext
    ) throws {
        guard !targetCalls.isEmpty,
              scopeIdx >= 0, scopeIdx < ctx.program.env.scopes.count,
              var sig = ctx.program.env.scopes[scopeIdx].functions[canonicalName] else { return }
        var sanitizer = TypespecCallSanitizer(targetCalls: targetCalls)
        if let rawBody = sig.rawBody {
            sig.rawBody = try sanitizer.rewriteStmts(rawBody)
        }
        if let rawWhere = sig.rawWhereDecls {
            sig.rawWhereDecls = try sanitizer.rewriteStmts(rawWhere)
        }
        ctx.program.env.scopes[scopeIdx].functions[canonicalName] = sig
        if sig.isComptime, ctx.program.env.comptimeFunctions[canonicalName] != nil {
            ctx.program.env.comptimeFunctions[canonicalName] = sig
        }
    }

    static func sanitizeGenericUnionMethodTemplate(
        unionName: String,
        methodName: String,
        targetCalls: [LilaExpr],
        ctx: inout CheckContext
    ) throws {
        guard !targetCalls.isEmpty else { return }
        var sanitizer = TypespecCallSanitizer(targetCalls: targetCalls)
        for i in stride(from: ctx.program.env.scopes.count - 1, through: 0, by: -1) {
            if var uDef = ctx.program.env.scopes[i].unions[unionName],
               let mDef = uDef.methods[methodName] {
                let updated = LilaObjectMethod(
                    annotations: mDef.annotations,
                    visibility: mDef.visibility,
                    receiverKind: mDef.receiverKind,
                    name: mDef.name,
                    params: mDef.params,
                    returnType: mDef.returnType,
                    isSingleExprBody: mDef.isSingleExprBody,
                    body: try sanitizer.rewriteStmts(mDef.body),
                    whereDecls: try sanitizer.rewriteStmts(mDef.whereDecls),
                    docComment: mDef.docComment,
                    isStatic: mDef.isStatic,
                    isStaticConstant: mDef.isStaticConstant,
                    typeParams: mDef.typeParams
                )
                uDef.methods[methodName] = updated
                if let rIdx = uDef.rawMethods.firstIndex(where: { $0.name == methodName }) {
                    uDef.rawMethods[rIdx] = updated
                }
                ctx.program.env.scopes[i].unions[unionName] = uDef
                return
            }
        }
    }

    static func sanitizeGenericObjectInitTemplate(
        objectName: String,
        targetCalls: [LilaExpr],
        ctx: inout CheckContext
    ) throws {
        guard !targetCalls.isEmpty else { return }
        var sanitizer = TypespecCallSanitizer(targetCalls: targetCalls)
        for i in stride(from: ctx.program.env.scopes.count - 1, through: 0, by: -1) {
            if var oDef = ctx.program.env.scopes[i].objects[objectName],
               let initDef = oDef.initializer {
                oDef.initializer = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: initDef.params,
                    body: try sanitizer.rewriteStmts(initDef.body),
                    whereDecls: try sanitizer.rewriteStmts(initDef.whereDecls),
                    docComment: initDef.docComment
                )
                ctx.program.env.scopes[i].objects[objectName] = oDef
                return
            }
        }
    }

    static func sanitizeGenericObjectMethodTemplate(
        objectName: String,
        methodName: String,
        targetCalls: [LilaExpr],
        ctx: inout CheckContext
    ) throws {
        guard !targetCalls.isEmpty else { return }
        var sanitizer = TypespecCallSanitizer(targetCalls: targetCalls)
        for i in stride(from: ctx.program.env.scopes.count - 1, through: 0, by: -1) {
            if var oDef = ctx.program.env.scopes[i].objects[objectName],
               let mDef = oDef.methods[methodName] {
                let updated = LilaObjectMethod(
                    annotations: mDef.annotations,
                    visibility: mDef.visibility,
                    receiverKind: mDef.receiverKind,
                    name: mDef.name,
                    params: mDef.params,
                    returnType: mDef.returnType,
                    isSingleExprBody: mDef.isSingleExprBody,
                    body: try sanitizer.rewriteStmts(mDef.body),
                    whereDecls: try sanitizer.rewriteStmts(mDef.whereDecls),
                    docComment: mDef.docComment,
                    isStatic: mDef.isStatic,
                    isStaticConstant: mDef.isStaticConstant,
                    typeParams: mDef.typeParams
                )
                oDef.methods[methodName] = updated
                if let rIdx = oDef.rawMethods.firstIndex(where: { $0.name == methodName }) {
                    oDef.rawMethods[rIdx] = updated
                }
                ctx.program.env.scopes[i].objects[objectName] = oDef
                return
            }
        }
    }
}
