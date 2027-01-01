// TypeSubstitution.swift
//
// Generic type unification, associated type resolution, and AST statement/expression
// type substitution (`LilaTypeChecker` extension).

import Foundation

extension LilaTypeChecker {
    // MARK: - Type Unification & Substitution

    private static func containsTypeParam(_ type: LilaType, in names: Set<String>) -> Bool {
        if case .custom(let n) = type, names.contains(n) { return true }
        return type.anyChild { containsTypeParam($0, in: names) }
    }

    static func unifyType(
        pattern: LilaType,
        concrete: LilaType,
        typeParamNames: Set<String>,
        bindings: inout [String: LilaType],
        allowTopLevelPointerCoercion: Bool = false
    ) -> Bool {
        switch pattern {
        case .custom(let pName):
            guard typeParamNames.contains(pName) else { return pattern == concrete }
            if let existing = bindings[pName] {
                return existing == concrete
            }
            bindings[pName] = concrete
            return true

        case .generic(let pName, let pArgs):
            guard case .generic(let cName, let cArgs) = concrete,
                  pName == cName,
                  pArgs.count == cArgs.count else {
                return false
            }
            for (pArg, cArg) in zip(pArgs, cArgs) {
                if !unifyType(pattern: pArg, concrete: cArg, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return true

        case .buffer(let pElem):
            guard case .buffer(let cElem) = concrete else { return false }
            return unifyType(pattern: pElem, concrete: cElem, typeParamNames: typeParamNames, bindings: &bindings)

        case .moveRoot(let pElem):
            guard case .moveRoot(let cElem) = concrete else { return false }
            return unifyType(pattern: pElem, concrete: cElem, typeParamNames: typeParamNames, bindings: &bindings)

        case .channelHandle(let pElem):
            guard case .channelHandle(let cElem) = concrete else { return false }
            return unifyType(pattern: pElem, concrete: cElem, typeParamNames: typeParamNames, bindings: &bindings)

        case .pipeControlHandle:
            return concrete == .pipeControlHandle
        case .pendingHandle:
            return concrete == .pendingHandle

        case .tuple(let pElements):
            guard case .tuple(let cElements) = concrete,
                  pElements.count == cElements.count else {
                return false
            }
            for (pElem, cElem) in zip(pElements, cElements) {
                if !unifyType(pattern: pElem, concrete: cElem, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return true

        case .pointer(let pKind, let pPointee):
            if allowTopLevelPointerCoercion {
                let cPointee = concrete.pointeeType ?? concrete
                return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)
            }
            guard case .pointer(let cKind, let cPointee) = concrete, pKind == cKind else { return false }
            return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)

        case .function(let pParams, let pRet, let pEffects):
            guard case .function(let cParams, let cRet, let cEffects) = concrete,
                  pParams.count == cParams.count,
                  cEffects.isSubset(of: pEffects) else {
                return false
            }
            for (pArg, cArg) in zip(pParams, cParams) {
                let takeCompatible = (pArg.isTake == cArg.isTake)
                    || (pArg.isTake && !cArg.isTake && containsTypeParam(pArg.type, in: typeParamNames))
                guard takeCompatible else { return false }
                if !unifyType(pattern: pArg.type, concrete: cArg.type, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .erasedClosure(let pParams, let pRet, let pEffects):
            guard case .erasedClosure(let cParams, let cRet, let cEffects) = concrete,
                  pParams.count == cParams.count,
                  cEffects.isSubset(of: pEffects) else {
                return false
            }
            for (pArg, cArg) in zip(pParams, cParams) {
                let takeCompatible = (pArg.isTake == cArg.isTake)
                    || (pArg.isTake && !cArg.isTake && containsTypeParam(pArg.type, in: typeParamNames))
                guard takeCompatible else { return false }
                if !unifyType(pattern: pArg.type, concrete: cArg.type, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .invocation(let pRet, let pEffects):
            guard case .invocation(let cRet, let cEffects) = concrete else {
                return false
            }
            guard unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings) else {
                return false
            }
            return cEffects.isSubset(of: pEffects)

        case .threadHandle(let pRet):
            guard case .threadHandle(let cRet) = concrete else { return false }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .localComposite(let pInner):
            let cInner: LilaType
            if case .localComposite(let ci) = concrete {
                cInner = ci
            } else {
                cInner = concrete
            }
            return unifyType(pattern: pInner, concrete: cInner, typeParamNames: typeParamNames, bindings: &bindings)

        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .constant, .reflectDescriptor, .inferred:
            return pattern == concrete
        }
    }

    static func typeParamSubstitutionMap(_ params: [LilaTypeParam], args: [LilaType]) -> [String: LilaType] {
        var map: [String: LilaType] = [:]
        for (i, tp) in params.enumerated() where i < args.count {
            map[tp.name] = args[i]
        }
        return map
    }

    /// Substitutes type variables without resolving `.associated` against concrete objects (safe during early Pass 2/3).
    static func substituteTypeRaw(
        _ type: LilaType,
        map: [String: LilaType],
        selfType: LilaType?
    ) -> LilaType {
        switch type {
        case .selfType:
            return selfType ?? .selfType
        case .custom(let name):
            return map[name] ?? .custom(name)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return type
        case .generic, .tuple, .buffer, .moveRoot, .channelHandle, .pointer, .associated,
             .function, .erasedClosure, .invocation, .threadHandle, .localComposite:
            return type.mapChildren { substituteTypeRaw($0, map: map, selfType: selfType) }
        }
    }

    /// Per clarification A4: when a generic function type `(take T) -> R` is instantiated
    /// with a concrete Copyable type `T` (not a `single ptr` and not an abstract type parameter),
    /// normalize `isTake` to `false` so existing Copyable callers remain 100% source-compatible.
    static func normalizeFunctionParamTake(_ type: LilaType, ctx: CheckContext) -> LilaType {
        switch type {
        case .function(let params, let returnType, let effects):
            let normalizedParams = params.map { param -> LilaFunctionParam in
                let normType = normalizeFunctionParamTake(param.type, ctx: ctx)
                let shouldClearTake = param.isTake
                    && !normType.isPointer
                    && !isAbstractType(normType, ctx: ctx)
                    && !isNonCopyable(normType, ctx: ctx)
                return LilaFunctionParam(type: normType, isTake: shouldClearTake ? false : param.isTake)
            }
            return .function(
                params: normalizedParams,
                returnType: normalizeFunctionParamTake(returnType, ctx: ctx),
                effects: effects
            )
        case .erasedClosure(let params, let returnType, let effects):
            let normalizedParams = params.map { param -> LilaFunctionParam in
                let normType = normalizeFunctionParamTake(param.type, ctx: ctx)
                let shouldClearTake = param.isTake
                    && !normType.isPointer
                    && !isAbstractType(normType, ctx: ctx)
                    && !isNonCopyable(normType, ctx: ctx)
                return LilaFunctionParam(type: normType, isTake: shouldClearTake ? false : param.isTake)
            }
            return .erasedClosure(
                params: normalizedParams,
                returnType: normalizeFunctionParamTake(returnType, ctx: ctx),
                effects: effects
            )
        case .pointer, .generic, .tuple, .buffer, .moveRoot, .channelHandle, .invocation, .threadHandle,
             .localComposite, .associated:
            return type.mapChildren { normalizeFunctionParamTake($0, ctx: ctx) }
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType, .custom,
             .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return type
        }
    }

    static func substituteTypespecExprRaw(
        _ expr: LilaTypespecExpr,
        map: [String: LilaType],
        selfType: LilaType?
    ) -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            let subArgs = args.map { substituteTypeRaw($0, map: map, selfType: selfType) }
            return .named(name: name, typeArgs: subArgs)
        case .behavioral(let members):
            return .behavioral(members: members.map {
                substituteTypespecMemberRaw($0, map: map, selfType: selfType)
            })
        case .callable(let tier, let annotations, let params, let returnType):
            let subParams = params.map {
                LilaFunctionParam(
                    type: substituteTypeRaw($0.type, map: map, selfType: selfType),
                    isTake: $0.isTake
                )
            }
            let subRet = substituteTypeRaw(returnType, map: map, selfType: selfType)
            return .callable(tier: tier, annotations: annotations, params: subParams, returnType: subRet)
        case .intersection(let l, let r):
            return .intersection(
                substituteTypespecExprRaw(l, map: map, selfType: selfType),
                substituteTypespecExprRaw(r, map: map, selfType: selfType)
            )
        case .union(let l, let r):
            return .union(
                substituteTypespecExprRaw(l, map: map, selfType: selfType),
                substituteTypespecExprRaw(r, map: map, selfType: selfType)
            )
        }
    }

    private static func substituteMethodTypeParamsRaw(
        _ typeParams: [LilaTypeParam],
        map: [String: LilaType],
        selfType: LilaType?
    ) -> (params: [LilaTypeParam], innerMap: [String: LilaType]) {
        var innerMap = map
        for tp in typeParams { innerMap.removeValue(forKey: tp.name) }
        let params = typeParams.map { tp -> LilaTypeParam in
            switch tp.kind {
            case .type:
                let subConstraint = tp.constraint.map {
                    substituteTypespecExprRaw($0, map: innerMap, selfType: selfType)
                }
                return LilaTypeParam(
                    name: tp.name,
                    constraint: subConstraint,
                    kind: .type,
                    allowsLocal: tp.allowsLocal
                )
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: tp.name,
                    kind: .comptimeValue(substituteTypeRaw(t, map: innerMap, selfType: selfType))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: tp.name,
                    kind: .comptimeFunction(substituteTypeRaw(t, map: innerMap, selfType: selfType))
                )
            }
        }
        return (params, innerMap)
    }

    private static func substituteTypespecMemberRaw(
        _ member: LilaTypespecMember,
        map: [String: LilaType],
        selfType: LilaType?
    ) -> LilaTypespecMember {
        switch member {
        case .associatedType(let name, let constraint):
            let subConstraint = constraint.map { substituteTypespecExprRaw($0, map: map, selfType: selfType) }
            return .associatedType(name: name, constraint: subConstraint)
        case .field(let isMutable, let name, let type):
            return .field(isMutable: isMutable, name: name, type: substituteTypeRaw(type, map: map, selfType: selfType))
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, let defaultImpl):
            let (subTPs, innerMap) = substituteMethodTypeParamsRaw(typeParams, map: map, selfType: selfType)
            let subParams = params.map {
                LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: innerMap, selfType: selfType), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable, isGenericTake: $0.isGenericTake)
            }
            let subRet = substituteTypeRaw(ret, map: innerMap, selfType: selfType)
            return .method(annotations: annotations, isMutating: isMutating, isConsuming: isConsuming, name: name, typeParams: subTPs, params: subParams, returnType: subRet, defaultImpl: defaultImpl)
        case .operatorReq(let annotations, let op, let params, let ret, let defaultImpl):
            let subParams = params.map {
                LilaParam(
                    name: $0.name,
                    type: substituteTypeRaw($0.type, map: map, selfType: selfType),
                    isTake: $0.isTake,
                    isComptime: $0.isComptime,
                    isMutable: $0.isMutable,
                    isGenericTake: $0.isGenericTake
                )
            }
            let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
            return .operatorReq(annotations: annotations, op: op, params: subParams, returnType: subRet, defaultImpl: defaultImpl)
        case .staticConstant(let name, let type):
            return .staticConstant(name: name, type: substituteTypeRaw(type, map: map, selfType: selfType))
        case .staticMethod(let annotations, let name, let typeParams, let params, let ret, let defaultImpl):
            let (subTPs, innerMap) = substituteMethodTypeParamsRaw(typeParams, map: map, selfType: selfType)
            let subParams = params.map {
                LilaParam(
                    name: $0.name,
                    type: substituteTypeRaw($0.type, map: innerMap, selfType: selfType),
                    isTake: $0.isTake,
                    isComptime: $0.isComptime,
                    isMutable: $0.isMutable,
                    isGenericTake: $0.isGenericTake
                )
            }
            let subRet = substituteTypeRaw(ret, map: innerMap, selfType: selfType)
            return .staticMethod(annotations: annotations, name: name, typeParams: subTPs, params: subParams, returnType: subRet, defaultImpl: defaultImpl)
        }
    }

    static func resolveAssociatedType(
        _ type: LilaType,
        ctx: CheckContext
    ) throws -> LilaType {
        switch type {
        case .associated(let base, let member):
            return try resolveAssociatedTypeReference(base: base, member: member, ctx: ctx)

        case .localComposite(let inner):
            return try resolveAssociatedType(inner, ctx: ctx)

        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return type

        case .generic, .tuple, .buffer, .moveRoot, .channelHandle, .pointer, .function, .erasedClosure,
             .invocation, .threadHandle:
            return try type.mapChildren { try resolveAssociatedType($0, ctx: ctx) }
        }
    }

    /// Resolves one `.associated(base, member)` reference once `base` has been substituted.
    private static func resolveAssociatedTypeReference(
        base: LilaType,
        member: String,
        ctx: CheckContext
    ) throws -> LilaType {
        let resolvedBase = try resolveAssociatedType(base, ctx: ctx)
        if resolvedBase == .selfType {
            if let bound = ctx.callable.associatedTypes[member] {
                return bound
            }
            if let selfType = ctx.callable.selfType {
                return try resolveAssociatedType(.associated(base: selfType, member: member), ctx: ctx)
            }
            throw LilaCompileError.selfTypeOutsideTypeContext
        }
        if isConcreteType(resolvedBase, ctx: ctx) {
            let assocMap = allAssociatedTypes(for: resolvedBase, ctx: ctx)
            if let bound = assocMap[member] {
                return try resolveAssociatedType(bound, ctx: ctx)
            }
            throw LilaCompileError.undefinedAssociatedType(type: resolvedBase.descriptionName, member: member)
        }
        // Abstract base (type parameter or nested associated type)
        let caps = capabilities(for: resolvedBase, ctx: ctx)
        guard caps.associatedTypes.keys.contains(member) else {
            throw LilaCompileError.undefinedAssociatedType(type: resolvedBase.descriptionName, member: member)
        }
        return .associated(base: resolvedBase, member: member)
    }

    static func substituteType(
        _ type: LilaType,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaType {
        let raw = substituteTypeRaw(type, map: map, selfType: selfType)
        let resolved = try resolveAssociatedType(raw, ctx: ctx)
        return normalizeFunctionParamTake(resolved, ctx: ctx)
    }

    static func substituteTypeParams(
        _ typeParams: [LilaTypeParam],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> (params: [LilaTypeParam], innerMap: [String: LilaType]) {
        var innerMap = map
        for tp in typeParams { innerMap.removeValue(forKey: tp.name) }
        let subParams = try typeParams.map { tp -> LilaTypeParam in
            switch tp.kind {
            case .type:
                let subConstraint = tp.constraint.map {
                    substituteTypespecExprRaw($0, map: innerMap, selfType: selfType)
                }
                return LilaTypeParam(name: tp.name, constraint: subConstraint, kind: .type, allowsLocal: tp.allowsLocal)
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: tp.name,
                    constraint: nil,
                    kind: .comptimeValue(try substituteType(t, map: innerMap, selfType: selfType, ctx: ctx))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: tp.name,
                    constraint: nil,
                    kind: .comptimeFunction(try substituteType(t, map: innerMap, selfType: selfType, ctx: ctx))
                )
            }
        }
        return (subParams, innerMap)
    }

    private static func substituteMethodsAndOperators(
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> ([LilaObjectMethod], [LilaOperatorDecl]) {
        let subMethods = try methods.map {
            try substituteObjectMethod($0, map: map, selfType: selfType, ctx: ctx)
        }
        let subOps = try operators.map {
            try substituteOperatorDecl($0, map: map, selfType: selfType, ctx: ctx)
        }
        return (subMethods, subOps)
    }

    private static func substituteObjectMethod(
        _ method: LilaObjectMethod,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaObjectMethod {
        let (subTypeParams, innerMap) = try substituteTypeParams(
            method.typeParams,
            map: map,
            selfType: selfType,
            ctx: ctx
        )
        let subParams = try substituteParams(method.params, map: innerMap, selfType: selfType, ctx: ctx)
        let subRet = try substituteType(method.returnType, map: innerMap, selfType: selfType, ctx: ctx)
        let subBody = try substituteStmts(method.body, map: innerMap, selfType: selfType, ctx: ctx)
        let subWhere = try substituteStmts(method.whereDecls, map: innerMap, selfType: selfType, ctx: ctx)
        return LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            receiverKind: method.receiverKind,
            name: method.name,
            params: subParams,
            returnType: subRet,
            isSingleExprBody: method.isSingleExprBody,
            body: subBody,
            whereDecls: subWhere,
            isStatic: method.isStatic,
            isStaticConstant: method.isStaticConstant,
            typeParams: subTypeParams
        )
    }

    private static func substituteOperatorDecl(
        _ op: LilaOperatorDecl,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaOperatorDecl {
        let subParams = try substituteParams(op.params, map: map, selfType: selfType, ctx: ctx)
        let subRet = try substituteType(op.returnType, map: map, selfType: selfType, ctx: ctx)
        let subBody = try substituteStmts(op.body, map: map, selfType: selfType, ctx: ctx)
        let subWhere = try substituteStmts(op.whereDecls, map: map, selfType: selfType, ctx: ctx)
        return LilaOperatorDecl(
            annotations: op.annotations,
            visibility: op.visibility,
            op: op.op,
            params: subParams,
            returnType: subRet,
            isSingleExprBody: op.isSingleExprBody,
            body: subBody,
            whereDecls: subWhere
        )
    }

    private static func substituteParams(
        _ params: [LilaParam],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> [LilaParam] {
        return try params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) }
            )
        }
    }

    private static func substituteStmts(
        _ stmts: [LilaStmt],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> [LilaStmt] {
        var rewriter = TypeSubstitutionRewriter(map: map, selfType: selfType, ctx: ctx)
        return try stmts.map { try rewriter.rewriteStmtRequired($0) }
    }

    private static func substituteConformances(
        _ conformances: [LilaTypespecRef],
        map: [String: LilaType]
    ) -> [LilaTypespecRef] {
        return conformances.map {
            LilaTypespecRef(
                name: $0.name,
                typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: map, selfType: nil) }
            )
        }
    }

    private static func substituteClosureParams(
        _ params: [LilaParam],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> [LilaParam] {
        return try params.map { p in
            let subType: LilaType = (p.type == .inferred)
                ? .inferred
                : try substituteType(p.type, map: map, selfType: selfType, ctx: ctx)
            return LilaParam(
                name: p.name,
                type: subType,
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable
            )
        }
    }

    private static func substituteClosureReturnType(
        _ returnType: LilaType?,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaType? {
        return try returnType.map { rt in
            rt == .inferred ? .inferred : try substituteType(rt, map: map, selfType: selfType, ctx: ctx)
        }
    }

    private static func substituteObjectInit(
        _ initDef: LilaObjectInit,
        map: [String: LilaType],
        ctx: CheckContext
    ) throws -> LilaObjectInit {
        let params = try initDef.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: nil, ctx: ctx),
                isTake: $0.isTake,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: map, selfType: nil, ctx: ctx) }
            )
        }
        let body = try substituteStmts(initDef.body, map: map, selfType: nil, ctx: ctx)
        let whereDecls = try substituteStmts(initDef.whereDecls, map: map, selfType: nil, ctx: ctx)
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: params,
            body: body,
            whereDecls: whereDecls
        )
    }

    private static func substituteObjectDeinit(
        _ deinitDef: LilaObjectDeinit,
        map: [String: LilaType],
        ctx: CheckContext
    ) throws -> LilaObjectDeinit {
        let body = try substituteStmts(deinitDef.body, map: map, selfType: nil, ctx: ctx)
        let whereDecls = try substituteStmts(deinitDef.whereDecls, map: map, selfType: nil, ctx: ctx)
        return LilaObjectDeinit(annotations: deinitDef.annotations, body: body, whereDecls: whereDecls)
    }

    private struct TypeSubstitutionRewriter: LilaASTRewriter {
        let map: [String: LilaType]
        let selfType: LilaType?
        let ctx: CheckContext

        mutating func rewriteType(_ type: LilaType) throws -> LilaType {
            try LilaTypeChecker.substituteType(type, map: map, selfType: selfType, ctx: ctx)
        }

        mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            try rewriteStmtRequired(stmt)
        }

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            if case .variable(let name) = expr {
                if case .constant(let value)? = map[name] {
                    return LilaTypeChecker.comptimeValueExpr(value, declared: map["#type:" + name])
                }
                return expr
            }
            if case .memberAccess(.variable(let name), let member) = expr {
                if name == "Self", let selfType {
                    if let rewritten = LilaTypeChecker.concreteStaticAccessSyntax(
                        concreteType: selfType,
                        member: member,
                        isCall: false,
                        callArgs: nil,
                        ctx: ctx
                    ) {
                        return rewritten
                    }
                }
                if let substituted = map[name] {
                    if let constant = LilaTypeChecker.substitutedNumericConstant(type: substituted, member: member) {
                        return constant
                    }
                    if let rewritten = LilaTypeChecker.concreteStaticAccessSyntax(
                        concreteType: substituted,
                        member: member,
                        isCall: false,
                        callArgs: nil,
                        ctx: ctx
                    ) {
                        return rewritten
                    }
                    if case .custom(let newName) = substituted,
                       newName != name,
                       ctx.callable.activeTypeParams[newName] != nil {
                        return .memberAccess(target: .variable(newName), member: member)
                    }
                }
            }
            if case .intrinsicCall(let name, let typeArgs, let args) = expr,
               name == "__lilaNumericConstant",
               typeArgs.count == 1,
               args.count == 1,
               case .string(let member) = args[0] {
                let subType = try rewriteType(typeArgs[0])
                if let constant = LilaTypeChecker.substitutedNumericConstant(type: subType, member: member) {
                    return constant
                }
                if case .custom(let newName) = subType,
                   ctx.callable.activeTypeParams[newName] != nil {
                    return .intrinsicCall(
                        name: "__lilaNumericConstant",
                        typeArgs: [.custom(newName)],
                        args: [.string(member)]
                    )
                }
                return .intrinsicCall(
                    name: "__lilaNumericConstant",
                    typeArgs: [subType],
                    args: [.string(member)]
                )
            }
            if case .call(let name, let args) = expr {
                let subArgs = try args.map { try rewriteCallArg($0) }
                if case .constant(.function(let functionName))? = map[name] {
                    return .callValue(callee: .functionRef(functionName), args: subArgs)
                }
                if let substituted = map[name] {
                    if substituted.isNumeric {
                        return .call(name: substituted.descriptionName, args: subArgs)
                    }
                    if case .custom(let newName) = substituted {
                        return .call(name: newName, args: subArgs)
                    }
                }
                return .call(name: name, args: subArgs)
            }
            if case .methodCall(let target, let method, let args) = expr {
                let subArgs = try args.map { try rewriteCallArg($0) }
                if case .variable(let name) = target {
                    if name == "Self", let selfType,
                       let rewritten = LilaTypeChecker.concreteStaticAccessSyntax(
                           concreteType: selfType,
                           member: method,
                           isCall: true,
                           callArgs: subArgs,
                           ctx: ctx
                       ) {
                        return rewritten
                    }
                    if let substituted = map[name] {
                        if let rewritten = LilaTypeChecker.concreteStaticAccessSyntax(
                            concreteType: substituted,
                            member: method,
                            isCall: true,
                            callArgs: subArgs,
                            ctx: ctx
                        ) {
                            return rewritten
                        }
                        if case .custom(let newName) = substituted,
                           newName != name,
                           ctx.callable.activeTypeParams[newName] != nil {
                            return .methodCall(
                                target: .variable(newName),
                                method: method,
                                args: subArgs
                            )
                        }
                    }
                }
                return .methodCall(
                    target: try rewriteExpr(target),
                    method: method,
                    args: subArgs
                )
            }
            if case .genericCall(let name, let typeArgs, let args) = expr,
               let dot = name.firstIndex(of: ".") {
                let ownerName = String(name[..<dot])
                let member = String(name[name.index(after: dot)...])
                let subArgs = try args.map { try rewriteCallArg($0) }
                let subTypeArgs = try typeArgs.map { try rewriteType($0) }
                let ownerSubstitution: LilaType? = {
                    if ownerName == "Self" { return selfType }
                    return map[ownerName]
                }()
                if let substituted = ownerSubstitution {
                    switch substituted {
                    case .generic(let base, let ownerArgs):
                        return .qualifiedGenericCall(
                            typeName: base,
                            typeArgs: ownerArgs,
                            method: member,
                            methodTypeArgs: subTypeArgs,
                            args: subArgs
                        )
                    case .custom(let newName):
                        return .genericMethodCall(
                            target: .variable(newName),
                            method: member,
                            typeArgs: subTypeArgs,
                            args: subArgs
                        )
                    default:
                        break
                    }
                }
                return .genericCall(name: name, typeArgs: subTypeArgs, args: subArgs)
            }
            if case .genericMethodCall(let target, let method, let typeArgs, let args) = expr {
                let subArgs = try args.map { try rewriteCallArg($0) }
                let subTypeArgs = try typeArgs.map { try rewriteType($0) }
                if case .variable(let name) = target {
                    if name == "Self", let selfType {
                        switch selfType {
                        case .generic(let base, let ownerArgs):
                            return .qualifiedGenericCall(
                                typeName: base,
                                typeArgs: ownerArgs,
                                method: method,
                                methodTypeArgs: subTypeArgs,
                                args: subArgs
                            )
                        case .custom(let concreteName):
                            return .genericMethodCall(
                                target: .variable(concreteName),
                                method: method,
                                typeArgs: subTypeArgs,
                                args: subArgs
                            )
                        default:
                            break
                        }
                    }
                    if let substituted = map[name] {
                        switch substituted {
                        case .generic(let base, let ownerArgs):
                            return .qualifiedGenericCall(
                                typeName: base,
                                typeArgs: ownerArgs,
                                method: method,
                                methodTypeArgs: subTypeArgs,
                                args: subArgs
                            )
                        case .custom(let newName):
                            return .genericMethodCall(
                                target: .variable(newName),
                                method: method,
                                typeArgs: subTypeArgs,
                                args: subArgs
                            )
                        default:
                            break
                        }
                    }
                }
                return .genericMethodCall(
                    target: try rewriteExpr(target),
                    method: method,
                    typeArgs: subTypeArgs,
                    args: subArgs
                )
            }
            if case .tryExpr(let inner, _) = expr {
                return .tryExpr(try rewriteExpr(inner), targetResultType: nil)
            }
            if case .closureExpr(
                let annotations,
                let captures,
                let params,
                let returnType,
                let isSingleExprBody,
                let body
            ) = expr {
                let subCaptures = try captures.map { cap -> LilaCaptureSpec in
                    if case .aliasExpr(let alias, let initExpr, let isMut) = cap {
                        return .aliasExpr(alias: alias, expr: try rewriteExpr(initExpr), isMutable: isMut)
                    }
                    return cap
                }
                let subParams = try LilaTypeChecker.substituteClosureParams(
                    params, map: map, selfType: selfType, ctx: ctx
                )
                let subReturn = try LilaTypeChecker.substituteClosureReturnType(
                    returnType, map: map, selfType: selfType, ctx: ctx
                )
                let subBody = try LilaTypeChecker.substituteStmts(
                    body, map: map, selfType: selfType, ctx: ctx
                )
                return .closureExpr(
                    annotations: annotations,
                    captures: subCaptures,
                    params: subParams,
                    returnType: subReturn,
                    isSingleExprBody: isSingleExprBody,
                    body: subBody
                )
            }
            return try expr.mapChildren(&self)
        }

        /// Non-optional entry point used by the substitution API; this rewriter
        /// never removes statements. Declarations are handled before delegating
        /// because they scope their type-parameter maps and use raw conformance
        /// substitution rather than the default child rewrites.
        mutating func rewriteStmtRequired(_ stmt: LilaStmt) throws -> LilaStmt {
            switch stmt {
            case .moduleHeader, .moduleDecl, .openDecl, .strictnessDirective, .documented:
                return stmt

            case .allowWarnings:
                return try stmt.mapChildren(&self)

            case .funcDecl(let visibility, let annotations, let isComptime, let name,
                           let typeParams, let params, let returnType, let isSingleExprBody,
                           let body, let whereDecls):
                return try rewriteFuncDecl(
                    visibility: visibility,
                    annotations: annotations,
                    isComptime: isComptime,
                    name: name,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    whereDecls: whereDecls
                )

            case .structDecl(let visibility, let isLocal, let name, let typeParams,
                             let conformances, let fields, let deinitBody):
                return try rewriteStructDecl(
                    visibility: visibility,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    fields: fields,
                    deinitBody: deinitBody
                )

            case .unionDecl(let visibility, let annotations, let name, let typeParams,
                            let conformances, let variants, let associatedTypes,
                            let methods, let operators):
                return try rewriteUnionDecl(
                    visibility: visibility,
                    annotations: annotations,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants,
                    associatedTypes: associatedTypes,
                    methods: methods,
                    operators: operators
                )

            case .objectDecl(let visibility, let annotations, let isSynchronized, let isIsolated,
                             let isLocal, let name, let typeParams, let conformances,
                             let associatedTypes, let fields, let initializer, let deinitDecl,
                             let methods, let operators, let whereDecls):
                return try rewriteObjectDecl(
                    visibility: visibility,
                    annotations: annotations,
                    isSynchronized: isSynchronized,
                    isIsolated: isIsolated,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: associatedTypes,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: operators,
                    whereDecls: whereDecls
                )

            case .newtypeDecl(let visibility, let name, let underlyingType, let conformances):
                return try rewriteNewtypeDecl(
                    visibility: visibility,
                    name: name,
                    underlyingType: underlyingType,
                    conformances: conformances
                )

            case .aliasDecl(let visibility, let name, let target):
                return rewriteAliasDecl(visibility: visibility, name: name, target: target)

            case .genericAliasDecl(let visibility, let name, let typeParams, let targetType):
                return try rewriteGenericAliasDecl(
                    visibility: visibility,
                    name: name,
                    typeParams: typeParams,
                    targetType: targetType
                )

            case .typespecDecl(let visibility, let name, let isSealed, let typeParams,
                               let permittedTypes, let body):
                return try rewriteTypespecDecl(
                    visibility: visibility,
                    name: name,
                    isSealed: isSealed,
                    typeParams: typeParams,
                    permittedTypes: permittedTypes,
                    body: body
                )

            case .closureDecl(let annotations, let name, let captures, let params,
                              let returnType, let isSingleExprBody, let body, let whereDecls):
                return try rewriteClosureDecl(
                    annotations: annotations,
                    name: name,
                    captures: captures,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    whereDecls: whereDecls
                )

            case .comptimeIf(let payload):
                return .comptimeIf(payload.applyingSubstitution(map: map, selfType: selfType))

            case .comptimeMatch(let payload):
                return .comptimeMatch(payload.applyingSubstitution(map: map, selfType: selfType))

            case .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
                 .returnStmt, .block, .matchStmt, .aliasTypeDecl, .comptimeBlock,
                 .stmtWithWhere, .expr:
                return try stmt.mapChildren(&self)
            }
        }

        private func rewriteFuncDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isComptime: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            params: [LilaParam],
            returnType: LilaType,
            isSingleExprBody: Bool,
            body: [LilaStmt],
            whereDecls: [LilaStmt]
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: selfType, ctx: ctx
            )
            let subParams = try LilaTypeChecker.substituteParams(
                params, map: innerMap, selfType: selfType, ctx: ctx
            )
            let subReturn = try LilaTypeChecker.substituteType(
                returnType, map: innerMap, selfType: selfType, ctx: ctx
            )
            let subBody = try LilaTypeChecker.substituteStmts(
                body, map: innerMap, selfType: selfType, ctx: ctx
            )
            let subWhere = try LilaTypeChecker.substituteStmts(
                whereDecls, map: innerMap, selfType: selfType, ctx: ctx
            )
            return .funcDecl(
                visibility: visibility,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: subTypeParams,
                params: subParams,
                returnType: subReturn,
                isSingleExprBody: isSingleExprBody,
                body: subBody,
                whereDecls: subWhere
            )
        }

        private func rewriteStructDecl(
            visibility: LilaVisibility,
            isLocal: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            fields: [LilaStructField],
            deinitBody: [LilaStmt]?
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: nil, ctx: ctx
            )
            let subConformances = LilaTypeChecker.substituteConformances(conformances, map: innerMap)
            let subFields = try fields.map {
                LilaStructField(
                    name: $0.name,
                    type: try LilaTypeChecker.substituteType(
                        $0.type, map: innerMap, selfType: nil, ctx: ctx
                    )
                )
            }
            let subDeinit = try deinitBody.map {
                try LilaTypeChecker.substituteStmts($0, map: innerMap, selfType: nil, ctx: ctx)
            }
            return .structDecl(
                visibility: visibility,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConformances,
                fields: subFields,
                deinitBody: subDeinit
            )
        }

        private func rewriteUnionDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            name: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            variants: [LilaUnionVariant],
            associatedTypes: [LilaAssociatedTypeBinding],
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl]
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: nil, ctx: ctx
            )
            let subConformances = LilaTypeChecker.substituteConformances(conformances, map: innerMap)
            let subVariants = try variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(
                            name: $0.name,
                            type: try LilaTypeChecker.substituteType(
                                $0.type, map: innerMap, selfType: nil, ctx: ctx
                            )
                        )
                    }
                )
            }
            let subAssociated = try associatedTypes.map {
                LilaAssociatedTypeBinding(
                    name: $0.name,
                    type: try LilaTypeChecker.substituteType(
                        $0.type, map: innerMap, selfType: nil, ctx: ctx
                    ),
                    allowedWarnings: $0.allowedWarnings
                )
            }
            let (subMethods, subOperators) = try LilaTypeChecker.substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            return .unionDecl(
                visibility: visibility,
                annotations: annotations,
                name: name,
                typeParams: subTypeParams,
                conformances: subConformances,
                variants: subVariants,
                associatedTypes: subAssociated,
                methods: subMethods,
                operators: subOperators
            )
        }

        private func rewriteObjectDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isSynchronized: Bool,
            isIsolated: Bool,
            isLocal: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            associatedTypes: [LilaAssociatedTypeBinding],
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            deinitDecl: LilaObjectDeinit?,
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            whereDecls: [LilaStmt]
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: nil, ctx: ctx
            )
            let subConformances = LilaTypeChecker.substituteConformances(conformances, map: innerMap)
            let subAssociated = try associatedTypes.map {
                LilaAssociatedTypeBinding(
                    name: $0.name,
                    type: try LilaTypeChecker.substituteType(
                        $0.type, map: innerMap, selfType: nil, ctx: ctx
                    ),
                    allowedWarnings: $0.allowedWarnings
                )
            }
            let subFields = try fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try LilaTypeChecker.substituteType(
                        $0.type, map: innerMap, selfType: nil, ctx: ctx
                    ),
                    defaultValue: try $0.defaultValue.map {
                        try LilaTypeChecker.substituteExpr(
                            $0, map: innerMap, selfType: nil, ctx: ctx
                        )
                    },
                    docComment: $0.docComment,
                    allowedWarnings: $0.allowedWarnings
                )
            }
            let subInit: LilaObjectInit? = try initializer.map {
                try LilaTypeChecker.substituteObjectInit($0, map: innerMap, ctx: ctx)
            }
            let subDeinit: LilaObjectDeinit? = try deinitDecl.map {
                try LilaTypeChecker.substituteObjectDeinit($0, map: innerMap, ctx: ctx)
            }
            let (subMethods, subOperators) = try LilaTypeChecker.substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            let subWhere = try LilaTypeChecker.substituteStmts(
                whereDecls, map: innerMap, selfType: nil, ctx: ctx
            )
            return .objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConformances,
                associatedTypes: subAssociated,
                fields: subFields,
                initializer: subInit,
                deinitDecl: subDeinit,
                methods: subMethods,
                operators: subOperators,
                whereDecls: subWhere
            )
        }

        private func rewriteNewtypeDecl(
            visibility: LilaVisibility,
            name: String,
            underlyingType: LilaType,
            conformances: [LilaTypespecRef]
        ) throws -> LilaStmt {
            let subUnderlying = try LilaTypeChecker.substituteType(
                underlyingType, map: map, selfType: nil, ctx: ctx
            )
            let subConformances = LilaTypeChecker.substituteConformances(conformances, map: map)
            return .newtypeDecl(
                visibility: visibility,
                name: name,
                underlyingType: subUnderlying,
                conformances: subConformances
            )
        }

        private func rewriteAliasDecl(
            visibility: LilaVisibility,
            name: String,
            target: String
        ) -> LilaStmt {
            if let substituted = map[target] {
                if case .constant(.function(let functionName)) = substituted {
                    return .aliasDecl(visibility: visibility, name: name, target: functionName)
                }
                return .aliasTypeDecl(visibility: visibility, name: name, targetType: substituted)
            }
            return .aliasDecl(visibility: visibility, name: name, target: target)
        }

        private func rewriteGenericAliasDecl(
            visibility: LilaVisibility,
            name: String,
            typeParams: [LilaTypeParam],
            targetType: LilaType
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: nil, ctx: ctx
            )
            let subTarget = try LilaTypeChecker.substituteType(
                targetType, map: innerMap, selfType: nil, ctx: ctx
            )
            return .genericAliasDecl(
                visibility: visibility,
                name: name,
                typeParams: subTypeParams,
                targetType: subTarget
            )
        }

        private func rewriteTypespecDecl(
            visibility: LilaVisibility,
            name: String,
            isSealed: Bool,
            typeParams: [LilaTypeParam],
            permittedTypes: [String]?,
            body: LilaTypespecExpr?
        ) throws -> LilaStmt {
            let (subTypeParams, innerMap) = try LilaTypeChecker.substituteTypeParams(
                typeParams, map: map, selfType: nil, ctx: ctx
            )
            let subBody = body.map {
                LilaTypeChecker.substituteTypespecExprRaw($0, map: innerMap, selfType: nil)
            }
            return .typespecDecl(
                visibility: visibility,
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                permittedTypes: permittedTypes,
                body: subBody
            )
        }

        private mutating func rewriteClosureDecl(
            annotations: LilaAnnotations,
            name: String,
            captures: [LilaCaptureSpec],
            params: [LilaParam],
            returnType: LilaType?,
            isSingleExprBody: Bool,
            body: [LilaStmt],
            whereDecls: [LilaStmt]
        ) throws -> LilaStmt {
            let subCaptures = try captures.map { cap -> LilaCaptureSpec in
                if case .aliasExpr(let alias, let initExpr, let isMut) = cap {
                    return .aliasExpr(alias: alias, expr: try rewriteExpr(initExpr), isMutable: isMut)
                }
                return cap
            }
            let subParams = try LilaTypeChecker.substituteClosureParams(
                params, map: map, selfType: selfType, ctx: ctx
            )
            let subReturn = try LilaTypeChecker.substituteClosureReturnType(
                returnType, map: map, selfType: selfType, ctx: ctx
            )
            let subBody = try LilaTypeChecker.substituteStmts(
                body, map: map, selfType: selfType, ctx: ctx
            )
            let subWhere = try LilaTypeChecker.substituteStmts(
                whereDecls, map: map, selfType: selfType, ctx: ctx
            )
            return .closureDecl(
                annotations: annotations,
                name: name,
                captures: subCaptures,
                params: subParams,
                returnType: subReturn,
                isSingleExprBody: isSingleExprBody,
                body: subBody,
                whereDecls: subWhere
            )
        }
    }

    static func substituteStmt(
        _ stmt: LilaStmt,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaStmt {
        var rewriter = TypeSubstitutionRewriter(map: map, selfType: selfType, ctx: ctx)
        return try rewriter.rewriteStmtRequired(stmt)
    }

    static func substituteExpr(
        _ expr: LilaExpr,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaExpr {
        var rewriter = TypeSubstitutionRewriter(map: map, selfType: selfType, ctx: ctx)
        return try rewriter.rewriteExpr(expr)
    }

    static func substitutePattern(
        _ pattern: LilaPattern,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaPattern {
        switch pattern {
        case .wildcard, .identifier, .binding, .mutableBinding,
             .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .tuple(let subs):
            return .tuple(try subs.map { try substitutePattern($0, map: map, selfType: selfType, ctx: ctx) })
        case .variant(let typeName, let name, let subs):
            let resolvedTypeName: String?
            if let tn = typeName, let sub = map[tn] {
                resolvedTypeName = mangleType(sub)
            } else {
                resolvedTypeName = typeName
            }
            return .variant(
                typeName: resolvedTypeName,
                name: name,
                subpatterns: try subs.map { try substitutePattern($0, map: map, selfType: selfType, ctx: ctx) }
            )
        }
    }

    /// Expression that stands for a substituted compile-time parameter inside a monomorphized body.
    private static func comptimeValueExpr(_ value: LilaConstValue, declared: LilaType?) -> LilaExpr {
        switch value {
        case .bool(let b):
            return .boolean(b)
        case .string(let s):
            return .string(s)
        case .function(let name):
            return .functionRef(name)
        case .int(let v):
            let literal: LilaExpr = v < 0
                ? .unary(op: .negate, expr: .intLiteral(String(v.magnitude)))
                : .intLiteral(String(v))
            let typeName = (declared ?? .int64).descriptionName
            return .call(name: typeName, args: [LilaCallArg(expr: literal)])
        }
    }
}
