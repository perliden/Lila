// EffectsAndAssignability.swift
//
// Public signature effective-visibility checks, side-effect/purity and
// assignability helpers, and synchronized object deadlock analysis for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: §3.1 Public Signature Effective-Visibility Verification

    static func verifyPublicSignatures(
        tree: LilaModuleTree,
        env: LilaTypeEnv,
        canonicalAliasTargets: [String: String]
    ) throws {
        let topScope = env.scopes[0]

        func checkType(
            _ type: LilaType,
            inDecl declName: String,
            required: EffectiveVisibility,
            ignoredTypeParams: Set<String> = []
        ) throws {
            switch type {
            case .custom(let typeName):
                if ignoredTypeParams.contains(typeName) {
                    return
                }
                if let info = env.symbolIndex?.visibility(forCanonical: typeName) ?? tree.declVisibilityMap[typeName] {
                    let typeEff = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)
                    if !tree.isEffectiveVisibility(typeEff, atLeastAsWideAs: required) {
                        throw LilaCompileError.publicSignatureExposesLessVisibleType(declaration: declName, type: typeName)
                    }
                }
            case .generic(let baseName, _):
                try checkType(.custom(baseName), inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                try type.forEachChild { try checkType($0, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
            default:
                try type.forEachChild { try checkType($0, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
            }
        }

        func checkTypespecRef(
            _ ref: LilaTypespecRef,
            inDecl declName: String,
            required: EffectiveVisibility,
            ignoredTypeParams: Set<String> = []
        ) throws {
            try checkType(.custom(ref.name), inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            for a in ref.typeArgs {
                try checkType(a, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
        }

        func associatedTypeNames(in expr: LilaTypespecExpr) -> Set<String> {
            switch expr {
            case .named:
                return []
            case .behavioral(let members):
                var names = Set<String>()
                for m in members {
                    if case .associatedType(let name, _) = m {
                        names.insert(name)
                    }
                }
                return names
            case .intersection(let l, let r), .union(let l, let r):
                return associatedTypeNames(in: l).union(associatedTypeNames(in: r))
            }
        }

        func checkTypespecExpr(
            _ expr: LilaTypespecExpr,
            inDecl declName: String,
            required: EffectiveVisibility,
            ignoredTypeParams: Set<String> = []
        ) throws {
            switch expr {
            case .named(let name, let args):
                try checkType(.custom(name), inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                for a in args {
                    try checkType(a, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                }
            case .behavioral(let members):
                for m in members {
                    switch m {
                    case .associatedType(_, let c):
                        if let c { try checkTypespecExpr(c, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
                    case .field(_, _, let t):
                        try checkType(t, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                    case .method(_, _, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
                        try checkType(ret, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                    case .operatorReq(_, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
                        try checkType(ret, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                    }
                }
            case .intersection(let l, let r), .union(let l, let r):
                try checkTypespecExpr(l, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                try checkTypespecExpr(r, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
        }

        func checkTypeParams(
            _ params: [LilaTypeParam],
            inDecl declName: String,
            required: EffectiveVisibility,
            ignoredTypeParams: Set<String>
        ) throws {
            for tp in params {
                if let c = tp.constraint {
                    try checkTypespecExpr(c, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                }
                if let ct = tp.comptimeType {
                    try checkType(ct, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                }
            }
        }

        let visibilityEntries = env.symbolIndex?.allPublicOrPrivateVisibilityEntries()
            ?? tree.declVisibilityMap.compactMap { ($0.value.visibility == .public || $0.value.visibility == .private) ? ($0.key, $0.value) : nil }
        for (canon, info) in visibilityEntries {
            let req = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)

            if let fn = topScope.functions[canon] {
                let ignored = Set(fn.typeParams.map(\.name))
                try checkTypeParams(fn.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                for p in fn.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                try checkType(fn.returnType, inDecl: canon, required: req, ignoredTypeParams: ignored)
            } else if let binding = topScope.variables[canon] {
                try checkType(binding.type, inDecl: canon, required: req)
            } else if let st = topScope.structs[canon] {
                let ignored = Set(st.typeParams.map(\.name))
                try checkTypeParams(st.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                for c in st.conformances { try checkTypespecRef(c, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                for f in st.fields { try checkType(f.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
            } else if let u = topScope.unions[canon] {
                let ignored = Set(u.typeParams.map(\.name)).union(u.associatedTypes.keys)
                try checkTypeParams(u.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                for c in u.conformances { try checkTypespecRef(c, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                for (_, assocT) in u.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
                for v in u.variants {
                    for f in v.fields { try checkType(f.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                }
                for m in u.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                    try checkType(m.returnType, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
                for op in u.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                    try checkType(op.returnType, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
            } else if let obj = topScope.objects[canon] {
                let ignored = Set(obj.typeParams.map(\.name)).union(obj.associatedTypes.keys)
                try checkTypeParams(obj.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                for c in obj.conformances { try checkTypespecRef(c, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                for (_, assocT) in obj.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
                for f in obj.fields where f.visibility == .public {
                    try checkType(f.type, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
                if let initDef = obj.initializer, initDef.visibility == .public {
                    for p in initDef.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                }
                for m in obj.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                    try checkType(m.returnType, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
                for op in obj.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req, ignoredTypeParams: ignored) }
                    try checkType(op.returnType, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
            } else if let nt = topScope.newtypes[canon] {
                try checkType(nt.immediateUnderlying, inDecl: canon, required: req)
                for c in nt.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
            } else if let ts = topScope.typespecs[canon] {
                var ignored = Set(ts.typeParams.map(\.name))
                if let body = ts.body {
                    ignored.formUnion(associatedTypeNames(in: body))
                }
                try checkTypeParams(ts.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                if let permitted = ts.permittedTypes {
                    for pName in permitted { try checkType(.custom(pName), inDecl: canon, required: req, ignoredTypeParams: ignored) }
                }
                if let body = ts.body {
                    try checkTypespecExpr(body, inDecl: canon, required: req, ignoredTypeParams: ignored)
                }
            } else if let aliasType = topScope.typeAliases[canon] {
                try checkType(aliasType, inDecl: canon, required: req)
            } else if let ga = topScope.genericAliases[canon] {
                let ignored = Set(ga.typeParams.map(\.name))
                try checkTypeParams(ga.typeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                try checkType(ga.target, inDecl: canon, required: req, ignoredTypeParams: ignored)
            } else if let tsTarget = topScope.typespecAliases[canon] {
                try checkType(.custom(tsTarget), inDecl: canon, required: req)
            } else if topScope.functionAliases[canon] != nil, let targetCanon = canonicalAliasTargets[canon] {
                try checkType(.custom(targetCanon), inDecl: canon, required: req)
            } else if let gfa = topScope.genericFunctionAliases[canon] {
                let ignored = Set(gfa.aliasTypeParams.map(\.name))
                try checkType(.custom(gfa.targetFunction.canonicalName), inDecl: canon, required: req, ignoredTypeParams: ignored)
                try checkTypeParams(gfa.aliasTypeParams, inDecl: canon, required: req, ignoredTypeParams: ignored)
                for ta in gfa.targetTypeArgs {
                    if case .constant(.function(let fnCanon)) = ta {
                        try checkType(.custom(fnCanon), inDecl: canon, required: req, ignoredTypeParams: ignored)
                    } else {
                        try checkType(ta, inDecl: canon, required: req, ignoredTypeParams: ignored)
                    }
                }
            }
        }
    }

    // MARK: Side-Effect, Purity & Type Assignability Helpers

    static func isTypeAssignable(_ actual: LilaType, to expected: LilaType) -> Bool {
        if actual == expected { return true }
        if case .function(let aParams, let aRet, let aEffects, let aPure) = actual,
           case .function(let eParams, let eRet, let eEffects, let ePure) = expected {
            guard aParams.count == eParams.count else { return false }
            for (ap, ep) in zip(aParams, eParams) {
                if !isTypeAssignable(ep, to: ap) { return false }
            }
            guard isTypeAssignable(aRet, to: eRet) else { return false }
            return aEffects.isSubset(of: eEffects) && (!ePure || aPure)
        }
        if case .invocation(let aRet, let aEffects, let aPure) = actual,
           case .invocation(let eRet, let eEffects, let ePure) = expected {
            guard isTypeAssignable(aRet, to: eRet) else { return false }
            return aEffects.isSubset(of: eEffects) && (!ePure || aPure)
        }
        if case .pointer(let aKind, let aPointee) = actual,
           case .pointer(let eKind, let ePointee) = expected,
           aKind == eKind {
            return isTypeAssignable(aPointee, to: ePointee)
        }
        return false
    }

    static func checkImplicitNewtypeConversion(
        from actual: LilaType,
        to expected: LilaType,
        ctx: inout CheckContext
    ) throws {
        switch LilaStrictnessTracker.implicitNewtypeConversionSeverity(for: ctx.callable.strictness) {
        case .off:
            return
        case .warning:
            ctx.program.strictness.recordImplicitNewtypeConversionWarning(
                from: actual.descriptionName,
                to: expected.descriptionName,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
        case .error:
            throw LilaCompileError.strictnessImplicitNewtypeConversion(
                from: actual.descriptionName,
                to: expected.descriptionName
            )
        }
    }

    static func checkTypeAssignableOrImplicitNewtype(
        actual: LilaType,
        expected: LilaType,
        ctx: inout CheckContext
    ) throws {
        if isTypeAssignable(actual, to: expected) {
            return
        }
        if ctx.program.env.isImmediateNewtypeConversion(from: actual, to: expected) {
            try checkImplicitNewtypeConversion(from: actual, to: expected, ctx: &ctx)
            return
        }
        throw LilaCompileError.typeMismatch(
            expected: expected.descriptionName,
            actual: actual.descriptionName
        )
    }

    static func containsComptimeOnlyType(_ type: LilaType) -> Bool {
        if case .reflectDescriptor = type { return true }
        return type.anyChild(containsComptimeOnlyType)
    }

    static func forbidComptimeOnlyTypeAtRuntime(
        _ type: LilaType,
        contextDesc: String,
        allowComptimeOnly: Bool = false
    ) throws {
        if !allowComptimeOnly && containsComptimeOnlyType(type) {
            throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                "compile-time reflection type '\(type.descriptionName)' cannot be used in \(contextDesc)"
            )
        }
    }

    static func validateAnnotations(
        _ annotations: LilaAnnotations,
        context: String,
        isComptime: Bool = false,
        isMutating: Bool = false,
        allowLifetime: Bool = false
    ) throws {
        if !allowLifetime, annotations.lifetime != nil {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' is only valid on functions and methods, not \(context)"
            )
        }
        if isComptime, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.invalidAnnotation(
                "compile-time function '\(context)' cannot declare '@sideEffects(\(se.description))'"
            )
        }
        if annotations.isPure, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.invalidAnnotation(
                "\(context) cannot combine '@pure' with '@sideEffects(\(se.description))'"
            )
        }
        if isMutating && annotations.isPure {
            throw LilaCompileError.pureViolation(reason: "mutating method '\(context)' cannot be marked '@pure'")
        }
    }

    static func validateLifetimeAnnotation(
        _ annotations: LilaAnnotations,
        params: [LilaParam],
        isMethod: Bool,
        isMutating: Bool,
        selfIsLocal: Bool = false,
        returnType: LilaType,
        callableName: String,
        ctx: CheckContext
    ) throws {
        guard let lifetime = annotations.lifetime else { return }
        if !containsLocalType(returnType, ctx: ctx),
           returnType != .localComposite(.selfType) {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' on '\(callableName)' requires a 'local' return type, found '\(returnType.descriptionName)'"
            )
        }
        let returnIsMutable = containsMutableLocal(returnType, ctx: ctx)
        if lifetime.contains(where: { $0.isImmortal }) {
            guard lifetime.count == 1 else {
                throw LilaCompileError.invalidAnnotation(
                    "'immortal' in '@lifetime(...)' on '\(callableName)' cannot be combined with other sources"
                )
            }
            if returnIsMutable {
                throw LilaCompileError.pointerError("'@lifetime(immortal)' on '\(callableName)' cannot return mutable local view '\(returnType.descriptionName)'"
                )
            }
            return
        }
        for src in lifetime {
            var sourceIsMutable = src.isMutable
            if src.paramName == "self" {
                guard isMethod else {
                    throw LilaCompileError.invalidAnnotation(
                        "'@lifetime(\(src.description))' is only valid on object or union methods, not '\(callableName)'"
                    )
                }
                if src.isCopy {
                    let selfIsPotentiallyLocal = selfIsLocal || (ctx.callable.selfType.map { containsLocalType($0, ctx: ctx) } ?? false)
                    guard selfIsPotentiallyLocal else {
                        throw LilaCompileError.pointerError("'@lifetime(copy self)' on '\(callableName)' is only valid on a 'local' type"
                        )
                    }
                    sourceIsMutable = isMutating && (ctx.callable.selfType.map { containsMutableLocal($0, ctx: ctx) } ?? true)
                } else if src.isMutable && !isMutating {
                    throw LilaCompileError.pointerError("'@lifetime(mut self)' on '\(callableName)' requires a 'mutating fn'"
                    )
                }
            } else {
                guard let param = params.first(where: { $0.name == src.paramName }) else {
                    throw LilaCompileError.invalidAnnotation(
                        "'@lifetime(...)' on '\(callableName)' references unknown parameter '\(src.paramName)'"
                    )
                }
                if let pk = param.type.pointerKind, pk == .multiple(isMutable: true) {
                    throw LilaCompileError.pointerError("'@lifetime(...)' on '\(callableName)' cannot reference '\(pk.modifierDescription)' parameter '\(src.paramName)'"
                    )
                }
                let paramIsMutable: Bool = {
                    if param.isMutable { return true }
                    if let pk = param.type.pointerKind, pk.isMutable { return true }
                    return containsMutableLocal(param.type, ctx: ctx)
                }()
                if src.isCopy {
                    let isLocalParam = containsLocalType(param.type, ctx: ctx)
                    guard isLocalParam else {
                        throw LilaCompileError.pointerError("'@lifetime(copy \(src.paramName))' on '\(callableName)' requires '\(src.paramName)' to have a 'view' or 'mut' local borrow type"
                        )
                    }
                    sourceIsMutable = containsMutableLocal(param.type, ctx: ctx)
                } else if src.isMutable {
                    guard paramIsMutable else {
                        throw LilaCompileError.pointerError("'@lifetime(mut \(src.paramName))' on '\(callableName)' requires a mutable pointer or 'var' local view parameter"
                        )
                    }
                }
            }
            if returnIsMutable && !sourceIsMutable {
                let errMsg = src.isCopy
                    ? "'@lifetime(copy \(src.paramName))' on '\(callableName)' requires '\(src.paramName)' to be a mutable local type when returning a mutable local view"
                    : "'@lifetime(\(src.paramName))' on '\(callableName)' must be '@lifetime(mut \(src.paramName))' when returning a mutable local view"
                throw LilaCompileError.pointerError(errMsg)
            }
        }
    }

    static func validateAndResolveObjectMemberEffects(
        annotations: LilaAnnotations,
        objectName: String,
        memberName: String,
        objectDefault: LilaEffectSet,
        objectIsPure: Bool,
        isMutating: Bool = false,
        allowLifetime: Bool = false
    ) throws -> (effects: LilaEffectSet, isPure: Bool) {
        try EffectContractValidator.validateMemberEffects(
            annotations: annotations,
            objectName: objectName,
            memberName: memberName,
            objectDefault: objectDefault,
            objectIsPure: objectIsPure,
            isMutating: isMutating,
            allowLifetime: allowLifetime
        )
    }

    static func requireEffects(
        _ required: LilaEffectSet,
        operation: String,
        enforceGlobalBorrowLocks: Bool = true,
        recordUsage: Bool = true,
        ctx: inout CheckContext
    ) throws {
        try EffectContractValidator.requireEffects(
            required,
            operation: operation,
            enforceGlobalBorrowLocks: enforceGlobalBorrowLocks,
            recordUsage: recordUsage,
            ctx: &ctx
        )
    }

    static func requirePureCall(
        calleeIsPure: Bool,
        operation: String,
        recordUsage: Bool = true,
        ctx: inout CheckContext
    ) throws {
        try EffectContractValidator.requirePureCall(
            calleeIsPure: calleeIsPure,
            operation: operation,
            recordUsage: recordUsage,
            ctx: &ctx
        )
    }

    static func noteCapturedPointerMutation(name: String, ctx: inout CheckContext) throws {
        if ctx.closureCapturedVarNames.contains(name) {
            ctx.callable.violatesPurity = true
            ctx.closureInferredImpure = true
            if ctx.callable.isPure {
                throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
            }
        }
    }

    static func checkVariableAccessEffects(
        name: String,
        depth: Int,
        binding: CheckedVarBinding,
        access: VariableAccessKind,
        ctx: inout CheckContext
    ) throws {
        try EffectContractValidator.checkVariableAccess(
            name: name,
            depth: depth,
            binding: binding,
            access: access,
            ctx: &ctx
        )
    }

    static func checkDirectCallableEffects(
        sig: CheckedFunctionSig,
        operation: String,
        pureOperation: String? = nil,
        ctx: inout CheckContext
    ) throws {
        let fnEff = effectiveEffects(for: sig)
        let fnKey = "func:\(sig.callGraphID)"
        let calleeIsPure = sig.annotations.isPure || sig.isComptime
        if fnKey == ctx.callable.key {
            try requireEffects(fnEff, operation: operation, recordUsage: false, ctx: &ctx)
            try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, recordUsage: false, ctx: &ctx)
            return
        }
        if sig.isUnannotatedWhereHelper, let helperUsage = ctx.program.unannotatedWhereHelperUsage[sig.callGraphID] {
            try requireEffects(fnEff, operation: operation, recordUsage: false, ctx: &ctx)
            try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, recordUsage: false, ctx: &ctx)
            ctx.callable.usedEffects.formUnion(helperUsage.usedEffects)
            if helperUsage.violatesPurity {
                ctx.callable.violatesPurity = true
            }
            return
        }
        try requireEffects(fnEff, operation: operation, ctx: &ctx)
        try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, ctx: &ctx)
    }

    // MARK: Multi-Pass Scope Resolution

    static func checkWhereCaptureAllowed(name: String, depth: Int, ctx: CheckContext) throws {
        if let guardInfo = ctx.whereCaptureGuard,
           depth > 0,
           depth < guardInfo.minAllowedScopeDepth,
           comptimeParamType(name, ctx: ctx) == nil {
            throw LilaCompileError.cannotCaptureLocalVariable(
                name: name,
                whereContext: guardInfo.enclosingDisplayName
            )
        }
    }


    // MARK: Synchronized Object Validation & Deadlock Analysis

    static func typeMentionsAny(
        _ type: LilaType,
        names: Set<String>,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .custom(let n):
            return names.contains(n) ? n : nil
        case .generic(let base, _):
            if names.contains(base) { return base }
            guard visited.insert(type).inserted else { return nil }
        default:
            break
        }
        var found: String? = nil
        type.forEachChild { child in
            if found == nil {
                found = typeMentionsAny(child, names: names, visited: &visited)
            }
        }
        return found
    }

    static func containsSynchronizedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var walker = NominalCycleWalker(env: env)
        return walker.search(type) { current, info in
            switch current {
            case .custom, .generic:
                var children: [LilaType] = []
                if case .generic(let baseName, let args) = current,
                   (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
                   let elem = args.first {
                    children.append(elem)
                }
                switch info {
                case .alias(let aliasT):
                    children.append(aliasT)
                case .newtype(_, let baseRuntimeType):
                    children.append(baseRuntimeType)
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized { return .stop(true) }
                    children.append(contentsOf: fieldTypes)
                case .activeTypeParam, .none:
                    break
                }
                return .descend(children)
            case .buffer(let elem):
                return .descend([elem])
            case .pointer(let kind, let pointee):
                if case .sync = kind { return .stop(true) }
                return .descend([pointee])
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return .descend([ret])
            default:
                return .skip
            }
        } ?? false
    }

    static func privateWhereTypeNames(in ws: LilaTypeScope) -> Set<String> {
        Set(ws.structs.keys)
            .union(ws.unions.keys)
            .union(ws.objects.keys)
            .union(ws.newtypes.keys)
            .union(ws.typeAliases.keys)
            .union(ws.genericAliases.keys)
    }

    static func validateObjectWhereVisibilityAndInitRules(
        objectName: String,
        privateWhereTypes: Set<String>,
        associatedTypes: [(name: String, type: LilaType)],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl]
    ) throws {
        guard !privateWhereTypes.isEmpty else { return }
        func checkNonIsolatedSig(_ t: LilaType, memberDesc: String) throws {
            var v = Set<LilaType>()
            if let hit = typeMentionsAny(t, names: privateWhereTypes, visited: &v) {
                throw LilaCompileError.pointerError(
                    "signature '\(memberDesc)' of object '\(objectName)' cannot expose private type '\(hit)' declared in 'where'"
                )
            }
        }
        for (assocName, assocType) in associatedTypes {
            try checkNonIsolatedSig(assocType, memberDesc: "type \(assocName)")
        }
        for f in fields where f.visibility == .public {
            try checkNonIsolatedSig(f.type, memberDesc: "field \(f.name)")
        }
        if initializer == nil {
            for f in fields {
                var v = Set<LilaType>()
                if let hit = typeMentionsAny(f.type, names: privateWhereTypes, visited: &v) {
                    throw LilaCompileError.pointerError(
                        "object '\(objectName)' declares field '\(f.name)' referencing 'where'-declared type '\(hit)' and must declare an explicit 'fn init'"
                    )
                }
            }
        }
        if let initDef = initializer {
            for p in initDef.params {
                try checkNonIsolatedSig(p.type, memberDesc: "init(\(p.name))")
            }
        }
        for m in methods where m.visibility != .isolated {
            for p in m.params {
                try checkNonIsolatedSig(p.type, memberDesc: "fn \(m.name)(\(p.name))")
            }
            try checkNonIsolatedSig(m.returnType, memberDesc: "fn \(m.name) return type")
        }
        for op in operators {
            for p in op.params {
                try checkNonIsolatedSig(p.type, memberDesc: "operator \(op.op.rawValue)(\(p.name))")
            }
            try checkNonIsolatedSig(op.returnType, memberDesc: "operator \(op.op.rawValue) return type")
        }
    }

    static func validateIsolatedObjectLinkRules(
        objectName: String,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        associatedTypes: [(name: String, type: LilaType)],
        ctx: CheckContext
    ) throws {
        func checkNoLink(_ t: LilaType, memberDesc: String) throws {
            if let hit = containsLinkPtr(t, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "signature '\(memberDesc)' of isolated object '\(objectName)' cannot expose '\(hit)' ('multiple mut ptr')"
                )
            }
        }
        for (assocName, assocType) in associatedTypes {
            try checkNoLink(assocType, memberDesc: "type \(assocName)")
        }
        for f in fields where f.visibility == .public {
            try checkNoLink(f.type, memberDesc: "field \(f.name)")
        }
        if initializer == nil {
            for f in fields {
                if let hit = containsLinkPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "isolated object '\(objectName)' declares field '\(f.name)' containing '\(hit)' and must declare an explicit 'fn init'"
                    )
                }
            }
        }
        if let initDef = initializer {
            for p in initDef.params {
                try checkNoLink(p.type, memberDesc: "init(\(p.name))")
            }
        }
        for m in methods where m.visibility != .isolated {
            for p in m.params {
                try checkNoLink(p.type, memberDesc: "fn \(m.name)(\(p.name))")
            }
            try checkNoLink(m.returnType, memberDesc: "fn \(m.name) return type")
        }
        for op in operators {
            for p in op.params {
                try checkNoLink(p.type, memberDesc: "operator \(op.op.rawValue)(\(p.name))")
            }
            try checkNoLink(op.returnType, memberDesc: "operator \(op.op.rawValue) return type")
        }
    }

    static func validateSynchronizedMethodNoBorrows(
        objectName: String,
        method: LilaObjectMethod,
        ctx: CheckContext
    ) throws {
        if method.annotations.lifetime != nil {
            throw LilaCompileError.synchronizedObjectError(
                "method '\(objectName).\(method.name)' of synchronized object cannot declare '@lifetime(...)'"
            )
        }
        if containsLocalType(method.returnType, ctx: ctx) || method.returnType == .localComposite(.selfType) {
            throw LilaCompileError.synchronizedObjectError(
                "method '\(objectName).\(method.name)' of synchronized object cannot return borrowed or local type '\(method.returnType.descriptionName)'"
            )
        }
    }

    static func validateRestrictedObjectMemberVisibility(
        objectName: String,
        isIsolated: Bool,
        isSynchronized: Bool,
        memberDesc: String,
        visibility: LilaVisibility,
        allowedVisibilities: Set<LilaVisibility>,
        reason: String
    ) throws {
        guard isIsolated || isSynchronized else { return }
        guard !allowedVisibilities.contains(visibility) else { return }
        let kindName = isSynchronized ? "synchronized object" : "isolated object"
        let msg = "\(memberDesc) in \(kindName) '\(objectName)' cannot be '\(visibility.displayName)' (\(reason))"
        throw isSynchronized
            ? LilaCompileError.synchronizedObjectError(msg)
            : LilaCompileError.isolationError(msg)
    }

    static func validateRestrictedObjectPublicLetFields(
        objectName: String,
        isIsolated: Bool,
        isSynchronized: Bool,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        guard isIsolated || isSynchronized else { return }
        for field in fields where field.visibility == .public {
            if field.isMutable {
                let kindName = isSynchronized ? "synchronized object" : "isolated object"
                let msg = "public field '\(objectName).\(field.name)' in \(kindName) must be 'let', not 'var'"
                throw isSynchronized
                    ? LilaCompileError.synchronizedObjectError(msg)
                    : LilaCompileError.isolationError(msg)
            }
            if !isFrozenType(
                field.type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            ) {
                let kindName = isSynchronized ? "synchronized object" : "isolated object"
                let msg = "public let field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' in \(kindName) must satisfy 'Frozen' (deeply immutable and thread-transferable)"
                throw isSynchronized
                    ? LilaCompileError.synchronizedObjectError(msg)
                    : LilaCompileError.isolationError(msg)
            }
        }
    }

    static func validateSynchronizedObjectFields(
        objectName: String,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        for field in fields {
            if let syncHit = containsSyncPtr(field.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain '\(syncHit)' inside a 'synchronized object'"
                )
            }
            if !satisfiesNoDeinit(field.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' is not allowed in a synchronized object: type must satisfy 'NoDeinit'"
                )
            }
        }
        try validateRestrictedObjectPublicLetFields(
            objectName: objectName,
            isIsolated: false,
            isSynchronized: true,
            fields: fields,
            ctx: ctx
        )
    }

    static func verifySynchronizedDeadlockFreedom(env: LilaTypeEnv) throws {
        let tracker = env.syncCallGraph
        for rootKey in tracker.syncContextNodes.sorted() {
            var visited = Set<String>([rootKey])
            var queue: [[String]] = [[rootKey]]
            var head = 0
            while head < queue.count {
                let path = queue[head]
                head += 1
                let current = path[path.count - 1]
                if let reason = tracker.directViolations[current] {
                    let rootName = tracker.displayNames[rootKey] ?? rootKey
                    if path.count == 1 {
                        throw LilaCompileError.synchronizedObjectError(
                            "synchronized context '\(rootName)' \(reason)"
                        )
                    } else {
                        let chain = path.map { tracker.displayNames[$0] ?? $0 }.joined(separator: " -> ")
                        throw LilaCompileError.synchronizedObjectError(
                            "synchronized context '\(rootName)' transitively \(reason) via \(chain)"
                        )
                    }
                }
                let neighbors = tracker.edges[current]?.sorted() ?? []
                for next in neighbors where visited.insert(next).inserted {
                    queue.append(path + [next])
                }
            }
        }
    }

}
