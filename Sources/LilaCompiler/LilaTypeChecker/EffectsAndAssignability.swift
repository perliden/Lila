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

        func checkType(_ type: LilaType, inDecl declName: String, required: EffectiveVisibility) throws {
            switch type {
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .selfType, .constant, .reflectDescriptor, .inferred:
                return
            case .buffer(let elem):
                try checkType(elem, inDecl: declName, required: required)
            case .pointer(_, let pointee):
                try checkType(pointee, inDecl: declName, required: required)
            case .localComposite(let inner):
                try checkType(inner, inDecl: declName, required: required)
            case .associated(let base, _):
                try checkType(base, inDecl: declName, required: required)
            case .function(let params, let ret, _, _):
                for p in params { try checkType(p, inDecl: declName, required: required) }
                try checkType(ret, inDecl: declName, required: required)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                try checkType(ret, inDecl: declName, required: required)
            case .custom(let typeName):
                if let info = tree.declVisibilityMap[typeName] {
                    let typeEff = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)
                    if !tree.isEffectiveVisibility(typeEff, atLeastAsWideAs: required) {
                        throw LilaCompileError.publicSignatureExposesLessVisibleType(declaration: declName, type: typeName)
                    }
                }
            case .generic(let baseName, let args):
                try checkType(.custom(baseName), inDecl: declName, required: required)
                for a in args {
                    try checkType(a, inDecl: declName, required: required)
                }
            }
        }

        func checkTypespecRef(_ ref: LilaTypespecRef, inDecl declName: String, required: EffectiveVisibility) throws {
            try checkType(.custom(ref.name), inDecl: declName, required: required)
            for a in ref.typeArgs {
                try checkType(a, inDecl: declName, required: required)
            }
        }

        func checkTypespecExpr(_ expr: LilaTypespecExpr, inDecl declName: String, required: EffectiveVisibility) throws {
            switch expr {
            case .named(let name, let args):
                try checkType(.custom(name), inDecl: declName, required: required)
                for a in args {
                    try checkType(a, inDecl: declName, required: required)
                }
            case .behavioral(let members):
                for m in members {
                    switch m {
                    case .associatedType(_, let c):
                        if let c { try checkTypespecExpr(c, inDecl: declName, required: required) }
                    case .field(_, _, let t):
                        try checkType(t, inDecl: declName, required: required)
                    case .method(_, _, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required) }
                        try checkType(ret, inDecl: declName, required: required)
                    case .operatorReq(_, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required) }
                        try checkType(ret, inDecl: declName, required: required)
                    }
                }
            case .intersection(let l, let r), .union(let l, let r):
                try checkTypespecExpr(l, inDecl: declName, required: required)
                try checkTypespecExpr(r, inDecl: declName, required: required)
            }
        }

        func checkTypeParams(_ params: [LilaTypeParam], inDecl declName: String, required: EffectiveVisibility) throws {
            for tp in params {
                if let c = tp.constraint {
                    try checkTypespecExpr(c, inDecl: declName, required: required)
                }
                if let ct = tp.comptimeType {
                    try checkType(ct, inDecl: declName, required: required)
                }
            }
        }

        for (canon, info) in tree.declVisibilityMap where info.visibility == .public || info.visibility == .private {
            let req = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)

            if let fn = topScope.functions[canon] {
                try checkTypeParams(fn.typeParams, inDecl: canon, required: req)
                for p in fn.params { try checkType(p.type, inDecl: canon, required: req) }
                try checkType(fn.returnType, inDecl: canon, required: req)
            } else if let binding = topScope.variables[canon] {
                try checkType(binding.type, inDecl: canon, required: req)
            } else if let st = topScope.structs[canon] {
                try checkTypeParams(st.typeParams, inDecl: canon, required: req)
                for c in st.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for f in st.fields { try checkType(f.type, inDecl: canon, required: req) }
            } else if let u = topScope.unions[canon] {
                try checkTypeParams(u.typeParams, inDecl: canon, required: req)
                for c in u.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for (_, assocT) in u.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req)
                }
                for v in u.variants {
                    for f in v.fields { try checkType(f.type, inDecl: canon, required: req) }
                }
                for m in u.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(m.returnType, inDecl: canon, required: req)
                }
                for op in u.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(op.returnType, inDecl: canon, required: req)
                }
            } else if let obj = topScope.objects[canon] {
                try checkTypeParams(obj.typeParams, inDecl: canon, required: req)
                for c in obj.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for (_, assocT) in obj.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req)
                }
                for f in obj.fields where f.visibility == .public {
                    try checkType(f.type, inDecl: canon, required: req)
                }
                if let initDef = obj.initializer, initDef.visibility == .public {
                    for p in initDef.params { try checkType(p.type, inDecl: canon, required: req) }
                }
                for m in obj.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(m.returnType, inDecl: canon, required: req)
                }
                for op in obj.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(op.returnType, inDecl: canon, required: req)
                }
            } else if let nt = topScope.newtypes[canon] {
                try checkType(nt.immediateUnderlying, inDecl: canon, required: req)
                for c in nt.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
            } else if let ts = topScope.typespecs[canon] {
                try checkTypeParams(ts.typeParams, inDecl: canon, required: req)
                if let permitted = ts.permittedTypes {
                    for pName in permitted { try checkType(.custom(pName), inDecl: canon, required: req) }
                }
                if let body = ts.body {
                    try checkTypespecExpr(body, inDecl: canon, required: req)
                }
            } else if let aliasType = topScope.typeAliases[canon] {
                try checkType(aliasType, inDecl: canon, required: req)
            } else if let ga = topScope.genericAliases[canon] {
                try checkTypeParams(ga.typeParams, inDecl: canon, required: req)
                try checkType(ga.target, inDecl: canon, required: req)
            } else if let tsTarget = topScope.typespecAliases[canon] {
                try checkType(.custom(tsTarget), inDecl: canon, required: req)
            } else if topScope.functionAliases[canon] != nil, let targetCanon = canonicalAliasTargets[canon] {
                try checkType(.custom(targetCanon), inDecl: canon, required: req)
            } else if let gfa = topScope.genericFunctionAliases[canon] {
                try checkType(.custom(gfa.targetFunction.canonicalName), inDecl: canon, required: req)
                try checkTypeParams(gfa.aliasTypeParams, inDecl: canon, required: req)
                for ta in gfa.targetTypeArgs {
                    if case .constant(.function(let fnCanon)) = ta {
                        try checkType(.custom(fnCanon), inDecl: canon, required: req)
                    } else {
                        try checkType(ta, inDecl: canon, required: req)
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
        switch LilaStrictnessTracker.implicitNewtypeConversionSeverity(for: ctx.currentStrictness) {
        case .off:
            return
        case .warning:
            ctx.strictness.recordImplicitNewtypeConversionWarning(
                from: actual.descriptionName,
                to: expected.descriptionName,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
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
        if ctx.env.isImmediateNewtypeConversion(from: actual, to: expected) {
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
        if !containsLocalType(returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
           returnType != .localComposite(.selfType) {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' on '\(callableName)' requires a 'local' return type, found '\(returnType.descriptionName)'"
            )
        }
        let returnIsMutable = containsLocalMutPtr(returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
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
                    guard selfIsLocal else {
                        throw LilaCompileError.pointerError("'@lifetime(copy self)' on '\(callableName)' is only valid on a 'local' type"
                        )
                    }
                    sourceIsMutable = isMutating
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
                    return containsLocalMutPtr(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                }()
                if src.isCopy {
                    let isLocalParam = containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                    guard isLocalParam else {
                        throw LilaCompileError.pointerError("'@lifetime(copy \(src.paramName))' on '\(callableName)' requires '\(src.paramName)' to have a 'view' or 'mut' local borrow type"
                        )
                    }
                    sourceIsMutable = paramIsMutable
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
        try validateAnnotations(
            annotations,
            context: "\(objectName).\(memberName)",
            isMutating: isMutating || (objectIsPure && isMutating),
            allowLifetime: allowLifetime
        )
        if objectIsPure && isMutating {
            throw LilaCompileError.pureViolation(reason: "mutating method '\(objectName).\(memberName)' is not allowed on '@pure' object")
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

    static func requireEffects(
        _ required: LilaEffectSet,
        operation: String,
        enforceGlobalBorrowLocks: Bool = true,
        ctx: CheckContext
    ) throws {
        if ctx.isInComptimeContext {
            if required != .none {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "\(operation) performs '\(required.description)' which is not allowed at compile time"
                )
            }
            return
        }
        if ctx.currentIsPure && required != .none {
            throw LilaCompileError.pureViolation(reason: "cannot perform '\(required.description)' via \(operation)")
        }
        guard required.isSubset(of: ctx.currentAllowedEffects) else {
            throw LilaCompileError.sideEffectNotPermitted(
                operation: operation,
                required: required.description,
                allowed: ctx.currentAllowedEffects.description
            )
        }
        if enforceGlobalBorrowLocks {
            try checkMutableGlobalLocksForCall(calleeEffects: required, ctx: ctx)
        }
    }

    static func requirePureCall(calleeIsPure: Bool, operation: String, ctx: inout CheckContext) throws {
        if ctx.currentIsPure && !calleeIsPure {
            throw LilaCompileError.pureViolation(reason: "pure function cannot call non-pure \(operation)")
        }
        if !calleeIsPure {
            ctx.closureInferredImpure = true
        }
    }

    static func noteCapturedPointerMutation(name: String, ctx: inout CheckContext) throws {
        if ctx.closureCapturedVarNames.contains(name) {
            if ctx.currentIsPure {
                throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
            }
            ctx.closureInferredImpure = true
        }
    }

    static func checkVariableAccessEffects(
        name: String,
        depth: Int,
        binding: CheckedVarBinding,
        isWrite: Bool,
        ctx: CheckContext
    ) throws {
        if depth == 0 && binding.isMutable {
            let verb = isWrite ? "modify" : "read"
            if ctx.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "cannot \(verb) mutable global variable '\(name)' at compile time"
                )
            }
            if ctx.currentReturnType != nil {
                try requireEffects(
                    LilaEffectSet(effects: [.state]),
                    operation: "\(isWrite ? "modifying" : "reading") mutable global variable '\(name)'",
                    enforceGlobalBorrowLocks: false,
                    ctx: ctx
                )
            }
        }
        if isWrite && ctx.currentIsPure,
           let paramDepth = ctx.currentParamScopeDepth,
           depth == paramDepth,
           ctx.currentParamNames.contains(name) {
            throw LilaCompileError.pureViolation(reason: "pure function cannot modify parameter '\(name)'")
        }
        if isWrite && ctx.currentIsPure && ctx.closureCapturedVarNames.contains(name) {
            throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
        }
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
        case .generic(let base, let args):
            if names.contains(base) { return base }
            guard visited.insert(type).inserted else { return nil }
            for a in args {
                if let hit = typeMentionsAny(a, names: names, visited: &visited) { return hit }
            }
            return nil
        case .pointer(_, let inner), .buffer(let inner), .localComposite(let inner):
            return typeMentionsAny(inner, names: names, visited: &visited)
        case .function(let params, let ret, _, _):
            for p in params {
                if let hit = typeMentionsAny(p, names: names, visited: &visited) { return hit }
            }
            return typeMentionsAny(ret, names: names, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return typeMentionsAny(ret, names: names, visited: &visited)
        case .associated(let base, _):
            return typeMentionsAny(base, names: names, visited: &visited)
        default:
            return nil
        }
    }

    static func containsSynchronizedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsSynchronizedObject(type, env: env, visited: &visited)
    }

    static func containsSynchronizedObject(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .custom, .generic:
            guard visited.insert(type).inserted else { return false }
            if case .generic(let baseName, let args) = type,
               (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
               let elem = args.first,
               containsSynchronizedObject(elem, env: env, visited: &visited) {
                return true
            }
            switch resolveNominalInfo(type, env: env) {
            case .alias(let aliasT):
                return containsSynchronizedObject(aliasT, env: env, visited: &visited)
            case .newtype(let baseRuntimeType):
                return containsSynchronizedObject(baseRuntimeType, env: env, visited: &visited)
            case .nominal(let flags, let fieldTypes):
                if flags.isSynchronized { return true }
                return fieldTypes.contains { containsSynchronizedObject($0, env: env, visited: &visited) }
            case .activeTypeParam, .none:
                return false
            }
        case .buffer(let elem):
            return containsSynchronizedObject(elem, env: env, visited: &visited)
        case .pointer(let kind, let pointee):
            if case .sync = kind { return true }
            return containsSynchronizedObject(pointee, env: env, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsSynchronizedObject(ret, env: env, visited: &visited)
        default:
            return false
        }
    }

    static func ensureIsolatedPtrAllowedInContext(
        _ type: LilaType,
        contextDesc: String,
        ctx: CheckContext
    ) throws {
        guard ctx.currentIsolatedObjectName == nil && !ctx.isCheckingConfinedGenericContainer && ctx.activeTypeParams.isEmpty else {
            return
        }
        if let hit = containsIsolatedPtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "'\(type.descriptionName)' (containing '\(hit)') is confined to an 'isolated object' and cannot be used in \(contextDesc)"
            )
        }
    }

    static func forbidIsolatedPtrEverywhere(
        _ type: LilaType,
        contextDesc: String,
        ctx: CheckContext
    ) throws {
        if let hit = containsIsolatedPtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "'\(type.descriptionName)' (containing '\(hit)') is confined to an 'isolated object' and cannot cross \(contextDesc)"
            )
        }
    }

    static func validateSynchronizedObjectFields(
        objectName: String,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        for field in fields {
            if containsIsolatedObject(field.type, env: ctx.env) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain an 'isolated object' inside a 'synchronized object' in v1"
                )
            }
            if let hit = containsIsolatedPtr(field.type, ctx: ctx) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' cannot contain '\(hit)' inside a 'synchronized object'"
                )
            }
            if let syncHit = containsSyncPtr(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain '\(syncHit)' inside a 'synchronized object'"
                )
            }
            if !satisfiesNoDeinit(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' is not allowed in a synchronized object: type must satisfy 'NoDeinit'"
                )
            }
            if field.visibility == .private || field.visibility == .public {
                if !isFrozenType(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    let visStr = (field.visibility == .public) ? "public let" : "private let"
                    throw LilaCompileError.synchronizedObjectError(
                        "\(visStr) field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' must satisfy 'Frozen' (deeply immutable and thread-transferable)"
                    )
                }
            }
        }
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
