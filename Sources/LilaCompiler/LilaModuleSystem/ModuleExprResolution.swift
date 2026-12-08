// ModuleExprResolution.swift
//
// Expression, pattern, closure, and module-qualified chain resolution
// for `ModuleResolutionContext`.

import Foundation

extension ModuleResolutionContext {
    func appendBuiltinUnionVariantCandidates(for name: String, to unionNames: inout [String]) {
        if (name == "Ok" || name == "Err") && !unionNames.contains("Result") {
            unionNames.append("Result")
        }
        if (name == "Some" || name == "None") && !unionNames.contains("Optional") {
            unionNames.append("Optional")
        }
        if ["Single", "Multiple", "Sync", "Local", "NotAPointer", "Isolated"].contains(name) && !unionNames.contains("ReflectPointerAccess") {
            unionNames.append("ReflectPointerAccess")
        }
    }

    func resolveModulePrefixedExprChain(
        _ chain: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope]
    ) throws -> (canonicalName: String, remaining: [String])? {
        guard let first = chain.first, first != "reflect", first != "self" else { return nil }
        guard case .module(let startMod) = try LilaModuleSystem.lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) else {
            return nil
        }
        let (decl, remaining) = try LilaModuleSystem.walkModulePathToDecl(
            Array(chain.dropFirst()),
            startModule: startMod,
            fullPath: chain.joined(separator: "."),
            viewerModule: moduleID,
            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
            asType: false,
            tree: tree
        )
        return (decl.canonicalName, remaining)
    }

    func resolveClosureParts(
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        retType: LilaType?,
        body: [LilaStmt],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        strictness: LilaStrictnessLevel,
        registerLocalName: String? = nil
    ) throws -> (params: [LilaParam], returnType: LilaType?, body: [LilaStmt]) {
        let resParams = try resolveParams(
            params,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            activeTypeParams: activeTypeParams,
            assocNames: [],
            preserveInferred: true
        )
        let resRet: LilaType? = try retType.map { rt in
            rt == .inferred ? .inferred : try resolveType(rt, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
        }
        var bodyScopes = localScopes
        if let registerLocalName {
            bodyScopes[bodyScopes.count - 1].valueLocals.insert(registerLocalName)
        }
        var closureLocals = Set(resParams.map(\.name))
        for cap in captures {
            switch cap {
            case .copyPath(let path):
                if path.count == 1 { closureLocals.insert(path[0]) }
            case .moveVar(let v):
                closureLocals.insert(v)
            case .aliasPath(let alias, _):
                closureLocals.insert(alias)
            }
        }
        bodyScopes.append(LocalScope(valueLocals: closureLocals))
        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
        return (resParams, resRet, resBody)
    }

    func resolveExpr(
        _ expr: LilaExpr,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>
    ) throws -> LilaExpr {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .boolean, .selfRef,
             .functionRef, .constructUnion, .constructObjectDirect, .variantCandidates:
            return expr

        case .numericConvert(let target, let inner):
            return .numericConvert(
                target: try resolveType(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: []),
                expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            )

        case .variable(let name):
            switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
            case .localBinding:
                return .variable(name)
            case .module:
                throw LilaCompileError.moduleUsedAsValue(name)
            case .declaration(let decl):
                return .variable(decl.canonicalName)
            case .unionVariants(var unionNames):
                appendBuiltinUnionVariantCandidates(for: name, to: &unionNames)
                if unionNames.count == 1 {
                    return .memberAccess(target: .variable(unionNames[0]), member: name)
                }
                return .variantCandidates(unionNames: unionNames, variant: name, args: nil)
            case .none:
                return .variable(name)
            }

        case .unary(let op, let inner):
            return .unary(op: op, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .binary(let op, let lhs, let rhs):
            return .binary(
                op: op,
                lhs: try resolveExpr(lhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                rhs: try resolveExpr(rhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            )

        case .call(let name, let args):
            let resArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
            }
            switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
            case .localBinding:
                return .call(name: name, args: resArgs)
            case .module:
                throw LilaCompileError.moduleUsedAsValue(name)
            case .declaration(let decl):
                return .call(name: decl.canonicalName, args: resArgs)
            case .unionVariants(var unionNames):
                appendBuiltinUnionVariantCandidates(for: name, to: &unionNames)
                if unionNames.count == 1 {
                    return .methodCall(target: .variable(unionNames[0]), method: name, args: resArgs)
                }
                return .variantCandidates(unionNames: unionNames, variant: name, args: resArgs)
            case .none:
                return .call(name: name, args: resArgs)
            }

        case .genericCall(let name, let typeArgs, let args):
            let resTypeArgs = try typeArgs.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            }
            let resArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
            }
            let resolvedName: String
            if name.contains(".") {
                resolvedName = try LilaModuleSystem.resolveDottedDeclName(
                    name.split(separator: ".").map(String.init),
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    asType: false,
                    ignoreValueLocals: false,
                    tree: tree,
                    openTracker: openTracker
                )
            } else {
                switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                case .module:
                    throw LilaCompileError.moduleUsedAsValue(name)
                case .declaration(let decl):
                    resolvedName = decl.canonicalName
                case .localBinding, .unionVariants, .none:
                    resolvedName = name
                }
            }
            return .genericCall(name: resolvedName, typeArgs: resTypeArgs, args: resArgs)

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let resTypeArgs = try typeArgs.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            }
            let resArgs = try args?.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
            }
            let resolvedUnion = try resolveNamedTypeOrTypespec(typeName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            return .qualifiedVariant(typeName: resolvedUnion, typeArgs: resTypeArgs, variant: variant, args: resArgs)

        case .memberAccess:
            if let chain = LilaModuleSystem.extractDottedExprChain(expr),
               let resolved = try resolveModulePrefixedExprChain(chain, in: moduleID, openScopeID: openScopeID, localScopes: localScopes) {
                var current: LilaExpr = .variable(resolved.canonicalName)
                for rem in resolved.remaining {
                    current = .memberAccess(target: current, member: rem)
                }
                return current
            }
            guard case .memberAccess(let target, let member) = expr else { return expr }
            return .memberAccess(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                member: member
            )

        case .methodCall(let target, let method, let args):
            let resArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
            }
            if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
               let resolved = try resolveModulePrefixedExprChain(prefixChain + [method], in: moduleID, openScopeID: openScopeID, localScopes: localScopes) {
                if resolved.remaining.isEmpty {
                    return .call(name: resolved.canonicalName, args: resArgs)
                }
                var current: LilaExpr = .variable(resolved.canonicalName)
                for rem in resolved.remaining.dropLast() {
                    current = .memberAccess(target: current, member: rem)
                }
                return .methodCall(target: current, method: resolved.remaining.last!, args: resArgs)
            }
            return .methodCall(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                method: method,
                args: resArgs
            )

        case .callValue(let callee, let args):
            return .callValue(
                callee: try resolveExpr(callee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                args: try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                }
            )

        case .arrayLiteral(let elems):
            let resElems = try elems.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            }
            if case .declaration(let decl) = try LilaModuleSystem.lookupUnqualified("Array", in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker),
               decl.canonicalName == LilaStdlibNames.array {
                return .arrayLiteral(resElems)
            }
            return .unopenedArrayLiteral(resElems)

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                index: try resolveExpr(index, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            )

        case .rangeExpr(let start, let end, let isInclusive):
            return .rangeExpr(
                start: try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                end: try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                isInclusive: isInclusive
            )

        case .rangeSlice(let target, let start, let end, let isInclusive):
            return .rangeSlice(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                start: try start.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                end: try end.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                isInclusive: isInclusive
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: try typeArgs.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: []) },
                args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) }
            )

        case .constructBuffer(let elems, let cap):
            return .constructBuffer(
                elements: try elems.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                capacity: cap
            )

        case .comptimeExpr(let inner):
            return .comptimeExpr(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .compileError(let msg):
            return .compileError(try resolveExpr(msg, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .reflectCall(let method, let rawTargetType, let args):
            let resTarget = try rawTargetType.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            }
            let resArgs = try args.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            }
            return .reflectCall(method: method, targetType: resTarget, args: resArgs)

        case .take(let inner):
            return .take(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .mutBorrow(let inner):
            return .mutBorrow(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .allocPointer(let kind, let val):
            return .allocPointer(kind: kind, value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .optionalTake(let target, let unionType):
            let resTarget = try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            let resUnion = try resolveType(unionType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            return .optionalTake(target: resTarget, unionType: resUnion)

        case .convertPointer(let kind, let inner):
            return .convertPointer(kind: kind, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .invocation(let inner):
            return .invocation(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

        case .createInvocation(let fnName, let args, let movedVars):
            return .createInvocation(
                functionName: fnName,
                args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                movedVars: movedVars
            )

        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(
                try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                targetResultType: targetResultType
            )

        case .closureExpr(let annotations, let captures, let params, let retType, let isSingleExprBody, let body):
            let closureStrictness = openScopeID.map { tree.openScopes[$0].strictness } ?? .easy
            let resolved = try resolveClosureParts(
                captures: captures,
                params: params,
                retType: retType,
                body: body,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                strictness: closureStrictness
            )
            return .closureExpr(annotations: annotations, captures: captures, params: resolved.params, returnType: resolved.returnType, isSingleExprBody: isSingleExprBody, body: resolved.body)

        case .loweredClosure:
            return expr

        case .matchExpr(let subject, let arms):
            let resSub = try resolveExpr(subject, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            let armStrictness = openScopeID.map { tree.openScopes[$0].strictness } ?? .easy
            let resArms: [LilaMatchExprArm] = try arms.map { arm in
                var bound = Set<String>()
                let resPat = try resolvePattern(arm.pattern, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, boundNames: &bound)
                var armScopes = localScopes
                armScopes.append(LocalScope(valueLocals: bound))
                let resGuard = try arm.guardExpr.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams)
                }
                let combined = arm.statements + (arm.valueExpr.map { [LilaStmt.expr($0)] } ?? [])
                let resolvedCombined = try resolveBlockStatements(combined, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams, strictness: armStrictness)
                let resStmts: [LilaStmt]
                let resVal: LilaExpr?
                if arm.valueExpr != nil, let last = resolvedCombined.last, case .expr(let e) = last {
                    resStmts = Array(resolvedCombined.dropLast())
                    resVal = e
                } else {
                    resStmts = resolvedCombined
                    resVal = nil
                }
                return LilaMatchExprArm(pattern: resPat, guardExpr: resGuard, statements: resStmts, valueExpr: resVal, visibleModuleNames: [])
            }
            return .matchExpr(subject: resSub, arms: resArms)
        }
    }

    func resolvePattern(
        _ pattern: LilaPattern,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        boundNames: inout Set<String>
    ) throws -> LilaPattern {
        switch pattern {
        case .wildcard:
            return .wildcard
        case .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .identifier(let name):
            if case .unionVariants = try? LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                // Unqualified zero-arity variant pattern; open usage recorded.
            }
            boundNames.insert(name)
            return .identifier(name)
        case .binding(let name):
            boundNames.insert(name)
            return .binding(name)
        case .variant(let rawTypeName, let variantName, let subs):
            let resTypeName: String?
            if let tn = rawTypeName {
                resTypeName = try resolveNamedTypeOrTypespec(tn, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            } else {
                if case .unionVariants = try? LilaModuleSystem.lookupUnqualified(variantName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                    // Unqualified variant pattern; open usage recorded.
                }
                resTypeName = nil
            }
            let resSubs = try subs.map {
                try resolvePattern($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, boundNames: &boundNames)
            }
            return .variant(typeName: resTypeName, name: variantName, subpatterns: resSubs)
        }
    }
}
