// EffectsAndAssignability.swift
//
// Public signature effective-visibility checks, side-effect/purity and
// assignability helpers, and synchronized object deadlock analysis for LilaTypeChecker.

import Foundation

private struct PublicSignatureVisibilityChecker {
    let tree: LilaModuleTree
    let env: LilaTypeEnv
    let topScope: LilaTypeScope
    let canonicalAliasTargets: [String: String]

    func verifyAllDeclarations() throws {
        let visibilityEntries: [(canonicalName: String, info: DeclVisibilityInfo)]
        if let symbolIndex = env.symbolIndex {
            let trustedFrozenStdlib = symbolIndex.frozenStdlibCanonicalNames
            visibilityEntries = symbolIndex.allPublicOrPrivateVisibilityEntries(
                excluding: trustedFrozenStdlib
            )
        } else {
            visibilityEntries = tree.declVisibilityMap
                .filter { $0.value.visibility == .public || $0.value.visibility == .private }
                .map { (canonicalName: $0.key, info: $0.value) }
                .sorted { $0.canonicalName < $1.canonicalName }
        }
        for (canon, info) in visibilityEntries {
            let required = tree.effectiveVisibility(
                owner: info.ownerModule,
                visibility: info.visibility,
                fileID: info.fileID
            )
            if let fn = topScope.functions[canon] {
                try checkFunction(fn, canon: canon, required: required)
            } else if let binding = topScope.variables[canon] {
                try checkType(binding.type, inDecl: canon, required: required)
            } else if let st = topScope.structs[canon] {
                try checkStruct(st, canon: canon, required: required)
            } else if let u = topScope.unions[canon] {
                try checkUnion(u, canon: canon, required: required)
            } else if let obj = topScope.objects[canon] {
                try checkObject(obj, canon: canon, required: required)
            } else if let nt = topScope.newtypes[canon] {
                try checkNewtype(nt, canon: canon, required: required)
            } else if let ts = topScope.typespecs[canon] {
                try checkTypespec(ts, canon: canon, required: required)
            } else if let aliasType = topScope.typeAliases[canon] {
                try checkType(aliasType, inDecl: canon, required: required)
            } else if let ga = topScope.genericAliases[canon] {
                try checkGenericAlias(ga, canon: canon, required: required)
            } else if let tsTarget = topScope.typespecAliases[canon] {
                try checkType(.custom(tsTarget), inDecl: canon, required: required)
            } else if topScope.functionAliases[canon] != nil, let targetCanon = canonicalAliasTargets[canon] {
                try checkType(.custom(targetCanon), inDecl: canon, required: required)
            } else if let gfa = topScope.genericFunctionAliases[canon] {
                try checkGenericFunctionAlias(gfa, canon: canon, required: required)
            }
        }
    }

    private func checkType(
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
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle:
            break
        case .pointer, .localComposite, .buffer, .function, .erasedClosure, .invocation, .threadHandle, .associated, .tuple:
            try type.forEachChild { try checkType($0, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams) }
        }
    }

    private func checkTypespecRef(
        _ ref: LilaTypespecRef,
        inDecl declName: String,
        required: EffectiveVisibility,
        ignoredTypeParams: Set<String> = []
    ) throws {
        try checkType(.custom(ref.name), inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
        for arg in ref.typeArgs {
            try checkType(arg, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
        }
    }

    private func associatedTypeNames(in expr: LilaTypespecExpr) -> Set<String> {
        switch expr {
        case .named, .callable:
            return []
        case .behavioral(let members):
            var names = Set<String>()
            for member in members {
                if case .associatedType(let name, _) = member {
                    names.insert(name)
                }
            }
            return names
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            return associatedTypeNames(in: lhs).union(associatedTypeNames(in: rhs))
        }
    }

    private func checkTypespecExpr(
        _ expr: LilaTypespecExpr,
        inDecl declName: String,
        required: EffectiveVisibility,
        ignoredTypeParams: Set<String> = []
    ) throws {
        switch expr {
        case .named(let name, let args):
            try checkType(.custom(name), inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            for arg in args {
                try checkType(arg, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
        case .behavioral(let members):
            for member in members {
                switch member {
                case .associatedType(_, let constraint):
                    if let constraint {
                        try checkTypespecExpr(constraint, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                    }
                case .field(_, _, let type):
                    try checkType(type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                case .method(_, _, _, _, let typeParams, let params, let returnType, _):
                    let methodIgnored = ignoredTypeParams.union(typeParams.map(\.name))
                    try checkTypeParams(typeParams, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                    for param in params {
                        try checkType(param.type, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                    }
                    try checkType(returnType, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                case .operatorReq(_, _, let params, let returnType, _):
                    for param in params {
                        try checkType(param.type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                    }
                    try checkType(returnType, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                case .staticConstant(_, let type):
                    try checkType(type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
                case .staticMethod(_, _, let typeParams, let params, let returnType, _):
                    let methodIgnored = ignoredTypeParams.union(typeParams.map(\.name))
                    try checkTypeParams(typeParams, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                    for param in params {
                        try checkType(param.type, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                    }
                    try checkType(returnType, inDecl: declName, required: required, ignoredTypeParams: methodIgnored)
                }
            }
        case .callable(_, _, let params, let returnType):
            for param in params {
                try checkType(param.type, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
            try checkType(returnType, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            try checkTypespecExpr(lhs, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            try checkTypespecExpr(rhs, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
        }
    }

    private func checkTypeParams(
        _ params: [LilaTypeParam],
        inDecl declName: String,
        required: EffectiveVisibility,
        ignoredTypeParams: Set<String>
    ) throws {
        for typeParam in params {
            if let constraint = typeParam.constraint {
                try checkTypespecExpr(constraint, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
            if let comptimeType = typeParam.comptimeType {
                try checkType(comptimeType, inDecl: declName, required: required, ignoredTypeParams: ignoredTypeParams)
            }
        }
    }

    private func checkFunction(_ fn: CheckedFunctionSig, canon: String, required: EffectiveVisibility) throws {
        let ignored = Set(fn.typeParams.map(\.name))
        try checkTypeParams(fn.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        for param in fn.params {
            try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        try checkType(fn.returnType, inDecl: canon, required: required, ignoredTypeParams: ignored)
    }

    private func checkStruct(_ st: CheckedStructDef, canon: String, required: EffectiveVisibility) throws {
        let ignored = Set(st.typeParams.map(\.name))
        try checkTypeParams(st.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        for conformance in st.conformances {
            try checkTypespecRef(conformance, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for field in st.fields {
            try checkType(field.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
    }

    private func checkUnion(_ union: CheckedUnionDef, canon: String, required: EffectiveVisibility) throws {
        let ignored = Set(union.typeParams.map(\.name)).union(union.associatedTypes.keys)
        try checkTypeParams(union.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        for conformance in union.conformances {
            try checkTypespecRef(conformance, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for (_, assocType) in union.associatedTypes {
            try checkType(assocType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for variant in union.variants {
            for field in variant.fields {
                try checkType(field.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
        }
        for method in union.rawMethods where method.visibility == .public {
            for param in method.params {
                try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
            try checkType(method.returnType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for op in union.rawOperators where op.visibility == .public {
            for param in op.params {
                try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
            try checkType(op.returnType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
    }

    private func checkObject(_ object: CheckedObjectDef, canon: String, required: EffectiveVisibility) throws {
        let ignored = Set(object.typeParams.map(\.name)).union(object.associatedTypes.keys)
        try checkTypeParams(object.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        for conformance in object.conformances {
            try checkTypespecRef(conformance, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for (_, assocType) in object.associatedTypes {
            try checkType(assocType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for field in object.fields where field.visibility == .public {
            try checkType(field.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        if let initDef = object.initializer, initDef.visibility == .public {
            for param in initDef.params {
                try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
        }
        for method in object.rawMethods where method.visibility == .public {
            for param in method.params {
                try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
            try checkType(method.returnType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
        for op in object.rawOperators where op.visibility == .public {
            for param in op.params {
                try checkType(param.type, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
            try checkType(op.returnType, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
    }

    private func checkNewtype(_ newtype: CheckedNewtypeDef, canon: String, required: EffectiveVisibility) throws {
        try checkType(newtype.immediateUnderlying, inDecl: canon, required: required)
        for conformance in newtype.conformances {
            try checkTypespecRef(conformance, inDecl: canon, required: required)
        }
    }

    private func checkTypespec(_ typespec: CheckedTypespecDef, canon: String, required: EffectiveVisibility) throws {
        var ignored = Set(typespec.typeParams.map(\.name))
        if let body = typespec.body {
            ignored.formUnion(associatedTypeNames(in: body))
        }
        try checkTypeParams(typespec.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        if let permitted = typespec.permittedTypes {
            for typeName in permitted {
                try checkType(.custom(typeName), inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
        }
        if let body = typespec.body {
            try checkTypespecExpr(body, inDecl: canon, required: required, ignoredTypeParams: ignored)
        }
    }

    private func checkGenericAlias(_ alias: CheckedGenericAlias, canon: String, required: EffectiveVisibility) throws {
        let ignored = Set(alias.typeParams.map(\.name))
        try checkTypeParams(alias.typeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        try checkType(alias.target, inDecl: canon, required: required, ignoredTypeParams: ignored)
    }

    private func checkGenericFunctionAlias(
        _ alias: CheckedGenericFunctionAlias,
        canon: String,
        required: EffectiveVisibility
    ) throws {
        let ignored = Set(alias.aliasTypeParams.map(\.name))
        try checkType(.custom(alias.targetFunction.canonicalName), inDecl: canon, required: required, ignoredTypeParams: ignored)
        try checkTypeParams(alias.aliasTypeParams, inDecl: canon, required: required, ignoredTypeParams: ignored)
        for typeArg in alias.targetTypeArgs {
            if case .constant(.function(let fnCanon)) = typeArg {
                try checkType(.custom(fnCanon), inDecl: canon, required: required, ignoredTypeParams: ignored)
            } else {
                try checkType(typeArg, inDecl: canon, required: required, ignoredTypeParams: ignored)
            }
        }
    }
}

extension LilaTypeChecker {
    // MARK: §3.1 Public Signature Effective-Visibility Verification

    static func verifyPublicSignatures(
        tree: LilaModuleTree,
        env: LilaTypeEnv,
        canonicalAliasTargets: [String: String]
    ) throws {
        let checker = PublicSignatureVisibilityChecker(
            tree: tree,
            env: env,
            topScope: env.scopes[0],
            canonicalAliasTargets: canonicalAliasTargets
        )
        try checker.verifyAllDeclarations()
    }

    // MARK: Side-Effect, Purity & Type Assignability Helpers

    private static func isCallableSignatureAssignable(
        params aParams: [LilaFunctionParam],
        returnType aRet: LilaType,
        effects aEffects: LilaEffectSet,
        toParams eParams: [LilaFunctionParam],
        returnType eRet: LilaType,
        effects eEffects: LilaEffectSet
    ) -> Bool {
        guard aParams.count == eParams.count else { return false }
        for (ap, ep) in zip(aParams, eParams) {
            guard ap.isTake == ep.isTake else { return false }
            if !isTypeAssignable(ep.type, to: ap.type) { return false }
        }
        guard isTypeAssignable(aRet, to: eRet) else { return false }
        return aEffects.isSubset(of: eEffects)
    }

    static func isTypeAssignable(_ actual: LilaType, to expected: LilaType) -> Bool {
        if actual == expected { return true }
        if case .function(let aParams, let aRet, let aEffects) = actual,
           case .function(let eParams, let eRet, let eEffects) = expected {
            return isCallableSignatureAssignable(
                params: aParams, returnType: aRet, effects: aEffects,
                toParams: eParams, returnType: eRet, effects: eEffects
            )
        }
        if case .erasedClosure(let aParams, let aRet, let aEffects) = actual,
           case .erasedClosure(let eParams, let eRet, let eEffects) = expected {
            return isCallableSignatureAssignable(
                params: aParams, returnType: aRet, effects: aEffects,
                toParams: eParams, returnType: eRet, effects: eEffects
            )
        }
        if case .invocation(let aRet, let aEffects) = actual,
           case .invocation(let eRet, let eEffects) = expected {
            guard isTypeAssignable(aRet, to: eRet) else { return false }
            return aEffects.isSubset(of: eEffects)
        }
        if case .pointer(let aKind, let aPointee) = actual,
           case .pointer(let eKind, let ePointee) = expected {
            let kindsCompatible = (aKind == eKind)
                || (aKind == .sync(isMutable: true) && eKind == .sync(isMutable: false))
            if kindsCompatible {
                return isTypeAssignable(aPointee, to: ePointee)
            }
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
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings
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
        switch type {
        case .reflectDescriptor:
            return true
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .inferred, .pipeControlHandle, .pendingHandle:
            return false
        default:
            return type.anyChild(containsComptimeOnlyType)
        }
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
        allowLifetime: Bool = false,
        allowForbidSideEffects: Bool = false,
        allowAdapts: Bool = false
    ) throws {
        if !allowLifetime, annotations.lifetime != nil {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' is only valid on functions and methods, not \(context)"
            )
        }
        if annotations.adaptsEffects {
            if annotations.isForbidSideEffects {
                throw LilaCompileError.invalidAnnotation(
                    "'Adapts' is not allowed inside '@banEffects(...)'"
                )
            }
            if !allowAdapts {
                throw LilaCompileError.invalidAnnotation(
                    "'Adapts' is only valid on generic functions, generic methods, and methods of generic types"
                )
            }
            if annotations.sideEffects == nil {
                throw LilaCompileError.invalidAnnotation(
                    "'Adapts' requires an explicit base effect set, e.g. '@effects(Contained, Adapts)' or '@effects(Pure, Adapts)'"
                )
            }
        }
        if annotations.isForbidSideEffects {
            if !allowForbidSideEffects {
                throw LilaCompileError.invalidAnnotation(
                    "'@banEffects(...)' is only allowed on typespec requirements, function types, Invocation<R>, type declaration headers, and top-level 'fn main()', not \(context)"
                )
            }
            if annotations.isPure {
                throw LilaCompileError.invalidAnnotation(
                    "\(context) cannot combine '@pure' with '@banEffects(...)'"
                )
            }
            if annotations.rawSideEffectTokens != nil {
                throw LilaCompileError.invalidAnnotation(
                    "\(context) cannot combine '@effects(...)' with '@banEffects(...)'"
                )
            }
        }
        if isComptime, let se = annotations.sideEffects, se.hasAmbientEffects {
            throw LilaCompileError.invalidAnnotation(
                "compile-time function '\(context)' cannot declare '@effects(\(se.description))'"
            )
        }
        if isMutating && annotations.isPure {
            throw LilaCompileError.pureViolation(reason: "mutating method '\(context)' cannot be marked '@effects(Pure)'")
        }
    }

    static func paramsHavePurityViolation(
        _ params: [LilaParam],
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        params.contains { param in
            param.isMutable
                || param.isTake
                || containsMutableLocal(param.type, env: env, activeTypeParams: activeTypeParams)
        }
    }

    static func validatePureSignature(
        params: [LilaParam],
        context: String,
        isPure: Bool,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) throws {
        guard isPure else { return }
        for param in params {
            if param.isTake {
                throw LilaCompileError.pureViolation(
                    reason: "'@effects(Pure)' callable '\(context)' cannot take ownership of parameter '\(param.name)' via 'take'"
                )
            }
            if param.isMutable {
                throw LilaCompileError.pureViolation(
                    reason: "'@effects(Pure)' callable '\(context)' cannot accept mutable 'var' parameter '\(param.name)'"
                )
            }
            if containsMutableLocal(param.type, env: env, activeTypeParams: activeTypeParams) {
                throw LilaCompileError.pureViolation(
                    reason: "'@effects(Pure)' callable '\(context)' cannot accept mutable local borrow parameter '\(param.name)' of type '\(param.type.descriptionName)'"
                )
            }
        }
    }

    private static func isExternalVariableRoot(scopeDepth: Int, name: String, ctx: CheckContext) -> Bool {
        if scopeDepth == tempRootDepth {
            return false
        }
        if scopeDepth <= 0 {
            if scopeDepth == -1 && (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .consuming) {
                return false
            }
            return true
        }
        if ctx.closureCapturedVarNames.contains(name) {
            return true
        }
        if let paramDepth = ctx.callable.paramScopeDepth {
            if scopeDepth < paramDepth {
                return true
            }
            if scopeDepth == paramDepth && ctx.callable.paramNames.contains(name) {
                if let (binding, _) = ctx.program.env.lookupVariableWithDepth(name), binding.isTakeParam {
                    return false
                }
                return true
            }
        }
        return false
    }

    static func hasExternalMutableProvenance(
        _ expr: LilaExpr,
        provenance: TwoComponentProvenance = .empty,
        ignoreExternalReadRoots: Bool = false,
        ctx: CheckContext
    ) -> Bool {
        for root in provenance.allRoots {
            if isExternalVariableRoot(scopeDepth: root.path.rootScopeDepth, name: root.path.rootName, ctx: ctx) {
                if ignoreExternalReadRoots && root.mode == .read {
                    continue
                }
                return true
            }
        }
        switch expr {
        case .selfRef:
            return ctx.callable.selfMode != .initializing && ctx.callable.selfMode != .consuming
        case .variable(let name):
            guard let (_, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
                return false
            }
            return isExternalVariableRoot(scopeDepth: depth, name: name, ctx: ctx)
        case .mutBorrow(let inner), .take(let inner), .convertPointer(_, let inner), .allocPointer(_, let inner):
            return hasExternalMutableProvenance(inner, provenance: provenance, ignoreExternalReadRoots: ignoreExternalReadRoots, ctx: ctx)
        case .memberAccess(let target, _), .subscriptAccess(let target, _):
            return hasExternalMutableProvenance(target, provenance: provenance, ignoreExternalReadRoots: ignoreExternalReadRoots, ctx: ctx)
        case .optionalTake(let target, _):
            return hasExternalMutableProvenance(target, provenance: provenance, ignoreExternalReadRoots: ignoreExternalReadRoots, ctx: ctx)
        case .tupleLiteral(let elements):
            return elements.contains { hasExternalMutableProvenance($0, provenance: provenance, ignoreExternalReadRoots: ignoreExternalReadRoots, ctx: ctx) }
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .rangeExpr, .rangeSlice,
             .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .invocation,
             .createInvocation, .tryExpr, .closureExpr, .loweredClosure,
             .interpolatedString:
            return false
        }
    }

    static func isContainedDirectCallLocalSafe(
        params: [LilaParam],
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        receiverExpr: LilaExpr? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsMutating: Bool = false,
        ctx: CheckContext
    ) -> Bool {
        if receiverIsMutating, let recv = receiverExpr {
            if hasExternalMutableProvenance(recv, provenance: receiverProvenance, ctx: ctx) {
                return false
            }
        }
        for (idx, param) in params.enumerated() where idx < args.count {
            let arg = args[idx]
            let mayMutateOrTake = param.isTake
                || arg.marker == .mut
                || arg.marker == .take
                || (param.type.pointerKind?.isMutable == true)
                || containsMutableLocal(param.type, ctx: ctx)
            guard mayMutateOrTake else { continue }
            let argProv = idx < argProvenances.count ? argProvenances[idx] : .empty
            let takeOnly = (param.isTake || arg.marker == .take)
                && arg.marker != .mut
                && !containsMutableLocal(param.type, ctx: ctx)
            if hasExternalMutableProvenance(
                arg.expr,
                provenance: argProv,
                ignoreExternalReadRoots: takeOnly,
                ctx: ctx
            ) {
                return false
            }
        }
        return true
    }

    static func satisfiesPureDeinit(
        _ type: LilaType,
        ctx: CheckContext
    ) -> Bool {
        var visited = Set<LilaType>()
        return satisfiesPureDeinitInner(type, visited: &visited, ctx: ctx)
    }

    private static func satisfiesPureDeinitInner(
        _ type: LilaType,
        visited: inout Set<LilaType>,
        ctx: CheckContext
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .constant, .reflectDescriptor, .function,
             .selfType, .associated, .inferred, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle:
            return true
        case .localComposite(let inner):
            return satisfiesPureDeinitInner(inner, visited: &visited, ctx: ctx)
        case .invocation(_, let effects), .erasedClosure(_, _, let effects):
            return effects.isSubset(of: .contained)
        case .threadHandle:
            return false
        case .buffer(let elem):
            return satisfiesPureDeinitInner(elem, visited: &visited, ctx: ctx)
        case .tuple(let elements):
            return elements.allSatisfy { satisfiesPureDeinitInner($0, visited: &visited, ctx: ctx) }
        case .pointer(let kind, let inner):
            switch kind {
            case .sync, .local:
                return true
            case .single(isMutable: false):
                if case .erasedClosure(_, _, let eff) = inner {
                    return eff.isSubset(of: .contained)
                }
                return satisfiesPureDeinitInner(inner, visited: &visited, ctx: ctx)
            case .single, .multiple:
                return satisfiesPureDeinitInner(inner, visited: &visited, ctx: ctx)
            }
        case .custom(let name):
            if ctx.callable.activeTypeParams[name] != nil {
                return true
            }
            guard visited.insert(type).inserted else { return true }
            if let aliasT = ctx.program.env.lookupTypeAlias(name) {
                return satisfiesPureDeinitInner(aliasT, visited: &visited, ctx: ctx)
            }
            if let nt = ctx.program.env.lookupNewtype(name) {
                return satisfiesPureDeinitInner(nt.immediateUnderlying, visited: &visited, ctx: ctx)
            }
            if let st = ctx.program.env.lookupStruct(name) {
                if st.deinitBody != nil { return false }
                return st.fields.allSatisfy { satisfiesPureDeinitInner($0.type, visited: &visited, ctx: ctx) }
            }
            if let obj = ctx.program.env.lookupObject(name) {
                if obj.isSynchronized { return true }
                if let deinitDecl = obj.deinitDecl {
                    let deinitEff = effectiveMemberEffects(deinitDecl.annotations, on: obj)
                    if !deinitEff.isSubset(of: .contained) { return false }
                }
                if let elem = moveSliceElementType(of: type, env: ctx.program.env),
                   !satisfiesPureDeinitInner(elem, visited: &visited, ctx: ctx) {
                    return false
                }
                return obj.fields.allSatisfy { satisfiesPureDeinitInner($0.type, visited: &visited, ctx: ctx) }
            }
            if let u = ctx.program.env.lookupUnion(name) {
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { satisfiesPureDeinitInner($0.type, visited: &visited, ctx: ctx) }
                }
            }
            return true
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return true }
            let nonConstArgs = args.filter { if case .constant = $0 { return false }; return true }
            if let st = ctx.program.env.lookupStruct(baseName) {
                if st.deinitBody != nil { return false }
                let map = typeParamSubstitutionMap(st.typeParams, args: args)
                return st.fields.allSatisfy { satisfiesPureDeinitInner(substituteTypeRaw($0.type, map: map, selfType: type), visited: &visited, ctx: ctx) }
            }
            if let obj = ctx.program.env.lookupObject(baseName) {
                if obj.isSynchronized { return true }
                if let deinitDecl = obj.deinitDecl {
                    let deinitEff = effectiveMemberEffects(deinitDecl.annotations, on: obj)
                    if !deinitEff.isSubset(of: .contained) { return false }
                }
                if baseName == LilaStdlibNames.moveSlice, let elem = args.first,
                   !satisfiesPureDeinitInner(elem, visited: &visited, ctx: ctx) {
                    return false
                }
                let map = typeParamSubstitutionMap(obj.typeParams, args: args)
                return obj.fields.allSatisfy { satisfiesPureDeinitInner(substituteTypeRaw($0.type, map: map, selfType: type), visited: &visited, ctx: ctx) }
            }
            if let u = ctx.program.env.lookupUnion(baseName) {
                let map = typeParamSubstitutionMap(u.typeParams, args: args)
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { satisfiesPureDeinitInner(substituteTypeRaw($0.type, map: map, selfType: type), visited: &visited, ctx: ctx) }
                }
            }
            return nonConstArgs.allSatisfy { satisfiesPureDeinitInner($0, visited: &visited, ctx: ctx) }
        }
    }

    /// Returns the union of all side effects triggered when an owned value of
    /// `type` is dropped (including nested field/pointee deinits). Pure and
    /// NoDeinit types contribute `.pure`.
    static func deinitEffects(of type: LilaType, ctx: CheckContext) -> LilaEffectSet {
        var visited = Set<LilaType>()
        return deinitEffectsInner(type, visited: &visited, ctx: ctx)
    }

    private static func deinitEffectsInner(
        _ type: LilaType,
        visited: inout Set<LilaType>,
        ctx: CheckContext
    ) -> LilaEffectSet {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .constant, .reflectDescriptor, .function,
             .selfType, .associated, .inferred, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle:
            return .pure
        case .localComposite(let inner):
            return deinitEffectsInner(inner, visited: &visited, ctx: ctx)
        case .invocation(_, let effects), .erasedClosure(_, _, let effects):
            return effects.isSubset(of: .contained) ? .contained : effects
        case .threadHandle:
            return .pure
        case .buffer(let elem):
            return deinitEffectsInner(elem, visited: &visited, ctx: ctx)
        case .tuple(let elements):
            return elements.reduce(into: LilaEffectSet.pure) { result, element in
                result.formUnion(deinitEffectsInner(element, visited: &visited, ctx: ctx))
            }
        case .pointer(let kind, let inner):
            switch kind {
            case .sync, .local:
                return .pure
            case .single(isMutable: false):
                if case .erasedClosure(_, _, let eff) = inner {
                    return eff.isSubset(of: .contained) ? .contained : eff
                }
                return deinitEffectsInner(inner, visited: &visited, ctx: ctx)
            case .single, .multiple:
                return deinitEffectsInner(inner, visited: &visited, ctx: ctx)
            }
        case .custom(let name):
            if ctx.callable.activeTypeParams[name] != nil {
                return .pure
            }
            guard visited.insert(type).inserted else { return .pure }
            if let aliasT = ctx.program.env.lookupTypeAlias(name) {
                return deinitEffectsInner(aliasT, visited: &visited, ctx: ctx)
            }
            if let nt = ctx.program.env.lookupNewtype(name) {
                return deinitEffectsInner(nt.immediateUnderlying, visited: &visited, ctx: ctx)
            }
            if let st = ctx.program.env.lookupStruct(name) {
                var effects: LilaEffectSet = .pure
                if st.deinitBody != nil {
                    effects.formUnion(st.deinitEffects)
                }
                for field in st.fields {
                    effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let obj = ctx.program.env.lookupObject(name) {
                if obj.isSynchronized { return .pure }
                var effects: LilaEffectSet = .pure
                if let deinitDecl = obj.deinitDecl {
                    effects.formUnion(effectiveMemberEffects(deinitDecl.annotations, on: obj))
                }
                for field in obj.fields {
                    effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                }
                if let elemType = channelReceiverElementType(of: type, env: ctx.program.env) {
                    effects.formUnion(deinitEffectsInner(elemType, visited: &visited, ctx: ctx))
                }
                if let elemType = moveSliceElementType(of: type, env: ctx.program.env) {
                    effects.formUnion(deinitEffectsInner(elemType, visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let u = ctx.program.env.lookupUnion(name) {
                var effects: LilaEffectSet = .pure
                for variant in u.variants {
                    for field in variant.fields {
                        effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                    }
                }
                return effects
            }
            return .pure
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return .pure }
            let nonConstArgs = args.filter {
                if case .constant = $0 { return false }
                return true
            }
            let mangled = LilaTypeChecker.mangleType(type)
            if let st = ctx.program.env.instantiatedStructs[mangled] {
                var effects: LilaEffectSet = .pure
                if st.deinitBody != nil {
                    effects.formUnion(st.deinitEffects)
                }
                for field in st.fields {
                    effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let st = ctx.program.env.lookupStruct(baseName) {
                var effects: LilaEffectSet = .pure
                if st.deinitBody != nil {
                    effects.formUnion(st.deinitEffects)
                }
                let map = typeParamSubstitutionMap(st.typeParams, args: args)
                for field in st.fields {
                    let sub = substituteTypeRaw(field.type, map: map, selfType: type)
                    effects.formUnion(deinitEffectsInner(sub, visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let obj = ctx.program.env.instantiatedObjects[mangled] {
                if obj.isSynchronized { return .pure }
                var effects: LilaEffectSet = .pure
                if let deinitDecl = obj.deinitDecl {
                    effects.formUnion(effectiveMemberEffects(deinitDecl.annotations, on: obj))
                }
                for field in obj.fields {
                    effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                }
                if LilaStdlibNames.channelReceiverTypeNames.contains(baseName), args.count == 1 {
                    effects.formUnion(deinitEffectsInner(args[0], visited: &visited, ctx: ctx))
                }
                if baseName == LilaStdlibNames.moveSlice, args.count == 1 {
                    effects.formUnion(deinitEffectsInner(args[0], visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let obj = ctx.program.env.lookupObject(baseName) {
                if obj.isSynchronized { return .pure }
                var effects: LilaEffectSet = .pure
                if let deinitDecl = obj.deinitDecl {
                    effects.formUnion(effectiveMemberEffects(deinitDecl.annotations, on: obj))
                }
                let map = typeParamSubstitutionMap(obj.typeParams, args: args)
                for field in obj.fields {
                    let sub = substituteTypeRaw(field.type, map: map, selfType: type)
                    effects.formUnion(deinitEffectsInner(sub, visited: &visited, ctx: ctx))
                }
                if LilaStdlibNames.channelReceiverTypeNames.contains(baseName), args.count == 1 {
                    effects.formUnion(deinitEffectsInner(args[0], visited: &visited, ctx: ctx))
                }
                if baseName == LilaStdlibNames.moveSlice, args.count == 1 {
                    effects.formUnion(deinitEffectsInner(args[0], visited: &visited, ctx: ctx))
                }
                return effects
            }
            if let u = ctx.program.env.instantiatedUnions[mangled] {
                var effects: LilaEffectSet = .pure
                for variant in u.variants {
                    for field in variant.fields {
                        effects.formUnion(deinitEffectsInner(field.type, visited: &visited, ctx: ctx))
                    }
                }
                return effects
            }
            if let u = ctx.program.env.lookupUnion(baseName) {
                var effects: LilaEffectSet = .pure
                let map = typeParamSubstitutionMap(u.typeParams, args: args)
                for variant in u.variants {
                    for field in variant.fields {
                        let sub = substituteTypeRaw(field.type, map: map, selfType: type)
                        effects.formUnion(deinitEffectsInner(sub, visited: &visited, ctx: ctx))
                    }
                }
                return effects
            }
            return nonConstArgs.reduce(into: LilaEffectSet.pure) { result, arg in
                result.formUnion(deinitEffectsInner(arg, visited: &visited, ctx: ctx))
            }
        }
    }

    static func moveSliceElementType(of type: LilaType, env: LilaTypeEnv) -> LilaType? {
        switch type {
        case .generic(let name, let args) where name == LilaStdlibNames.moveSlice:
            return args.count == 1 ? args[0] : nil
        case .custom(let name):
            guard IRLayoutSpecialClassifier.matchesGenericName(name, base: LilaStdlibNames.moveSlice) else {
                return nil
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(LilaStdlibNames.moveSlice) {
                for field in obj.fields {
                    if case .moveRoot(let elem) = field.type {
                        return elem
                    }
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func moveSliceFreeCallExtraEffects(
        canonicalName: String,
        typeArgs: [LilaType],
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard canonicalName == LilaStdlibNames.consumeEachView,
              let elem = typeArgs.first else {
            return .pure
        }
        return deinitEffects(of: elem, ctx: ctx)
    }

    /// Transitive `T.deinit` effects propagated at call sites of channel receiver
    /// teardown functions (`closeReceiver` / `mpmc.splitReceiver`), which may drop
    /// the last receiver handle and destroy unread buffered payloads.
    static func channelReceiverTeardownExtraEffects(
        canonicalName: String,
        elementType: LilaType?,
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard LilaStdlibNames.channelReceiverTeardownFunctions.contains(canonicalName),
              let elementType else {
            return .pure
        }
        return deinitEffects(of: elementType, ctx: ctx)
    }

    /// Transitive `T.deinit` effects widening the monomorphized body of stdlib
    /// receiver teardown helpers and `oneshot.recv`. `oneshot.recv` moves the
    /// single payload out into `RecvResult<T>` before `rx` exits scope (so callers
    /// pay `T.deinit` only if they drop the result), but `checkCallableBody` still
    /// checks `take rx`'s scope-exit drop inside `oneshot.lila`.
    static func channelReceiverBodyExtraEffects(
        canonicalName: String,
        elementType: LilaType?,
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard (LilaStdlibNames.channelReceiverTeardownFunctions.contains(canonicalName)
                || canonicalName == LilaStdlibNames.oneShotRecv),
              let elementType else {
            return .pure
        }
        return deinitEffects(of: elementType, ctx: ctx)
    }

    static func pipeCombinatorTeardownExtraEffects(
        canonicalName: String,
        typeArgs: [LilaType],
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard LilaStdlibNames.pipeCombinatorFunctions.contains(canonicalName) else {
            return .pure
        }
        var extra = LilaEffectSet.pure
        for t in typeArgs {
            extra.formUnion(deinitEffects(of: t, ctx: ctx))
        }
        return extra
    }

    /// T/K/V-dependent teardown effects for container mutators that overwrite or
    /// discard stored elements inside the callee.
    static func containerDropMethodExtraEffects(
        targetType: LilaType,
        methodName: String,
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard case .generic(let baseName, let args) = targetType else { return .pure }
        switch baseName {
        case LilaStdlibNames.array:
            guard ["set", "clear"].contains(methodName), let elem = args.first else { return .pure }
            return deinitEffects(of: elem, ctx: ctx)
        case LilaStdlibNames.fixedArray, LilaStdlibNames.mutSlice:
            guard methodName == "set", let elem = args.first else { return .pure }
            return deinitEffects(of: elem, ctx: ctx)
        case LilaStdlibNames.deque:
            guard methodName == "clear", let elem = args.first else { return .pure }
            return deinitEffects(of: elem, ctx: ctx)
        case LilaStdlibNames.map:
            guard ["set", "remove", "clear"].contains(methodName) else { return .pure }
            var extra = LilaEffectSet.pure
            for arg in args { extra.formUnion(deinitEffects(of: arg, ctx: ctx)) }
            return extra
        case LilaStdlibNames.set:
            guard ["insert", "remove", "clear"].contains(methodName), let elem = args.first else { return .pure }
            return deinitEffects(of: elem, ctx: ctx)
        case LilaStdlibNames.moveSlice:
            guard methodName == "consumeEachView", let elem = args.first else { return .pure }
            return deinitEffects(of: elem, ctx: ctx)
        default:
            return .pure
        }
    }

    static func pipeBodyExtraEffects(
        canonicalName: String,
        typeArgs: [LilaType],
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard canonicalName.hasPrefix(LilaStdlibNames.parallelPipePrefix) else {
            return .pure
        }
        var extra = LilaEffectSet.pure
        for t in typeArgs {
            extra.formUnion(deinitEffects(of: t, ctx: ctx))
        }
        return extra
    }

    static func checkLocalValuePureDeinit(_ type: LilaType, context: String, ctx: inout CheckContext) throws {
        let effects = deinitEffects(of: type, ctx: ctx)
        if ctx.callable.isAdaptsScope,
           ctx.callable.adaptsCollector == nil,
           containsAbstractTypeParam(type, ctx: ctx),
           !satisfiesNoDeinit(
               type,
               env: ctx.program.env,
               activeTypeParams: ctx.callable.activeTypeParams,
               localTypeParams: ctx.callable.localTypeParams
           ) {
            ctx.callable.sawAdaptingOperation = true
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression {
            if !satisfiesPureDeinit(type, ctx: ctx) {
                collector.pureDeinitFailed = true
            }
            collector.recordEffects(effects, source: "dropping \(context) of type '\(type.descriptionName)'")
            return
        }
        if ctx.callable.isPure {
            guard satisfiesPureDeinit(type, ctx: ctx) else {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot own \(context) of type '\(type.descriptionName)' whose 'deinit' performs ambient side effects"
                )
            }
            return
        }
        guard effects.isSubset(of: ctx.callable.allowedEffects) else {
            throw LilaCompileError.sideEffectNotPermitted(
                operation: "dropping \(context) of type '\(type.descriptionName)' whose 'deinit' requires '\(effects.description)'",
                required: effects.description,
                allowed: ctx.callable.allowedEffects.description
            )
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
                if let pk = param.type.pointerKind, pk.isLink {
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
        allowLifetime: Bool = false,
        allowAdapts: Bool = false
    ) throws -> LilaEffectSet {
        try EffectContractValidator.validateMemberEffects(
            annotations: annotations,
            objectName: objectName,
            memberName: memberName,
            objectDefault: objectDefault,
            objectIsPure: objectIsPure,
            isMutating: isMutating,
            allowLifetime: allowLifetime,
            allowAdapts: allowAdapts
        )
    }

    static func requireEffects(
        _ required: LilaEffectSet,
        operation: String,
        enforceGlobalBorrowLocks: Bool = true,
        recordUsage: Bool = true,
        isUnannotatedCalleeDefault: Bool = false,
        allowContainedLocalCallInPure: Bool = false,
        ctx: inout CheckContext
    ) throws {
        try EffectContractValidator.requireEffects(
            required,
            operation: operation,
            enforceGlobalBorrowLocks: enforceGlobalBorrowLocks,
            recordUsage: recordUsage,
            isUnannotatedCalleeDefault: isUnannotatedCalleeDefault,
            allowContainedLocalCallInPure: allowContainedLocalCallInPure,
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
            if ctx.isCheckingUnboxedClosureBody {
                if ctx.closureMutableCaptureNames.contains(name) {
                    ctx.closureMutatedCaptureNames.insert(name)
                    ctx.callable.violatesPurity = true
                    ctx.closureInferredImpure = true
                    if ctx.callable.isPure {
                        throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
                    }
                    return
                }
                if ctx.closureCopyCaptureNames.contains(name) {
                    throw LilaCompileError.closureError(
                        "cannot mutate through copy-captured '\(name)'; use '[var \(name)]' or '[mut \(name)]'"
                    )
                }
                throw LilaCompileError.closureError(
                    "cannot mutate through captured '\(name)' inside an unboxed closure"
                )
            }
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
        if access != .read {
            ctx.flow.definitelyEmptiedCollections.remove(VarKey(scopeDepth: depth, name: name))
        }
    }

    /// Shared mutable-root global effect check for mutation, borrow, and move paths.
    /// Resolves `expr` to its root variable and enforces global read/write effects when
    /// that root is a top-level binding (mutable `var` or `let` owning a `single mut ptr`).
    static func checkGlobalWritePath(
        _ expr: LilaExpr,
        access: VariableAccessKind = .readWrite,
        ctx: inout CheckContext
    ) throws {
        guard let path = resolveAccessPath(for: expr, ctx: ctx),
              path.rootScopeDepth == 0,
              let globalBinding = ctx.program.env.scopes.first?.variables[path.rootName] else {
            return
        }
        try checkVariableAccessEffects(
            name: path.rootName,
            depth: 0,
            binding: globalBinding,
            access: access,
            ctx: &ctx
        )
    }

    static func checkDirectCallableEffects(
        sig: CheckedFunctionSig,
        operation: String,
        pureOperation: String? = nil,
        isUnannotatedCalleeDefault: Bool? = nil,
        allowContainedLocalCallInPure: Bool = false,
        ctx: inout CheckContext
    ) throws {
        let fnEff = effectiveEffects(for: sig)
        let fnKey = "func:\(sig.callGraphID)"
        let calleeIsPure = fnEff.isPure
        let isUnannotated = isUnannotatedCalleeDefault ?? (!sig.annotations.hasExplicitEffectAnnotation && !sig.isComptime && !sig.isUnannotatedWhereHelper)
        if fnKey == ctx.callable.key {
            try requireEffects(
                fnEff,
                operation: operation,
                recordUsage: false,
                isUnannotatedCalleeDefault: isUnannotated,
                allowContainedLocalCallInPure: allowContainedLocalCallInPure,
                ctx: &ctx
            )
            if !allowContainedLocalCallInPure || fnEff != .contained {
                try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, recordUsage: false, ctx: &ctx)
            }
            return
        }
        if sig.isUnannotatedWhereHelper, let helperUsage = ctx.program.unannotatedWhereHelperUsage[sig.callGraphID] {
            try requireEffects(
                fnEff,
                operation: operation,
                recordUsage: false,
                isUnannotatedCalleeDefault: false,
                allowContainedLocalCallInPure: allowContainedLocalCallInPure,
                ctx: &ctx
            )
            // Check condition rule against actual effects used by the unannotated where helper.
            try PureReadConditionValidator.forbidEffectsInCondition(
                operation: operation,
                required: helperUsage.usedEffects,
                isUnannotatedCalleeDefault: false,
                ctx: ctx
            )
            if !allowContainedLocalCallInPure || fnEff != .contained {
                try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, recordUsage: false, ctx: &ctx)
            }
            ctx.callable.usedEffects.formUnion(helperUsage.usedEffects)
            if helperUsage.violatesPurity {
                ctx.callable.violatesPurity = true
            }
            if helperUsage.invokedEffectAgnosticRequirement {
                ctx.callable.invokedEffectAgnosticRequirement = true
            }
            return
        }
        try requireEffects(
            fnEff,
            operation: operation,
            isUnannotatedCalleeDefault: isUnannotated,
            allowContainedLocalCallInPure: allowContainedLocalCallInPure,
            ctx: &ctx
        )
        if !allowContainedLocalCallInPure || fnEff != .contained {
            try requirePureCall(calleeIsPure: calleeIsPure, operation: pureOperation ?? operation, ctx: &ctx)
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
        case .generic(let base, _):
            if names.contains(base) { return base }
            guard visited.insert(type).inserted else { return nil }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle:
            return nil
        case .pointer, .localComposite, .buffer, .function, .erasedClosure, .invocation, .threadHandle, .associated, .tuple:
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

    static func containsSyncPointerHandle(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        containsSyncWitness(type, env: env, matchSyncPointers: true, matchBareSynchronizedObject: false) != nil
    }

    static func containsBareSynchronizedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        containsSyncWitness(type, env: env, matchSyncPointers: false, matchBareSynchronizedObject: true) != nil
    }

    static func containsSynchronizedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        containsSyncWitness(type, env: env, matchSyncPointers: true, matchBareSynchronizedObject: true) != nil
    }

    static func privateWhereTypeNames(in ws: LilaTypeScope) -> Set<String> {
        Set(ws.structs.keys)
            .union(ws.unions.keys)
            .union(ws.objects.keys)
            .union(ws.newtypes.keys)
            .union(ws.typeAliases.keys)
            .union(ws.genericAliases.keys)
    }

    /// Traverses every member signature of a restricted object in the canonical order used for
    /// diagnostics. `checkImplicitInitField` is invoked for every field when no explicit initializer
    /// exists, after public field signatures have already been checked.
    private static func forEachRestrictedObjectMemberSignature(
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        associatedTypes: [(name: String, type: LilaType)],
        checkSignature: (LilaType, String) throws -> Void,
        checkImplicitInitField: (LilaObjectField, LilaType) throws -> Void
    ) rethrows {
        for (assocName, assocType) in associatedTypes {
            try checkSignature(assocType, "type \(assocName)")
        }
        for field in fields where field.visibility == .public {
            try checkSignature(field.type, "field \(field.name)")
        }
        if initializer == nil {
            for field in fields {
                try checkImplicitInitField(field, field.type)
            }
        }
        if let initDef = initializer {
            for param in initDef.params {
                try checkSignature(param.type, "init(\(param.name))")
            }
        }
        for method in methods where method.visibility != .isolated {
            for param in method.params {
                try checkSignature(param.type, "fn \(method.name)(\(param.name))")
            }
            try checkSignature(method.returnType, "fn \(method.name) return type")
        }
        for op in operators {
            for param in op.params {
                try checkSignature(param.type, "operator \(op.op.rawValue)(\(param.name))")
            }
            try checkSignature(op.returnType, "operator \(op.op.rawValue) return type")
        }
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
        func checkNonIsolatedSig(_ type: LilaType, memberDesc: String) throws {
            var visited = Set<LilaType>()
            if let hit = typeMentionsAny(type, names: privateWhereTypes, visited: &visited) {
                throw LilaCompileError.pointerError(
                    "signature '\(memberDesc)' of object '\(objectName)' cannot expose private type '\(hit)' declared in 'where'"
                )
            }
        }
        try forEachRestrictedObjectMemberSignature(
            fields: fields,
            initializer: initializer,
            methods: methods,
            operators: operators,
            associatedTypes: associatedTypes,
            checkSignature: checkNonIsolatedSig,
            checkImplicitInitField: { field, type in
                var visited = Set<LilaType>()
                if let hit = typeMentionsAny(type, names: privateWhereTypes, visited: &visited) {
                    throw LilaCompileError.pointerError(
                        "object '\(objectName)' declares field '\(field.name)' referencing 'where'-declared type '\(hit)' and must declare an explicit 'fn init'"
                    )
                }
            }
        )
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
        func checkNoLink(_ type: LilaType, memberDesc: String) throws {
            if let hit = containsLinkPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "signature '\(memberDesc)' of isolated object '\(objectName)' cannot expose '\(hit)' ('multiple mut ptr')"
                )
            }
        }
        try forEachRestrictedObjectMemberSignature(
            fields: fields,
            initializer: initializer,
            methods: methods,
            operators: operators,
            associatedTypes: associatedTypes,
            checkSignature: checkNoLink,
            checkImplicitInitField: { field, type in
                if let hit = containsLinkPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "isolated object '\(objectName)' declares field '\(field.name)' containing '\(hit)' and must declare an explicit 'fn init'"
                    )
                }
            }
        )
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

    private static func restrictedObjectCompileError(isSynchronized: Bool, message: String) -> LilaCompileError {
        isSynchronized ? .synchronizedObjectError(message) : .isolationError(message)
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
        throw restrictedObjectCompileError(isSynchronized: isSynchronized, message: msg)
    }

    static func validateRestrictedObjectPublicLetFields(
        objectName: String,
        isIsolated: Bool,
        isSynchronized: Bool,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        guard isIsolated || isSynchronized else { return }
        let kindName = isSynchronized ? "synchronized object" : "isolated object"
        for field in fields where field.visibility == .public {
            if field.isMutable {
                let msg = "public field '\(objectName).\(field.name)' in \(kindName) must be 'let', not 'var'"
                throw restrictedObjectCompileError(isSynchronized: isSynchronized, message: msg)
            }
            if !isFrozenType(field.type, ctx: ctx) {
                let msg = "public let field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' in \(kindName) must satisfy 'Frozen' (deeply immutable and thread-transferable)"
                throw restrictedObjectCompileError(isSynchronized: isSynchronized, message: msg)
            }
        }
    }

    static func validateSynchronizedObjectFields(
        objectName: String,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        for field in fields {
            if let syncHit = containsSyncPtr(field.type, ctx: ctx) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain '\(syncHit)' inside a 'synchronized object'"
                )
            }
            if let linkHit = containsLinkPtr(field.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain '\(linkHit)' inside a 'synchronized object'"
                )
            }
            if !satisfiesEscapable(
                field.type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            ) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' is not allowed in a synchronized object: type must satisfy 'Escapable'"
                )
            }
            if !satisfiesNoDeinit(
                field.type,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            ) {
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

}
