// TypeSubstitution.swift
//
// Generic type unification, associated type resolution, and AST statement/expression
// type substitution (`LilaTypeChecker` extension).

import Foundation

extension LilaTypeChecker {
    // MARK: - Type Unification & Substitution

    static func unifyType(
        pattern: LilaType,
        concrete: LilaType,
        typeParamNames: Set<String>,
        bindings: inout [String: LilaType],
        allowTopLevelPointerCoercion: Bool = false
    ) -> Bool {
        switch pattern {
        case .custom(let pName) where typeParamNames.contains(pName):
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

        case .pointer(let pKind, let pPointee):
            if allowTopLevelPointerCoercion {
                let cPointee = concrete.pointeeType ?? concrete
                return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)
            }
            guard case .pointer(let cKind, let cPointee) = concrete, pKind == cKind else { return false }
            return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)

        case .function(let pParams, let pRet, let pEffects, let pPure):
            guard case .function(let cParams, let cRet, let cEffects, let cPure) = concrete,
                  pParams.count == cParams.count,
                  cEffects.isSubset(of: pEffects),
                  (!pPure || cPure) else {
                return false
            }
            for (pArg, cArg) in zip(pParams, cParams) {
                if !unifyType(pattern: pArg, concrete: cArg, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .invocation(let pRet, _, _):
            guard case .invocation(let cRet, _, _) = concrete else {
                return false
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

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

        default:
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
        case .generic(let name, let args):
            let subArgs = args.map { substituteTypeRaw($0, map: map, selfType: selfType) }
            return .generic(name: name, args: subArgs)
        case .buffer(let elem):
            return .buffer(substituteTypeRaw(elem, map: map, selfType: selfType))
        case .pointer(let kind, let pointee):
            return .pointer(kind, substituteTypeRaw(pointee, map: map, selfType: selfType))
        case .associated(let base, let member):
            let subBase = substituteTypeRaw(base, map: map, selfType: selfType)
            return .associated(base: subBase, member: member)
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: params.map { substituteTypeRaw($0, map: map, selfType: selfType) },
                returnType: substituteTypeRaw(returnType, map: map, selfType: selfType),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: substituteTypeRaw(returnType, map: map, selfType: selfType),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: substituteTypeRaw(returnType, map: map, selfType: selfType))
        case .localComposite(let inner):
            return .localComposite(substituteTypeRaw(inner, map: map, selfType: selfType))
        default:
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
            let subMembers: [LilaTypespecMember] = members.map { m in
                switch m {
                case .associatedType(let name, let constraint):
                    let subC = constraint.map { substituteTypespecExprRaw($0, map: map, selfType: selfType) }
                    return .associatedType(name: name, constraint: subC)
                case .field(let isMutable, let name, let type):
                    return .field(isMutable: isMutable, name: name, type: substituteTypeRaw(type, map: map, selfType: selfType))
                case .method(let annotations, let isMutating, let name, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                    }
                    let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
                    return .method(annotations: annotations, isMutating: isMutating, name: name, params: subParams, returnType: subRet)
                case .operatorReq(let annotations, let op, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType), isTake: $0.isTake)
                    }
                    let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
                    return .operatorReq(annotations: annotations, op: op, params: subParams, returnType: subRet)
                }
            }
            return .behavioral(members: subMembers)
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

    static func resolveAssociatedType(
        _ type: LilaType,
        ctx: CheckContext
    ) throws -> LilaType {
        switch type {
        case .associated(let base, let member):
            let resolvedBase = try resolveAssociatedType(base, ctx: ctx)
            if resolvedBase == .selfType {
                if let bound = ctx.currentAssociatedTypes[member] {
                    return bound
                }
                if let selfType = ctx.currentSelfType {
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

        case .generic(let name, let args):
            let resolvedArgs = try args.map { try resolveAssociatedType($0, ctx: ctx) }
            return .generic(name: name, args: resolvedArgs)
        case .buffer(let elem):
            return .buffer(try resolveAssociatedType(elem, ctx: ctx))
        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveAssociatedType(pointee, ctx: ctx))

        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map { try resolveAssociatedType($0, ctx: ctx) },
                returnType: try resolveAssociatedType(returnType, ctx: ctx),
                effects: effects,
                isPure: isPure
            )

        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: try resolveAssociatedType(returnType, ctx: ctx),
                effects: effects,
                isPure: isPure
            )

        case .threadHandle(let returnType):
            return .threadHandle(returnType: try resolveAssociatedType(returnType, ctx: ctx))

        case .localComposite(let inner):
            return try resolveAssociatedType(inner, ctx: ctx)

        default:
            return type
        }
    }

    static func substituteType(
        _ type: LilaType,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaType {
        let raw = substituteTypeRaw(type, map: map, selfType: selfType)
        return try resolveAssociatedType(raw, ctx: ctx)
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
                return LilaTypeParam(name: tp.name, constraint: subConstraint, kind: .type)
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

    static func substituteMethodsAndOperators(
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> ([LilaObjectMethod], [LilaOperatorDecl]) {
        let subMethods = try methods.map { m in
            let subParams = try m.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(m.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try m.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaObjectMethod(
                annotations: m.annotations,
                visibility: m.visibility,
                isMutating: m.isMutating,
                name: m.name,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )
        }
        let subOps = try operators.map { op in
            let subParams = try op.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(op.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try op.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try op.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaOperatorDecl(
                annotations: op.annotations,
                visibility: op.visibility,
                op: op.op,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )
        }
        return (subMethods, subOps)
    }

    static func substituteStmt(
        _ stmt: LilaStmt,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaStmt {
        switch stmt {
        case .moduleHeader, .moduleDecl, .openDecl, .strictnessDirective, .documented:
            return stmt

        case .letDecl(let vis, let name, let type, let value):
            let subType = try type.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subVal = try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            return .letDecl(visibility: vis, name: name, type: subType, value: subVal)

        case .varDecl(let name, let type, let value):
            let subType = try type.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subVal = try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            return .varDecl(name: name, type: subType, value: subVal)

        case .assignment(let name, let value):
            return .assignment(name: name, value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                member: member,
                value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            )

        case .subscriptAssignment(let target, let index, let value):
            return .subscriptAssignment(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                index: try substituteExpr(index, map: map, selfType: selfType, ctx: ctx),
                value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            )

        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: try substituteExpr(cond, map: map, selfType: selfType, ctx: ctx),
                thenBranch: try thenBranch.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                elseBranch: try elseBranch.map { try $0.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) } }
            )

        case .whileLoop(let cond, let body):
            return .whileLoop(
                cond: try substituteExpr(cond, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forLoop(let varName, let start, let end, let body):
            return .forLoop(
                varName: varName,
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return .forRangeLoop(
                varName: varName,
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                isInclusive: isInclusive,
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forEachLoop(let varName, let mode, let collection, let body):
            return .forEachLoop(
                varName: varName,
                mode: mode,
                collection: try substituteExpr(collection, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .breakStmt, .continueStmt:
            return stmt

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let ret, let body, let whereDecls):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: selfType, ctx: ctx)
            let subParams = try params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(ret, map: innerMap, selfType: selfType, ctx: ctx)
            let subBody = try body.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
            let subWhere = try whereDecls.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
            return .funcDecl(
                visibility: vis,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: subTypeParams,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )

        case .matchStmt(let subject, let arms):
            let subSubject = try substituteExpr(subject, map: map, selfType: selfType, ctx: ctx)
            let subArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: arm.pattern,
                    guardExpr: try arm.guardExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    body: try arm.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchStmt(subject: subSubject, arms: subArms)

        case .structDecl(let vis, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subFields = try fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let subDeinit = try deinitBody.map { try $0.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) } }
            return .structDecl(
                visibility: vis,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                fields: subFields,
                deinitBody: subDeinit
            )

        case .unionDecl(let vis, let annotations, let name, let typeParams, let conformances, let variants, let assocTypes, let methods, let operators):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subVariants = try variants.map { v in
                LilaUnionVariant(
                    name: v.name,
                    fields: try v.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
                    }
                )
            }
            let subAssoc = try assocTypes.map {
                LilaAssociatedTypeBinding(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let (subMethods, subOps) = try substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            return .unionDecl(
                visibility: vis,
                annotations: annotations,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                variants: subVariants,
                associatedTypes: subAssoc,
                methods: subMethods,
                operators: subOps
            )

        case .objectDecl(let vis, let annotations, let isSynchronized, let isIsolated, let isLocal, let name, let typeParams, let conformances, let assocTypes, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subAssoc = try assocTypes.map {
                LilaAssociatedTypeBinding(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let subFields = try fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx),
                    defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: innerMap, selfType: nil, ctx: ctx) }
                )
            }
            let subInit: LilaObjectInit? = try initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let b = try initDef.body.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                let w = try initDef.whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: b, whereDecls: w)
            }
            let subDeinit: LilaObjectDeinit? = try deinitDecl.map { deinitDef in
                let b = try deinitDef.body.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                let w = try deinitDef.whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                return LilaObjectDeinit(annotations: deinitDef.annotations, body: b, whereDecls: w)
            }
            let (subMethods, subOps) = try substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            let subWhere = try whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
            return .objectDecl(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                deinitDecl: subDeinit,
                methods: subMethods,
                operators: subOps,
                whereDecls: subWhere
            )

        case .newtypeDecl(let vis, let name, let underlyingType, let conformances):
            let subUnderlying = try substituteType(underlyingType, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: map, selfType: nil) })
            }
            return .newtypeDecl(visibility: vis, name: name, underlyingType: subUnderlying, conformances: subConf)

        case .aliasDecl(let vis, let name, let target):
            if let sub = map[target] {
                if case .constant(.function(let fname)) = sub {
                    return .aliasDecl(visibility: vis, name: name, target: fname)
                }
                return .aliasTypeDecl(visibility: vis, name: name, targetType: sub)
            }
            return stmt

        case .aliasTypeDecl(let vis, let name, let targetType):
            return .aliasTypeDecl(visibility: vis, name: name, targetType: try substituteType(targetType, map: map, selfType: selfType, ctx: ctx))

        case .genericAliasDecl(let vis, let name, let typeParams, let targetType):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subTarget = try substituteType(targetType, map: innerMap, selfType: nil, ctx: ctx)
            return .genericAliasDecl(visibility: vis, name: name, typeParams: subTypeParams, targetType: subTarget)

        case .typespecDecl(let vis, let name, let isSealed, let typeParams, let permittedTypes, let body):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subBody = body.map { substituteTypespecExprRaw($0, map: innerMap, selfType: nil) }
            return .typespecDecl(
                visibility: vis,
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                permittedTypes: permittedTypes,
                body: subBody
            )

        case .comptimeBlock(let body):
            return .comptimeBlock(try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) })

        case .block(let body):
            return .block(try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) })

        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingle, let body, let whereDecls):
            let subParams = try params.map { p in
                let subT: LilaType = (p.type == .inferred) ? .inferred : try substituteType(p.type, map: map, selfType: selfType, ctx: ctx)
                return LilaParam(name: p.name, type: subT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
            }
            let subRet: LilaType? = try ret.map { rt in
                rt == .inferred ? .inferred : try substituteType(rt, map: map, selfType: selfType, ctx: ctx)
            }
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .closureDecl(
                annotations: ann,
                name: name,
                captures: captures,
                params: subParams,
                returnType: subRet,
                isSingleExprBody: isSingle,
                body: subBody,
                whereDecls: subWhere
            )

        case .stmtWithWhere(let innerStmt, let whereDecls):
            return .stmtWithWhere(
                stmt: try substituteStmt(innerStmt, map: map, selfType: selfType, ctx: ctx),
                whereDecls: try whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .expr(let expr):
            return .expr(try substituteExpr(expr, map: map, selfType: selfType, ctx: ctx))
        }
    }

    static func substituteExpr(
        _ expr: LilaExpr,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaExpr {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef:
            return expr

        case .variable(let name):
            if case .constant(let c)? = map[name] {
                return comptimeValueExpr(c, declared: map["#type:" + name])
            }
            return expr

        case .functionRef:
            return expr

        case .callValue(let callee, let args):
            return .callValue(
                callee: try substituteExpr(callee, map: map, selfType: selfType, ctx: ctx),
                args: try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            )

        case .numericConvert(let target, let inner):
            return .numericConvert(
                target: try substituteType(target, map: map, selfType: selfType, ctx: ctx),
                expr: try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx)
            )

        case .unary(let op, let inner):
            return .unary(op: op, expr: try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .binary(let op, let lhs, let rhs):
            return .binary(
                op: op,
                lhs: try substituteExpr(lhs, map: map, selfType: selfType, ctx: ctx),
                rhs: try substituteExpr(rhs, map: map, selfType: selfType, ctx: ctx)
            )

        case .call(let name, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            if case .constant(.function(let fname))? = map[name] {
                return .callValue(callee: .functionRef(fname), args: subArgs)
            }
            return .call(name: name, args: subArgs)

        case .genericCall(let name, let typeArgs, let args):
            let subTypeArgs = try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .genericCall(name: name, typeArgs: subTypeArgs, args: subArgs)

        case .memberAccess(let target, let member):
            return .memberAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                member: member
            )

        case .methodCall(let target, let method, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .methodCall(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                method: method,
                args: subArgs
            )

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let subTypeArgs = try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map { arr in
                try arr.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            }
            return .qualifiedVariant(typeName: typeName, typeArgs: subTypeArgs, variant: variant, args: subArgs)

        case .variantCandidates(let unionNames, let variant, let args):
            let subArgs = try args.map { arr in
                try arr.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            }
            return .variantCandidates(unionNames: unionNames, variant: variant, args: subArgs)

        case .constructUnion(let typeName, let variant, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .constructUnion(typeName: typeName, variant: variant, args: subArgs)

        case .arrayLiteral(let elems):
            return .arrayLiteral(try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                index: try substituteExpr(index, map: map, selfType: selfType, ctx: ctx)
            )

        case .rangeExpr(let start, let end, let isInclusive):
            return .rangeExpr(
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                isInclusive: isInclusive
            )

        case .rangeSlice(let target, let start, let end, let isInclusive):
            return .rangeSlice(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                start: try start.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                end: try end.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                isInclusive: isInclusive
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) },
                args: try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .constructBuffer(let elems, let capacity):
            return .constructBuffer(
                elements: try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                capacity: capacity
            )

        case .constructObjectDirect(let typeName, let fields):
            return .constructObjectDirect(
                typeName: typeName,
                fields: try fields.map { LilaFieldInit(name: $0.name, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx)) }
            )

        case .comptimeExpr(let inner):
            return .comptimeExpr(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .compileError(let msg):
            return .compileError(try substituteExpr(msg, map: map, selfType: selfType, ctx: ctx))

        case .reflectCall(let method, let targetType, let args):
            let subTarget = try targetType.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) }
            return .reflectCall(method: method, targetType: subTarget, args: subArgs)

        case .take(let inner):
            return .take(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .mutBorrow(let inner):
            return .mutBorrow(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .optionalTake(let target, let unionType):
            return .optionalTake(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                unionType: try substituteType(unionType, map: map, selfType: selfType, ctx: ctx)
            )

        case .convertPointer(let kind, let value):
            return .convertPointer(kind: kind, expr: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .invocation(let inner):
            return .invocation(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .createInvocation(let fnName, let args, let movedVars):
            return .createInvocation(
                functionName: fnName,
                args: try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                movedVars: movedVars
            )

        case .tryExpr(let inner, _):
            return .tryExpr(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx), targetResultType: nil)

        case .closureExpr(let ann, let captures, let params, let ret, let isSingle, let body):
            let subParams = try params.map { p in
                let subT: LilaType = (p.type == .inferred) ? .inferred : try substituteType(p.type, map: map, selfType: selfType, ctx: ctx)
                return LilaParam(name: p.name, type: subT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
            }
            let subRet: LilaType? = try ret.map { rt in
                rt == .inferred ? .inferred : try substituteType(rt, map: map, selfType: selfType, ctx: ctx)
            }
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .closureExpr(
                annotations: ann,
                captures: captures,
                params: subParams,
                returnType: subRet,
                isSingleExprBody: isSingle,
                body: subBody
            )

        case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
            let subCaptures = try captures.map { c in
                LilaLoweredCapture(
                    name: c.name,
                    type: try substituteType(c.type, map: map, selfType: selfType, ctx: ctx),
                    initExpr: try substituteExpr(c.initExpr, map: map, selfType: selfType, ctx: ctx),
                    isOwnedMove: c.isOwnedMove
                )
            }
            let subParams = try params.map { p in
                LilaParam(
                    name: p.name,
                    type: try substituteType(p.type, map: map, selfType: selfType, ctx: ctx),
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable
                )
            }
            let subRet = try substituteType(ret, map: map, selfType: selfType, ctx: ctx)
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .loweredClosure(
                name: name,
                annotations: ann,
                captures: subCaptures,
                params: subParams,
                returnType: subRet,
                body: subBody
            )

        case .matchExpr(let subject, let arms):
            let subSubject = try substituteExpr(subject, map: map, selfType: selfType, ctx: ctx)
            let subArms = try arms.map { arm in
                LilaMatchExprArm(
                    pattern: arm.pattern,
                    guardExpr: try arm.guardExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    statements: try arm.statements.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                    valueExpr: try arm.valueExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchExpr(subject: subSubject, arms: subArms)
        }
    }

    /// Expression that stands for a substituted compile-time parameter inside a monomorphized body.
    static func comptimeValueExpr(_ value: LilaConstValue, declared: LilaType?) -> LilaExpr {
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
