// ComptimeElaborator.swift
//
// Dedicated deferred elaboration engine for body-level `comptime if` and
// statement-only `comptime match` statements. Runs during type checking and
// generic monomorphization, keeping dead branches opaque to module resolution,
// type checking, ownership/borrow/effect checking, strictness lints, and IR/VM lowering.

import Foundation

extension LilaTypeChecker {
    enum ComptimeSelectorKind: Equatable, Sendable {
        case ifCondition
        case matchScrutinee
        case matchGuard

        var label: String {
            switch self {
            case .ifCondition: return "if condition"
            case .matchScrutinee: return "match scrutinee"
            case .matchGuard: return "match guard"
            }
        }
    }

    struct TopLevelLetComptimeInfo: Equatable, Sendable {
        let isComptimeEvaluable: Bool
        let disallowedEffects: LilaEffectSet
        let loweredDecl: LilaStmt?
    }

    struct TemplateStrictnessAggregate: Equatable, Sendable {
        let displayName: String
        let annotations: LilaAnnotations
        let level: LilaStrictnessLevel
        let isSingleExprBody: Bool
        let isExempt: Bool
        var paramNames: [String]
        var readParams: Set<String> = []
        var mutatedParams: Set<String> = []
        var isMutatingMethod: Bool = false
        var objectName: String? = nil
        var requiresMutatingViaTypespec: Bool = false
        var didMutateSelf: Bool = false
        var usedEffects: LilaEffectSet = .pure
        var violatesPurity: Bool = false
        var invokedEffectAgnosticRequirement: Bool = false
        var sawAdaptingOperation: Bool = false
        var specializationCount: Int = 0
        var allowedWarnings: LilaAllowedWarnings = .empty
    }

    // MARK: - AST Detection

    private struct ComptimeControlFlowDetector: LilaASTVisitor {
        var found = false

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            if found { return false }
            switch stmt {
            case .comptimeIf, .comptimeMatch:
                found = true
                return false
            default:
                return true
            }
        }
    }

    static func containsComptimeControlFlow(_ stmts: [LilaStmt]) -> Bool {
        var detector = ComptimeControlFlowDetector()
        // Invariant: ComptimeControlFlowDetector never throws.
        try! detector.walk(stmts)
        return detector.found
    }

    static func containsComptimeControlFlow(in stmt: LilaStmt) -> Bool {
        var detector = ComptimeControlFlowDetector()
        // Invariant: ComptimeControlFlowDetector never throws.
        try! detector.walk(stmt)
        return detector.found
    }

    private struct CallerEffectsReflectDetector: LilaASTVisitor {
        let env: LilaTypeEnv
        var visited: Set<String>
        var found = false

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            if found { return false }
            switch expr {
            case .reflectCall(let method, _, _):
                if method == "callerSideEffects" || method == "callerPermitsSideEffect" {
                    found = true
                    return false
                }
                return true
            case .methodCall(let target, let method, _), .genericMethodCall(let target, let method, _, _):
                if case .variable("reflect") = target,
                   method == "callerSideEffects" || method == "callerPermitsSideEffect" {
                    found = true
                    return false
                }
                return true
            case .call(let callee, _), .genericCall(let callee, _, _):
                guard !visited.contains(callee) else { return true }
                let fnSig = env.lookupFunctionOrAlias(callee) ?? env.comptimeFunctions[callee]
                guard let fnSig, fnSig.isComptime else { return true }
                let body = fnSig.rawBody ?? fnSig.comptimeBody ?? env.comptimeFunctions[callee]?.comptimeBody
                guard let body else { return true }
                visited.insert(callee)
                try walk(body)
                return !found
            default:
                return true
            }
        }
    }

    static func containsCallerEffectsReflect(
        _ stmts: [LilaStmt],
        env: LilaTypeEnv,
        rootName: String? = nil
    ) -> Bool {
        var visited: Set<String> = []
        if let rootName { visited.insert(rootName) }
        var detector = CallerEffectsReflectDetector(env: env, visited: visited)
        // Invariant: CallerEffectsReflectDetector never throws.
        try! detector.walk(stmts)
        return detector.found
    }

    // MARK: - Comptime Match Pattern Helpers

    private static func findMutableBindingInPattern(_ pattern: LilaPattern) -> String? {
        switch pattern {
        case .mutableBinding(let name):
            return name
        case .tuple(let subs), .variant(_, _, let subs):
            for sub in subs {
                if let hit = findMutableBindingInPattern(sub) { return hit }
            }
            return nil
        case .wildcard, .identifier, .binding, .intLiteral, .boolLiteral, .stringLiteral:
            return nil
        }
    }

    static func isSupportedComptimeMatchScrutinee(_ type: LilaType, ctx: inout CheckContext) throws -> Bool {
        switch type {
        case .bool, .string:
            return true
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64:
            return true
        case .tuple(let elems):
            for elem in elems {
                if try !isSupportedComptimeMatchScrutinee(elem, ctx: &ctx) { return false }
            }
            return true
        case .custom, .generic:
            return try lookupCheckedUnionInfo(for: type, ctx: &ctx) != nil
        case .float32, .float64, .void, .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .associated, .function, .erasedClosure, .invocation, .threadHandle, .constant,
             .reflectDescriptor, .localComposite, .inferred:
            return false
        }
    }

    private static func matchVMValue(
        _ value: VMValue,
        against pattern: LilaPattern,
        type: LilaType,
        module: BytecodeModule,
        env: LilaTypeEnv,
        bindings: inout [(name: String, type: LilaType, value: VMValue)]
    ) -> Bool {
        switch pattern {
        case .wildcard:
            return true
        case .binding(let name), .identifier(let name):
            bindings.append((name: name, type: type, value: value))
            return true
        case .mutableBinding:
            return false
        case .boolLiteral(let b):
            if case .bool(let v) = value { return v == b }
            return false
        case .intLiteral(let n):
            switch value {
            case .int8(let v): return Int64(v) == n
            case .int16(let v): return Int64(v) == n
            case .int32(let v): return Int64(v) == n
            case .int64(let v): return v == n
            case .uint8(let v): return n >= 0 && UInt64(n) == UInt64(v)
            case .uint16(let v): return n >= 0 && UInt64(n) == UInt64(v)
            case .uint32(let v): return n >= 0 && UInt64(n) == UInt64(v)
            case .uint64(let v): return n >= 0 && UInt64(n) == v
            default: return false
            }
        case .stringLiteral(let s):
            if case .string(let v) = value { return v == s }
            return false
        case .tuple(let subpats):
            guard case .structVal(let tid, let fieldVals) = value,
                  module.structs.indices.contains(tid),
                  module.structs[tid].isTuple,
                  case .tuple(let elemTypes) = type,
                  fieldVals.count == subpats.count,
                  elemTypes.count == subpats.count else {
                return false
            }
            for i in 0..<subpats.count {
                if !matchVMValue(fieldVals[i], against: subpats[i], type: elemTypes[i], module: module, env: env, bindings: &bindings) {
                    return false
                }
            }
            return true
        case .variant(_, let vName, let subpats):
            guard case .unionVal(let tid, let vIdx, let fieldVals) = value,
                  module.unions.indices.contains(tid),
                  module.unions[tid].variants.indices.contains(vIdx) else {
                return false
            }
            let variant = module.unions[tid].variants[vIdx]
            guard variant.name == vName, fieldVals.count == subpats.count else {
                return false
            }
            let fieldTypes = resolveUnionVariantFieldTypes(for: type, variantName: vName, env: env)
            for i in 0..<subpats.count {
                let fType = i < fieldTypes.count ? fieldTypes[i] : variant.fields[i].type.toLilaType()
                if !matchVMValue(fieldVals[i], against: subpats[i], type: fType, module: module, env: env, bindings: &bindings) {
                    return false
                }
            }
            return true
        }
    }

    private static func resolveUnionVariantFieldTypes(
        for type: LilaType,
        variantName: String,
        env: LilaTypeEnv
    ) -> [LilaType] {
        switch type {
        case .custom(let name):
            return env.lookupUnion(name)?.variants.first(where: { $0.name == variantName })?.fields.map(\.type) ?? []
        case .generic(let baseName, let args):
            let mangled = mangleType(type)
            if let mono = env.instantiatedUnions[mangled] {
                return mono.variants.first(where: { $0.name == variantName })?.fields.map(\.type) ?? []
            }
            if let uDef = env.lookupUnion(baseName),
               let variant = uDef.variants.first(where: { $0.name == variantName }) {
                let map = typeParamSubstitutionMap(uDef.typeParams, args: args)
                return variant.fields.map { substituteTypeRaw($0.type, map: map, selfType: type) }
            }
            return []
        default:
            return []
        }
    }

    // MARK: - Deferred Module Resolution Helpers

    private static func makeDeferredResolver(ctx: CheckContext) -> ModuleResolutionContext? {
        guard let tree = ctx.program.env.moduleTree,
              let tracker = ctx.program.deferredOpenTracker else {
            return nil
        }
        return ModuleResolutionContext(
            tree: tree,
            openTracker: tracker,
            deferredResolutionContexts: ctx.program.deferredResolutionContexts,
            nextDeferredContextID: ctx.program.nextDeferredResolutionContextID
        )
    }

    private static func syncDeferredResolver(_ resolver: ModuleResolutionContext, into ctx: inout CheckContext) {
        ctx.program.deferredResolutionContexts = resolver.deferredResolutionContexts
        ctx.program.nextDeferredResolutionContextID = resolver.nextDeferredContextID
    }

    private static func collectLiveLocals(
        from env: LilaTypeEnv,
        extraValues: Set<String> = []
    ) -> (values: Set<String>, types: Set<String>) {
        var values = extraValues
        var types = Set<String>()
        for scope in env.scopes.dropFirst() {
            values.formUnion(scope.variables.keys)
            values.formUnion(scope.functions.keys)
            values.formUnion(scope.functionAliases.keys)
            values.formUnion(scope.genericFunctionAliases.keys)
            types.formUnion(scope.structs.keys)
            types.formUnion(scope.unions.keys)
            types.formUnion(scope.objects.keys)
            types.formUnion(scope.newtypes.keys)
            types.formUnion(scope.typeAliases.keys)
            types.formUnion(scope.typespecs.keys)
            types.formUnion(scope.typespecAliases.keys)
            types.formUnion(scope.genericAliases.keys)
        }
        return (values, types)
    }

    private static func applyWhereRewrites(
        _ rewrites: [WherePrefixRewrite],
        to stmts: [LilaStmt]
    ) -> [LilaStmt] {
        var current = stmts
        for rw in rewrites {
            current = rewriteWherePrefix(in: current, from: rw.from, to: rw.to)
        }
        return current
    }

    private static func applyWhereRewrites(
        _ rewrites: [WherePrefixRewrite],
        to expr: LilaExpr
    ) -> LilaExpr {
        guard !rewrites.isEmpty else { return expr }
        let wrapped = applyWhereRewrites(rewrites, to: [.expr(expr)])
        if case .expr(let rewritten)? = wrapped.first {
            return rewritten
        }
        return expr
    }

    private static func applyWhereRewrites(
        _ rewrites: [WherePrefixRewrite],
        to pattern: LilaPattern
    ) -> LilaPattern {
        guard !rewrites.isEmpty else { return pattern }
        let wrapped = applyWhereRewrites(rewrites, to: [.letDestructure(visibility: .private, pattern: pattern, type: nil, value: .boolean(false))])
        if case .letDestructure(_, let rewritten, _, _)? = wrapped.first {
            return rewritten
        }
        return pattern
    }

    // MARK: - Reachable Declaration Discovery & On-Demand Lowering

    private struct ReachableSymbolCollector: LilaASTVisitor {
        var funcNames = Set<String>()
        var typeNames = Set<String>()
        var varNames = Set<String>()

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            switch expr {
            case .variable(let n):
                varNames.insert(n)
            case .functionRef(let n):
                funcNames.insert(n)
            case .call(let n, _), .genericCall(let n, _, _):
                funcNames.insert(n)
                typeNames.insert(n)
            case .qualifiedVariant(let tn, let tArgs, _, _):
                typeNames.insert(tn)
                for a in tArgs { collectType(a) }
            case .genericMethodCall(_, _, let tArgs, _):
                for a in tArgs { collectType(a) }
            case .constructUnion(let tn, _, _), .constructObjectDirect(let tn, _):
                typeNames.insert(tn)
            case .reflectCall(_, let targetType, _):
                if let t = targetType { collectType(t) }
            case .numericConvert(let target, _):
                collectType(target)
            case .intrinsicCall(_, let typeArgs, _):
                for a in typeArgs { collectType(a) }
            default:
                break
            }
            return true
        }

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, _, let t, _), .varDecl(_, let t, _):
                if let t { collectType(t) }
            default:
                break
            }
            return true
        }

        private mutating func collectType(_ type: LilaType) {
            switch type {
            case .custom(let n):
                typeNames.insert(n)
            case .generic(let n, let args):
                typeNames.insert(n)
                for a in args { collectType(a) }
            default:
                type.forEachChild { collectType($0) }
            }
        }
    }

    private static func cycleEntryDisplay(for key: String) -> String {
        var s = key
        if s.hasPrefix("func:") { s = String(s.dropFirst(5)) }
        return LilaDiagnosticFormatting.callableDisplayName(s)
    }

    private static func checkCycle(for name: String, ctx: CheckContext) throws {
        if let idx = ctx.program.activeComptimeEvalStack.firstIndex(of: name) {
            let chain = (Array(ctx.program.activeComptimeEvalStack[idx...]) + [name]).map(cycleEntryDisplay)
            throw LilaCompileError.comptimeCircularDependency(chain)
        }
    }

    private static func ensureReachableDeclarationsLowered(
        from rootExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws {
        var visitedFuncs = Set<String>()
        var visitedTypes = Set<String>()
        var worklistExprs: [LilaExpr] = [rootExpr]
        var worklistStmts: [LilaStmt] = []

        while !worklistExprs.isEmpty || !worklistStmts.isEmpty {
            var collector = ReachableSymbolCollector()
            for e in worklistExprs {
                // Invariant: collector never throws.
                try! collector.walk(e)
            }
            for s in worklistStmts {
                // Invariant: collector never throws.
                try! collector.walk(s)
            }
            worklistExprs.removeAll(keepingCapacity: true)
            worklistStmts.removeAll(keepingCapacity: true)

            for varName in collector.varNames.sorted() {
                if let info = ctx.program.topLevelLetComptimeInfo[varName], let loweredLet = info.loweredDecl {
                    if visitedFuncs.insert("global:\(varName)").inserted {
                        worklistStmts.append(loweredLet)
                    }
                }
            }

            for fnName in collector.funcNames.sorted() {
                if visitedFuncs.contains(fnName) { continue }
                visitedFuncs.insert(fnName)
                if let existingBody = ctx.program.env.comptimeFunctions[fnName]?.comptimeBody {
                    worklistStmts.append(contentsOf: existingBody)
                    continue
                }
                if let existingLowered = ctx.program.loweredFuncDeclsByCanonical[fnName] {
                    worklistStmts.append(existingLowered)
                    continue
                }
                if let rawEntry = ctx.program.rawTopLevelFuncStmts[fnName] {
                    try checkCycle(for: fnName, ctx: ctx)
                    let lowered = try checkTopLevelDeclOnDemand(
                        key: fnName,
                        rawStmt: rawEntry.stmt,
                        span: rawEntry.span,
                        ctx: &ctx
                    )
                    if let lowered {
                        ctx.program.loweredFuncDeclsByCanonical[fnName] = lowered
                        worklistStmts.append(lowered)
                    } else if let ctBody = ctx.program.env.comptimeFunctions[fnName]?.comptimeBody {
                        worklistStmts.append(contentsOf: ctBody)
                    }
                }
            }

            for typeName in collector.typeNames.sorted() {
                if visitedTypes.contains(typeName) { continue }
                visitedTypes.insert(typeName)
                if let cached = ctx.program.loweredTypeDeclsByCanonical[typeName] {
                    worklistStmts.append(cached)
                    continue
                }
                if let rawType = ctx.program.rawTopLevelTypeStmts[typeName] {
                    let lowered = try checkTopLevelDeclOnDemand(
                        key: "type:\(typeName)",
                        rawStmt: rawType.stmt,
                        span: rawType.span,
                        ctx: &ctx
                    )
                    if let lowered {
                        ctx.program.loweredTypeDeclsByCanonical[typeName] = lowered
                        worklistStmts.append(lowered)
                    }
                }
            }
        }
    }

    private static func checkTopLevelDeclOnDemand(
        key: String,
        rawStmt: LilaStmt,
        span: SourceSpan?,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        try checkCycle(for: key, ctx: ctx)
        ctx.program.activeComptimeEvalStack.append(key)
        defer { ctx.program.activeComptimeEvalStack.removeLast() }

        let savedScopes = Array(ctx.program.env.scopes.dropFirst())
        ctx.program.env.scopes = [ctx.program.env.scopes[0]]
        let savedFlow = ctx.flow
        let savedRegion = ctx.currentRegionSpan
        let savedSyntax = ctx.syntaxContext
        let savedSearchStart = ctx.diagnosticSearchStartOffset
        let savedCondCtx = ctx.readOnlyConditionContext
        defer {
            ctx.program.env.scopes.append(contentsOf: savedScopes)
            ctx.flow = savedFlow
            ctx.currentRegionSpan = savedRegion
            ctx.syntaxContext = savedSyntax
            ctx.diagnosticSearchStartOffset = savedSearchStart
            ctx.readOnlyConditionContext = savedCondCtx
        }

        ctx.flow.resetForCallable()
        ctx.readOnlyConditionContext = nil
        ctx.currentRegionSpan = span
        ctx.diagnosticSearchStartOffset = span?.utf8Offset
        if let span {
            ctx.syntaxContext = makeSyntaxContext(for: span, ctx: ctx)
        }
        return try ctx.withSavedState { innerCtx in
            innerCtx.callable.comptimeSelectorKind = nil
            innerCtx.callable.allowImmediateCompileError = false
            innerCtx.callable.isInComptimeContext = false
            innerCtx.callable.isInComptimeBlockOrExpr = false
            let declKey = key.hasPrefix("type:") ? String(key.dropFirst(5)) : key
            innerCtx.callable.strictness = innerCtx.program.declStrictness[declKey] ?? innerCtx.program.entryStrictness
            innerCtx.callable.allowedWarnings = innerCtx.program.declAllowedWarnings[declKey] ?? .empty
            return try checkStatement(rawStmt, ctx: &innerCtx)
        }
    }

    // MARK: - Isolated VM Evaluation

    private static func tryFastEvalPureSelector(_ expr: LilaExpr, env: LilaTypeEnv) -> VMValue? {
        if case .boolean(let b) = expr {
            return .bool(b)
        }
        if case .string(let s) = expr {
            return .string(s)
        }
        if case .reflectCall(let method, let targetType, let args) = expr,
           let targetType {
            guard args.isEmpty else { return nil }
            return LilaReflectTypeQuery.evaluateTargeted(
                method: method,
                type: targetType,
                source: .env(env)
            )
        }
        if case .unary(.not, let inner) = expr,
           let val = tryFastEvalPureSelector(inner, env: env),
           case .bool(let b) = val {
            return .bool(!b)
        }
        if case .binary(let op, let lhs, let rhs) = expr {
            if (op == .equal || op == .notEqual),
               let lVal = tryFastEvalPureSelector(lhs, env: env),
               let rVal = tryFastEvalPureSelector(rhs, env: env) {
                let eq: Bool?
                if case .string(let a) = lVal, case .string(let b) = rVal {
                    eq = (a == b)
                } else if case .bool(let a) = lVal, case .bool(let b) = rVal {
                    eq = (a == b)
                } else if case .reflectType(let a) = lVal, case .reflectType(let b) = rVal {
                    eq = (a == b)
                } else {
                    eq = nil
                }
                if let eq {
                    return .bool(op == .equal ? eq : !eq)
                }
            }
            if (op == .equal || op == .notEqual), let eq = tryFastEquality(lhs, rhs) {
                return .bool(op == .equal ? eq : !eq)
            }
            guard let lVal = tryFastEvalPureSelector(lhs, env: env),
                  let rVal = tryFastEvalPureSelector(rhs, env: env) else {
                return nil
            }
            if op == .logicalAnd, case .bool(let a) = lVal, case .bool(let b) = rVal {
                return .bool(a && b)
            }
            if op == .logicalOr, case .bool(let a) = lVal, case .bool(let b) = rVal {
                return .bool(a || b)
            }
        }
        return nil
    }

    private static func tryFastEquality(_ lhs: LilaExpr, _ rhs: LilaExpr) -> Bool? {
        if case .reflectCall(let method, let targetType, let args) = lhs,
           method == "pointerAccess", let targetType, args.isEmpty,
           case .constructUnion(let unionName, let variant, let variantArgs) = rhs,
           unionName == BuiltinReflectUnionKind.pointerAccess.name,
           variantArgs.isEmpty {
            return LilaReflectPointerAccessVariant.classify(targetType).rawValue == variant
        }
        if case .reflectCall(let method, let targetType, let args) = rhs,
           method == "pointerAccess", let targetType, args.isEmpty,
           case .constructUnion(let unionName, let variant, let variantArgs) = lhs,
           unionName == BuiltinReflectUnionKind.pointerAccess.name,
           variantArgs.isEmpty {
            return LilaReflectPointerAccessVariant.classify(targetType).rawValue == variant
        }
        return nil
    }

    static func evaluateSelectorExpr(
        _ expr: LilaExpr,
        exprType: LilaType,
        span: SourceSpan?,
        preseededVMValues: [(name: String, type: LilaType, value: VMValue)] = [],
        ctx: inout CheckContext
    ) throws -> (value: VMValue, module: BytecodeModule) {
        if preseededVMValues.isEmpty,
           let fastVal = tryFastEvalPureSelector(expr, env: ctx.program.env) {
            return (fastVal, BytecodeModule())
        }
        try ensureReachableDeclarationsLowered(from: expr, ctx: &ctx)
        let cacheKey: String? = ctx.program.comptimeMemoIdentity.isEmpty
            || ctx.program.comptimeObservedHostSensitiveState
            ? nil
            : LilaComptimeMemoKeys.selectorKey(
                identity: ctx.program.comptimeMemoIdentity,
                expr: expr,
                exprType: exprType,
                preseededVMValues: preseededVMValues,
                ctx: ctx
            )
        if let cacheKey, let cached = LilaCompilationCache.shared.lookupComptimeSelector(key: cacheKey) {
            return (cached.value, cached.module)
        }

        let lowerer = LilaIRLowerer(
            specializedInvocationParams: ctx.program.env.specializedInvocationParams.dictionary,
            comptimeInvocationLiterals: ctx.program.env.comptimeInvocationLiterals.dictionary
        )
        let host = ComptimeVMHost(reflectMetadata: ctx.program.env.exportReflectMetadata())
        host.currentCallerEffects = ctx.callable.callerEffectsForReflect
        defer {
            if host.observedHostSensitiveState {
                ctx.program.comptimeObservedHostSensitiveState = true
            }
        }

        // Gather environment declarations in deterministic order:
        // monomorphized decls -> lowered top-level type decls -> comptime-evaluable globals ->
        // where constants -> lowered reachable functions -> comptime functions.
        let monoDecls = ctx.program.env.cachedMonoDecls
            .sorted(by: { $0.key < $1.key })
            .map(\.value)
        let pendingDepth0Monos = ctx.program.emittedMonoDeclsByDepth[0] ?? []
        let typeDecls = ctx.program.loweredTypeDeclsByCanonical
            .sorted(by: { $0.key < $1.key })
            .map(\.value)
        let comptimeLetDecls = ctx.program.topLevelLetComptimeInfo
            .sorted(by: { $0.key < $1.key })
            .compactMap { $0.value.isComptimeEvaluable ? $0.value.loweredDecl : nil }
        let whereLetDecls = ctx.program.whereLetComptimeDecls
            .sorted(by: { $0.key < $1.key })
            .map(\.value)
        let funcDecls = ctx.program.loweredFuncDeclsByCanonical
            .sorted(by: { $0.key < $1.key })
            .map(\.value)
        let comptimeDecls = LilaIRLowerer.comptimeFunctionDecls(from: ctx.program.env.comptimeFunctions.dictionary)

        let allDecls = monoDecls + pendingDepth0Monos + typeDecls + comptimeLetDecls + whereLetDecls + funcDecls + comptimeDecls
        let preseededGlobals: [(name: String, type: LilaType, isMutable: Bool)] = preseededVMValues.map {
            (name: $0.name, type: $0.type, isMutable: false)
        }
        let externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = preseededGlobals +
            (ctx.program.env.scopes.first?.variables ?? [:])
                .sorted(by: { $0.key < $1.key })
                .map { (name: $0.key, type: $0.value.type, isMutable: $0.value.isMutable) }

        let loweredEnv = try LoweredASTBuilder.lowerStatements(
            allDecls,
            typeEnv: ctx.program.env,
            existingModule: lowerer.module,
            allowComptimeNodes: true,
            startingExprID: lowerer.nextExprID
        )
        let callableTargets = LoweredASTBuilder.extractCallableStructTargets(from: ctx.program.env)
        try lowerer.registerComptimeEnvironment(
            declarations: loweredEnv.statements,
            exprTypes: loweredEnv.exprTypes,
            exprSpans: loweredEnv.exprSpans,
            externalGlobals: externalGlobals,
            callableStructTargets: callableTargets
        )

        var bcModule = LilaBytecodeCompiler.compile(lowerer.module)
        let convertedExpr = try LoweredASTBuilder.lowerExpr(
            expr,
            typeEnv: ctx.program.env,
            existingModule: lowerer.module,
            allowComptimeNodes: true,
            startingExprID: lowerer.nextExprID
        )
        let thunkID = try lowerer.compileComptimeExpr(
            convertedExpr.expr,
            exprTypes: convertedExpr.exprTypes,
            exprSpans: convertedExpr.exprSpans,
            invParams: ctx.callable.activeComptimeParamDescriptors
        )
        LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)

        let vm = LilaVM(
            module: bcModule,
            mode: .comptime(host: host, maxSteps: 100_000, maxCallDepth: 128),
            runtimeHost: ctx.program.runtimeHost
        )
        for seeded in preseededVMValues {
            if let gid = lowerer.module.globalIDByName[seeded.name] {
                vm.globals.set(gid, value: seeded.value)
            }
        }
        do {
            let value = try vm.runSync(funcID: thunkID)
            if let cacheKey,
               !vm.comptimeObservedExternalSideEffect,
               !host.observedHostSensitiveState,
               LilaComptimeHash.isCacheSafeVMValue(value) {
                LilaCompilationCache.shared.storeComptimeSelector(
                    key: cacheKey,
                    result: LilaCachedComptimeSelectorResult(value: value, module: bcModule)
                )
            }
            return (value, bcModule)
        } catch let error as LilaCompileError {
            if error.span == nil, let span {
                throw error.withSpan(span)
            }
            throw error
        }
    }

    // MARK: - Comptime If Elaboration

    static func elaborateComptimeIf(
        _ payload: ComptimeIfPayload,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        guard let ctxID = payload.resolutionContextID,
              let deferred = ctx.program.deferredResolutionContexts[ctxID] else {
            throw LilaCompileError.comptimeError("internal error: missing deferred resolution context for 'comptime if'")
        }
        guard let resolver = makeDeferredResolver(ctx: ctx) else {
            throw LilaCompileError.comptimeError("internal error: missing module tree for 'comptime if' elaboration")
        }

        let evalKey = ctx.callable.key ?? ctx.callable.displayName
        let pushedEvalKey: Bool
        if let top = ctx.program.activeComptimeEvalStack.last, top == evalKey {
            pushedEvalKey = false
        } else if !evalKey.isEmpty && evalKey != "<function>" {
            ctx.program.activeComptimeEvalStack.append(evalKey)
            pushedEvalKey = true
        } else {
            pushedEvalKey = false
        }
        defer {
            if pushedEvalKey {
                ctx.program.activeComptimeEvalStack.removeLast()
            }
        }

        let live = collectLiveLocals(from: ctx.program.env)
        for branch in payload.branches {
            let condSpan = branch.conditionSpan ?? payload.stmtSpan
            let resolvedCond: LilaExpr
            do {
                resolvedCond = try resolver.resolveDeferredExpr(
                    branch.condition,
                    context: deferred,
                    liveValueLocals: live.values,
                    liveTypeLocals: live.types
                )
            } catch let error as LilaCompileError {
                throw attachSpanIfMissing(error, span: condSpan)
            }
            syncDeferredResolver(resolver, into: &ctx)

            let rewrittenCond = applyWhereRewrites(payload.wherePrefixRewrites, to: resolvedCond)
            let subCond: LilaExpr
            if !payload.typeSubstitutions.isEmpty || payload.selfTypeSubstitution != nil {
                subCond = try substituteExpr(rewrittenCond, map: payload.typeSubstitutions, selfType: payload.selfTypeSubstitution, ctx: ctx)
            } else {
                subCond = rewrittenCond
            }

            let (checkedCond, condType) = try checkSelectorExpr(
                subCond,
                expectedType: .bool,
                kind: .ifCondition,
                span: condSpan,
                ctx: &ctx
            )
            guard condType == .bool else {
                throw attachSpanIfMissing(
                    .comptimeError("comptime if condition must have type 'Bool', got '\(condType.descriptionName)'."),
                    span: condSpan
                )
            }

            let preseeded = collectPreseededComptimeMatchValues(ctx: ctx)
            let (condVal, _) = try evaluateSelectorExpr(
                checkedCond,
                exprType: .bool,
                span: condSpan,
                preseededVMValues: preseeded,
                ctx: &ctx
            )
            guard case .bool(let taken) = condVal else {
                throw attachSpanIfMissing(
                    .comptimeError("comptime if condition did not evaluate to a 'Bool' value"),
                    span: condSpan
                )
            }
            if taken {
                return try elaborateWinningBranch(
                    branch.body,
                    deferred: deferred,
                    wherePrefixRewrites: payload.wherePrefixRewrites,
                    typeSubstitutions: payload.typeSubstitutions,
                    selfTypeSubstitution: payload.selfTypeSubstitution,
                    localNominalMonoPrefix: payload.localNominalMonoPrefix,
                    matchBindings: [],
                    bcModule: nil,
                    ctx: &ctx
                )
            }
        }

        if let elseBranch = payload.elseBranch {
            return try elaborateWinningBranch(
                elseBranch,
                deferred: deferred,
                wherePrefixRewrites: payload.wherePrefixRewrites,
                typeSubstitutions: payload.typeSubstitutions,
                selfTypeSubstitution: payload.selfTypeSubstitution,
                localNominalMonoPrefix: payload.localNominalMonoPrefix,
                matchBindings: [],
                bcModule: nil,
                ctx: &ctx
            )
        }
        return nil
    }

    // MARK: - Comptime Match Elaboration

    static func elaborateComptimeMatch(
        _ payload: ComptimeMatchPayload,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        guard let ctxID = payload.resolutionContextID,
              let deferred = ctx.program.deferredResolutionContexts[ctxID] else {
            throw LilaCompileError.comptimeError("internal error: missing deferred resolution context for 'comptime match'")
        }
        guard let resolver = makeDeferredResolver(ctx: ctx) else {
            throw LilaCompileError.comptimeError("internal error: missing module tree for 'comptime match' elaboration")
        }

        let evalKey = ctx.callable.key ?? ctx.callable.displayName
        let pushedEvalKey: Bool
        if let top = ctx.program.activeComptimeEvalStack.last, top == evalKey {
            pushedEvalKey = false
        } else if !evalKey.isEmpty && evalKey != "<function>" {
            ctx.program.activeComptimeEvalStack.append(evalKey)
            pushedEvalKey = true
        } else {
            pushedEvalKey = false
        }
        defer {
            if pushedEvalKey {
                ctx.program.activeComptimeEvalStack.removeLast()
            }
        }

        let subjectSpan = payload.subjectSpan ?? payload.stmtSpan
        let live = collectLiveLocals(from: ctx.program.env)
        let resolvedSubject: LilaExpr
        do {
            resolvedSubject = try resolver.resolveDeferredExpr(
                payload.subject,
                context: deferred,
                liveValueLocals: live.values,
                liveTypeLocals: live.types
            )
        } catch let error as LilaCompileError {
            throw attachSpanIfMissing(error, span: subjectSpan)
        }
        syncDeferredResolver(resolver, into: &ctx)

        let rewrittenSubject = applyWhereRewrites(payload.wherePrefixRewrites, to: resolvedSubject)
        let subSubject: LilaExpr
        if !payload.typeSubstitutions.isEmpty || payload.selfTypeSubstitution != nil {
            subSubject = try substituteExpr(rewrittenSubject, map: payload.typeSubstitutions, selfType: payload.selfTypeSubstitution, ctx: ctx)
        } else {
            subSubject = rewrittenSubject
        }

        let (checkedSubject, subjectType) = try checkSelectorExpr(
            subSubject,
            expectedType: nil,
            kind: .matchScrutinee,
            span: subjectSpan,
            ctx: &ctx
        )

        guard try isSupportedComptimeMatchScrutinee(subjectType, ctx: &ctx) else {
            throw attachSpanIfMissing(
                .comptimeError("'comptime match' scrutinee has unsupported type '\(subjectType.descriptionName)'; match on a union, tuple, 'Bool', integer, or 'String' (use 'comptime if' or 'comptime match reflect.kind(...)' for 'ReflectType')."),
                span: subjectSpan
            )
        }

        // Validate ALL arm patterns against the scrutinee type BEFORE evaluating guards or bodies.
        var matrix: [[LilaPattern]] = []
        var checkedArms: [(pattern: LilaPattern, rawGuard: LilaExpr?, rawBody: [LilaStmt], guardSpan: SourceSpan?, patternSpan: SourceSpan?)] = []
        for (idx, arm) in payload.arms.enumerated() {
            let patSpan = idx < payload.armPatternSpans.count ? payload.armPatternSpans[idx] : payload.stmtSpan
            let guardSpan = idx < payload.armGuardSpans.count ? payload.armGuardSpans[idx] : patSpan
            if findMutableBindingInPattern(arm.pattern) != nil {
                throw attachSpanIfMissing(
                    .comptimeError("'var' pattern bindings are not allowed in 'comptime match'; bind immutably and copy into a local 'var' inside the arm if needed."),
                    span: patSpan
                )
            }
            let resolvedPatInfo: (pattern: LilaPattern, boundNames: Set<String>, patternCandidates: [String: [String]])
            do {
                resolvedPatInfo = try resolver.resolveDeferredPattern(
                    arm.pattern,
                    context: deferred,
                    liveValueLocals: live.values,
                    liveTypeLocals: live.types
                )
            } catch let error as LilaCompileError {
                throw attachSpanIfMissing(error, span: patSpan)
            }
            syncDeferredResolver(resolver, into: &ctx)

            let rewrittenPat = applyWhereRewrites(payload.wherePrefixRewrites, to: resolvedPatInfo.pattern)
            let subPat: LilaPattern
            if !payload.typeSubstitutions.isEmpty || payload.selfTypeSubstitution != nil {
                subPat = try substitutePattern(rewrittenPat, map: payload.typeSubstitutions, selfType: payload.selfTypeSubstitution, ctx: ctx)
            } else {
                subPat = rewrittenPat
            }

            var seenBindings = Set<String>()
            let loweredPattern: LilaPattern
            do {
                (loweredPattern, _) = try checkPattern(
                    subPat,
                    expectedType: subjectType,
                    isTopLevel: true,
                    seenBindings: &seenBindings,
                    allowLiteralTopLevel: true,
                    ctx: &ctx
                )
            } catch let error as LilaCompileError {
                throw attachSpanIfMissing(error, span: patSpan)
            }

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [subjectType], ctx: &ctx) {
                throw attachSpanIfMissing(
                    .unreachableMatchArm(pattern: patternDescription(arm.pattern)),
                    span: patSpan
                )
            }
            if arm.guardExpr == nil {
                matrix.append([loweredPattern])
            }
            checkedArms.append((
                pattern: loweredPattern,
                rawGuard: arm.guardExpr,
                rawBody: arm.body,
                guardSpan: guardSpan,
                patternSpan: patSpan
            ))
        }

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [subjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: subjectType, ctx: &ctx)
            throw attachSpanIfMissing(
                .nonExhaustiveMatch(union: subjectType.descriptionName, missing: missing),
                span: payload.stmtSpan
            )
        }

        // Evaluate the scrutinee value.
        let preseeded = collectPreseededComptimeMatchValues(ctx: ctx)
        let (scrutineeVal, bcModule) = try evaluateSelectorExpr(
            checkedSubject,
            exprType: subjectType,
            span: subjectSpan,
            preseededVMValues: preseeded,
            ctx: &ctx
        )

        // Match arms top-to-bottom; check and evaluate guards lazily.
        for arm in checkedArms {
            var matchedBindings: [(name: String, type: LilaType, value: VMValue)] = []
            guard matchVMValue(
                scrutineeVal,
                against: arm.pattern,
                type: subjectType,
                module: bcModule,
                env: ctx.program.env,
                bindings: &matchedBindings
            ) else {
                continue
            }

            if let rawGuard = arm.rawGuard {
                let guardPassed = try evaluateComptimeMatchGuard(
                    rawGuard,
                    matchedBindings: matchedBindings,
                    bcModule: bcModule,
                    deferred: deferred,
                    wherePrefixRewrites: payload.wherePrefixRewrites,
                    typeSubstitutions: payload.typeSubstitutions,
                    selfTypeSubstitution: payload.selfTypeSubstitution,
                    guardSpan: arm.guardSpan ?? payload.stmtSpan,
                    ctx: &ctx
                )
                if !guardPassed {
                    continue
                }
            }

            return try elaborateWinningBranch(
                arm.rawBody,
                deferred: deferred,
                wherePrefixRewrites: payload.wherePrefixRewrites,
                typeSubstitutions: payload.typeSubstitutions,
                selfTypeSubstitution: payload.selfTypeSubstitution,
                localNominalMonoPrefix: payload.localNominalMonoPrefix,
                matchBindings: matchedBindings,
                bcModule: bcModule,
                ctx: &ctx
            )
        }

        throw attachSpanIfMissing(
            .comptimeError("no arm matched in 'comptime match'"),
            span: payload.stmtSpan
        )
    }

    private static func evaluateComptimeMatchGuard(
        _ rawGuard: LilaExpr,
        matchedBindings: [(name: String, type: LilaType, value: VMValue)],
        bcModule: BytecodeModule,
        deferred: DeferredResolutionContext,
        wherePrefixRewrites: [WherePrefixRewrite],
        typeSubstitutions: [String: LilaType],
        selfTypeSubstitution: LilaType?,
        guardSpan: SourceSpan?,
        ctx: inout CheckContext
    ) throws -> Bool {
        guard let resolver = makeDeferredResolver(ctx: ctx) else {
            throw LilaCompileError.comptimeError("internal error: missing module tree for 'comptime match' guard")
        }

        ctx.program.env.pushScope()
        let guardScopeIdx = ctx.program.env.scopes.count - 1
        defer { ctx.popScope() }

        var extraNames = Set<String>()
        for binding in matchedBindings {
            extraNames.insert(binding.name)
            installComptimeMatchBinding(
                binding,
                bcModule: bcModule,
                scopeIdx: guardScopeIdx,
                registerRuntimeStrictness: false,
                ctx: &ctx
            )
        }

        let live = collectLiveLocals(from: ctx.program.env, extraValues: extraNames)
        let resolvedGuard: LilaExpr
        do {
            resolvedGuard = try resolver.resolveDeferredExpr(
                rawGuard,
                context: deferred,
                liveValueLocals: live.values,
                liveTypeLocals: live.types
            )
        } catch let error as LilaCompileError {
            throw attachSpanIfMissing(error, span: guardSpan)
        }
        syncDeferredResolver(resolver, into: &ctx)

        let rewrittenGuard = applyWhereRewrites(wherePrefixRewrites, to: resolvedGuard)
        let subGuard: LilaExpr
        if !typeSubstitutions.isEmpty || selfTypeSubstitution != nil {
            subGuard = try substituteExpr(rewrittenGuard, map: typeSubstitutions, selfType: selfTypeSubstitution, ctx: ctx)
        } else {
            subGuard = rewrittenGuard
        }

        let (checkedGuard, guardType) = try checkSelectorExpr(
            subGuard,
            expectedType: .bool,
            kind: .matchGuard,
            span: guardSpan,
            ctx: &ctx
        )
        guard guardType == .bool else {
            throw attachSpanIfMissing(
                .comptimeError("comptime match guard must have type 'Bool', got '\(guardType.descriptionName)'."),
                span: guardSpan
            )
        }
        let preseeded = collectPreseededComptimeMatchValues(ctx: ctx)
        let (guardVal, _) = try evaluateSelectorExpr(
            checkedGuard,
            exprType: .bool,
            span: guardSpan,
            preseededVMValues: preseeded,
            ctx: &ctx
        )
        guard case .bool(let passed) = guardVal else {
            throw attachSpanIfMissing(
                .comptimeError("comptime match guard did not evaluate to a 'Bool' value"),
                span: guardSpan
            )
        }
        return passed
    }

    private static func checkSelectorExpr(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        kind: ComptimeSelectorKind,
        span: SourceSpan?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let savedRegion = ctx.currentRegionSpan
        if let span { ctx.currentRegionSpan = span }
        defer { ctx.currentRegionSpan = savedRegion }
        do {
            return try ctx.withSavedState { innerCtx in
                innerCtx.callable.comptimeSelectorKind = kind
                innerCtx.callable.isInComptimeContext = true
                innerCtx.callable.isInComptimeBlockOrExpr = true
                innerCtx.callable.allowedEffects = .contained
                innerCtx.callable.returnType = nil
                innerCtx.readOnlyConditionContext = nil
                return try checkExpr(expr, expectedType: expectedType, ctx: &innerCtx)
            }
        } catch let error as LilaCompileError {
            throw attachSpanIfMissing(error, span: span)
        }
    }

    private static func installComptimeMatchBinding(
        _ binding: (name: String, type: LilaType, value: VMValue),
        bcModule: BytecodeModule,
        scopeIdx: Int,
        registerRuntimeStrictness: Bool,
        ctx: inout CheckContext
    ) {
        if containsComptimeOnlyType(binding.type) {
            if case .reflectType(let t) = binding.value {
                ctx.program.env.scopes[scopeIdx].variables[binding.name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: false,
                    comptimeMatchReflectType: t
                )
            } else {
                let valueID = ctx.program.comptimeMatchVMValues.count
                ctx.program.comptimeMatchVMValues.append((name: binding.name, type: binding.type, value: binding.value))
                ctx.program.env.scopes[scopeIdx].variables[binding.name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: false,
                    comptimeMatchVMValueID: valueID
                )
            }
            return
        }
        let constExpr = try? LilaVMComptimeEvaluator.vmValueToExpr(binding.value, module: bcModule)
        ctx.program.env.scopes[scopeIdx].variables[binding.name] = CheckedVarBinding(
            type: binding.type,
            isMutable: false,
            comptimeMatchConstExpr: constExpr
        )
        if registerRuntimeStrictness {
            ctx.program.strictness.registerLocal(
                scopeDepth: scopeIdx,
                name: binding.name,
                isMutable: false,
                isEntryGlobal: false,
                type: binding.type,
                level: ctx.callable.strictness,
                trackUnexaminedResult: true,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        }
    }

    private static func collectPreseededComptimeMatchValues(
        ctx: CheckContext
    ) -> [(name: String, type: LilaType, value: VMValue)] {
        var result: [(name: String, type: LilaType, value: VMValue)] = []
        for scope in ctx.program.env.scopes.dropFirst() {
            for (name, binding) in scope.variables.sorted(by: { $0.key < $1.key }) {
                if let vid = binding.comptimeMatchVMValueID,
                   ctx.program.comptimeMatchVMValues.indices.contains(vid) {
                    let stored = ctx.program.comptimeMatchVMValues[vid]
                    result.append((name: name, type: stored.type, value: stored.value))
                }
            }
        }
        return result
    }

    // MARK: - Winning Branch Elaboration

    private static func elaborateWinningBranch(
        _ rawStmts: [LilaStmt],
        deferred: DeferredResolutionContext,
        wherePrefixRewrites: [WherePrefixRewrite],
        typeSubstitutions: [String: LilaType],
        selfTypeSubstitution: LilaType?,
        localNominalMonoPrefix: String?,
        matchBindings: [(name: String, type: LilaType, value: VMValue)],
        bcModule: BytecodeModule?,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        guard let resolver = makeDeferredResolver(ctx: ctx) else {
            throw LilaCompileError.comptimeError("internal error: missing module tree for winning branch elaboration")
        }

        let effectiveDeferred = DeferredResolutionContext(
            moduleID: deferred.moduleID,
            openScopeID: deferred.openScopeID,
            activeTypeParams: deferred.activeTypeParams,
            activeAssocNames: deferred.activeAssocNames,
            strictness: deferred.strictness,
            allowedWarnings: deferred.allowedWarnings.union(ctx.callable.allowedWarnings),
            lookupScopes: deferred.lookupScopes,
            inTopLevelComptimeBlock: deferred.inTopLevelComptimeBlock
        )
        let boundNames = Set(matchBindings.map(\.name))
        let live = collectLiveLocals(from: ctx.program.env, extraValues: boundNames)
        var resolvedStmts = try resolver.resolveDeferredBlock(
            rawStmts,
            context: effectiveDeferred,
            liveValueLocals: live.values,
            liveTypeLocals: live.types
        )
        syncDeferredResolver(resolver, into: &ctx)

        resolvedStmts = applyWhereRewrites(wherePrefixRewrites, to: resolvedStmts)
        if !typeSubstitutions.isEmpty || selfTypeSubstitution != nil {
            resolvedStmts = try resolvedStmts.map {
                try substituteStmt($0, map: typeSubstitutions, selfType: selfTypeSubstitution, ctx: ctx)
            }
        }
        if let monoPrefix = localNominalMonoPrefix {
            let localNames = collectLocalNominalNames(in: resolvedStmts)
            if !localNames.isEmpty {
                var renamer = LocalNominalRenamer(prefix: monoPrefix, localNames: localNames)
                resolvedStmts = try renamer.rewriteStmts(resolvedStmts)
            }
        }

        // Strict nested lexical block scope; no FlowSnapshot branch join with dead branches.
        ctx.program.env.pushScope()
        let winnerScopeIdx = ctx.program.env.scopes.count - 1
        defer { ctx.popScope() }

        var prefixBindings: [LilaStmt] = []
        if let bcModule {
            for binding in matchBindings {
                installComptimeMatchBinding(
                    binding,
                    bcModule: bcModule,
                    scopeIdx: winnerScopeIdx,
                    registerRuntimeStrictness: true,
                    ctx: &ctx
                )
                if !containsComptimeOnlyType(binding.type) {
                    let constExpr = try LilaVMComptimeEvaluator.vmValueToExpr(binding.value, module: bcModule)
                    let erasedType = ctx.program.env.eraseToRuntimeType(binding.type)
                    prefixBindings.append(.letDecl(visibility: .private, name: binding.name, type: erasedType, value: constExpr))
                }
            }
        }

        let savedAllowCompileError = ctx.callable.allowImmediateCompileError
        ctx.callable.allowImmediateCompileError = true
        defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }

        let loweredBody = try checkStatementList(resolvedStmts, ctx: &ctx)
        return .block(prefixBindings + loweredBody)
    }

    static func evaluateImmediateCompileError(
        _ msgExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> Never {
        let (checkedMsg, msgType) = try ctx.withSavedState { innerCtx -> (LilaExpr, LilaType) in
            innerCtx.callable.isInComptimeContext = true
            innerCtx.callable.isInComptimeBlockOrExpr = true
            innerCtx.callable.allowedEffects = .contained
            innerCtx.callable.returnType = nil
            return try checkExpr(msgExpr, expectedType: .string, ctx: &innerCtx)
        }
        try checkTypeAssignableOrImplicitNewtype(actual: msgType, expected: .string, ctx: &ctx)
        let preseeded = collectPreseededComptimeMatchValues(ctx: ctx)
        let (val, _) = try evaluateSelectorExpr(
            checkedMsg,
            exprType: .string,
            span: ctx.currentRegionSpan,
            preseededVMValues: preseeded,
            ctx: &ctx
        )
        guard case .string(let message) = val else {
            throw LilaCompileError.comptimeError("compileError message must evaluate to a 'String'")
        }
        throw attachSpanIfMissing(.comptimeError(message), span: ctx.currentRegionSpan)
    }

    private static func attachSpanIfMissing(_ error: LilaCompileError, span: SourceSpan?) -> LilaCompileError {
        if error.span == nil, let span {
            return error.withSpan(span)
        }
        return error
    }

    // MARK: - Template Strictness Aggregation

    static func recordTemplateSpecializationStrictness(
        templateKey: String,
        displayName: String,
        annotations: LilaAnnotations,
        level: LilaStrictnessLevel,
        isSingleExprBody: Bool,
        isExempt: Bool,
        params: [LilaParam],
        paramUsage: [String: (read: Bool, mutated: Bool)],
        isMutatingMethod: Bool = false,
        objectName: String? = nil,
        requiresMutatingViaTypespec: Bool = false,
        ctx: CheckContext
    ) {
        if ctx.program.templateStrictnessAggregates[templateKey] == nil {
            ctx.program.templateStrictnessAggregates[templateKey] = TemplateStrictnessAggregate(
                displayName: displayName,
                annotations: annotations,
                level: level,
                isSingleExprBody: isSingleExprBody,
                isExempt: isExempt,
                paramNames: params.map(\.name),
                isMutatingMethod: isMutatingMethod,
                objectName: objectName,
                requiresMutatingViaTypespec: requiresMutatingViaTypespec,
                allowedWarnings: annotations.allowedWarnings.union(ctx.callable.allowedWarnings)
            )
            ctx.program.templateStrictnessOrder.append(templateKey)
        }
        var agg = ctx.program.templateStrictnessAggregates[templateKey]!
        agg.allowedWarnings = agg.allowedWarnings.union(ctx.callable.allowedWarnings)
        agg.specializationCount += 1
        for param in params {
            if let usage = paramUsage[param.name] {
                if usage.read {
                    agg.readParams.insert(param.name)
                }
                if usage.mutated {
                    agg.mutatedParams.insert(param.name)
                }
            }
        }
        if ctx.callable.methodMutatedSelf {
            agg.didMutateSelf = true
        }
        agg.usedEffects.formUnion(ctx.callable.usedEffects)
        agg.violatesPurity = agg.violatesPurity || ctx.callable.violatesPurity
        agg.invokedEffectAgnosticRequirement = agg.invokedEffectAgnosticRequirement || ctx.callable.invokedEffectAgnosticRequirement
        agg.sawAdaptingOperation = agg.sawAdaptingOperation
            || ctx.callable.sawAdaptingOperation
            || (ctx.program.adaptsTemplateMayAdapt[templateKey] ?? false)
        ctx.program.templateStrictnessAggregates[templateKey] = agg
    }

    static func finalizeTemplateStrictnessAggregates(
        program: ProgramCheckState,
        strictness: inout LilaStrictnessTracker
    ) {
        for key in program.templateStrictnessOrder {
            guard let agg = program.templateStrictnessAggregates[key], agg.specializationCount > 0 else {
                continue
            }
            for pName in agg.paramNames where !pName.hasPrefix("_") {
                if !agg.readParams.contains(pName) && !agg.mutatedParams.contains(pName) {
                    strictness.emitAggregatedUnusedParameter(
                        name: pName,
                        callable: agg.displayName,
                        level: agg.level,
                        allowedWarnings: agg.allowedWarnings
                    )
                }
            }
            if agg.isMutatingMethod, let objName = agg.objectName {
                let prefix = "\(objName)."
                let shortName = agg.displayName.hasPrefix(prefix)
                    ? String(agg.displayName.dropFirst(prefix.count))
                    : agg.displayName
                strictness.checkMutatingMethodSelfUsage(
                    methodName: shortName,
                    objectName: objName,
                    didMutateSelf: agg.didMutateSelf,
                    requiresMutatingViaTypespec: agg.requiresMutatingViaTypespec,
                    level: agg.level,
                    suppress: false,
                    allowedWarnings: agg.allowedWarnings
                )
            }
            strictness.checkCallableSideEffectStrictness(
                name: agg.displayName,
                annotations: agg.annotations,
                usedEffects: agg.usedEffects,
                violatesPurity: agg.violatesPurity,
                isSingleExprBody: agg.isSingleExprBody,
                isExempt: agg.isExempt,
                level: agg.level,
                suppress: false,
                suppressBroadWarning: agg.invokedEffectAgnosticRequirement,
                allowedWarnings: agg.allowedWarnings
            )
            strictness.checkAdaptsOperationWarning(
                annotations: agg.annotations,
                sawAdaptingOperation: agg.sawAdaptingOperation,
                level: agg.level,
                suppress: false,
                allowedWarnings: agg.allowedWarnings
            )
        }
    }
}
