// ModuleExprResolution.swift
//
// Expression, pattern, closure, and module-qualified chain resolution
// for `ModuleResolutionContext`.

import Foundation

extension ModuleResolutionContext {
    /// Unqualified built-in union variant names (`Ok`/`Err`, `Some`/`None`) belong to a single
    /// built-in union; synthetic `Reflect*` unions must be referenced qualified.
    private func builtinUnionContainingVariant(_ name: String) -> String? {
        BuiltinReflectUnionKind.unionContainingVariant(name)
    }

    private func appendBuiltinUnionVariantCandidates(for name: String, to unionNames: inout [String]) {
        guard let unionName = builtinUnionContainingVariant(name),
              !unionNames.contains(unionName) else { return }
        unionNames.append(unionName)
    }

    func resolveModulePrefixedExprChain(
        _ chain: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope]
    ) throws -> (canonicalName: String, remaining: [String])? {
        // Only a leading module identifier (not intrinsics like `reflect`/`self`) can start such a chain.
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
        assocNames: Set<String> = [],
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty,
        registerLocalName: String? = nil
    ) throws -> (captures: [LilaCaptureSpec], params: [LilaParam], returnType: LilaType?, body: [LilaStmt]) {
        let resCaptures = try captures.map { cap -> LilaCaptureSpec in
            switch cap {
            case .copyPath, .moveVar, .mutVarCopy, .mutBorrowPath:
                return cap
            case .aliasExpr(let alias, let initExpr, let isMutable):
                let resInit = try resolveExpr(
                    initExpr,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    activeTypeParams: activeTypeParams,
                    assocNames: assocNames
                )
                return .aliasExpr(alias: alias, expr: resInit, isMutable: isMutable)
            }
        }
        let resParams = try resolveParams(
            params,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            activeTypeParams: activeTypeParams,
            assocNames: assocNames,
            preserveInferred: true
        )
        let resRet: LilaType? = try retType.map { rt in
            rt == .inferred ? .inferred : try resolveType(rt, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        }
        var bodyScopes = localScopes
        if let registerLocalName {
            // Named closure declarations are visible to their own body, but the
            // closure's parameter/capture scope still shadows the declaration name.
            if bodyScopes.isEmpty {
                bodyScopes.append(LocalScope())
            }
            bodyScopes[bodyScopes.count - 1].valueLocals.insert(registerLocalName)
        }
        var closureLocals = Set(resParams.map(\.name))
        for cap in resCaptures {
            switch cap {
            case .copyPath(let path), .mutBorrowPath(let path):
                // Multi-segment paths keep their outer root visible.
                if path.count == 1 { closureLocals.insert(path[0]) }
            case .moveVar(let v), .mutVarCopy(let v):
                closureLocals.insert(v)
            case .aliasExpr(let alias, _, _):
                closureLocals.insert(alias)
            }
        }
        bodyScopes.append(LocalScope(valueLocals: closureLocals))
        let resBody = try resolveBlockStatements(
            body,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: bodyScopes,
            activeTypeParams: activeTypeParams,
            activeAssocNames: assocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings
        )
        return (resCaptures, resParams, resRet, resBody)
    }

    func resolveExpr(
        _ expr: LilaExpr,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .boolean, .selfRef,
             .functionRef, .methodReference, .constructUnion, .constructObjectDirect, .variantCandidates:
            return expr

        case .numericConvert(let target, let inner):
            return .numericConvert(
                target: try resolveType(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .tupleLiteral(let elements):
            return .tupleLiteral(try elements.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            })

        case .variable(let name):
            return try resolveVariableExpr(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)

        case .unary(let op, let inner):
            return .unary(op: op, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .binary(let op, let lhs, let rhs):
            return .binary(
                op: op,
                lhs: try resolveExpr(lhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                rhs: try resolveExpr(rhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .interpolatedString(let parts):
            return .interpolatedString(try parts.map { part in
                switch part {
                case .literal(let text): return .literal(text)
                case .expression(let inner, let isDebug):
                    return .expression(
                        try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                        isDebug: isDebug
                    )
                }
            })

        case .call(let name, let args):
            return try resolveCallExpr(name, args: args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)

        case .genericCall(let name, let typeArgs, let args):
            return try resolveGenericCallExpr(name, typeArgs: typeArgs, args: args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)

        case .qualifiedGenericCall(let typeName, let typeArgs, let method, let methodTypeArgs, let args):
            let resTypeArgs = try resolveTypeArguments(typeArgs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resMethodTypeArgs = try resolveTypeArguments(methodTypeArgs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resArgs = try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resolvedOwner = try resolveNamedTypeOrTypespec(typeName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            return .qualifiedGenericCall(typeName: resolvedOwner, typeArgs: resTypeArgs, method: method, methodTypeArgs: resMethodTypeArgs, args: resArgs)

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let resTypeArgs = try resolveTypeArguments(typeArgs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resArgs = try args.map {
                try resolveCallArguments($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            let resolvedUnion = try resolveNamedTypeOrTypespec(typeName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            return .qualifiedVariant(typeName: resolvedUnion, typeArgs: resTypeArgs, variant: variant, args: resArgs)

        case .memberAccess(let target, let member):
            return try resolveMemberAccessExpr(target: target, member: member, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)

        case .methodCall(let target, let method, let args):
            return try resolveMethodCallExpr(target: target, method: method, args: args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)

        case .genericMethodCall(let target, let method, let typeArgs, let args):
            return try resolveGenericMethodCallExpr(
                target: target,
                method: method,
                typeArgs: typeArgs,
                args: args,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames
            )

        case .callValue(let callee, let args):
            return .callValue(
                callee: try resolveExpr(callee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                args: try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .arrayLiteral(let elems):
            let resElems = try elems.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            if case .declaration(let decl) = try LilaModuleSystem.lookupUnqualified("Array", in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker),
               decl.canonicalName == LilaStdlibNames.array {
                return .arrayLiteral(resElems)
            }
            return .unopenedArrayLiteral(resElems)

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                index: try resolveExpr(index, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .rangeExpr(let start, let end, let isInclusive):
            return .rangeExpr(
                start: try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                end: try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                isInclusive: isInclusive
            )

        case .rangeSlice(let target, let start, let end, let isInclusive):
            return .rangeSlice(
                target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                start: try start.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                end: try end.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                isInclusive: isInclusive
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: try typeArgs.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) }
            )

        case .constructBuffer(let elems, let cap):
            return .constructBuffer(
                elements: try elems.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                capacity: cap
            )

        case .comptimeExpr(let inner):
            return .comptimeExpr(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .compileError(let msg):
            return .compileError(try resolveExpr(msg, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .reflectCall(let method, let rawTargetType, let args):
            let resTarget = try rawTargetType.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            let resArgs = try args.map {
                try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            return .reflectCall(method: method, targetType: resTarget, args: resArgs)

        case .take(let inner):
            return .take(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .mutBorrow(let inner):
            return .mutBorrow(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .allocPointer(let kind, let val):
            return .allocPointer(kind: kind, value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .optionalTake(let target, let unionType):
            let resTarget = try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resUnion = try resolveType(unionType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            return .optionalTake(target: resTarget, unionType: resUnion)

        case .convertPointer(let kind, let inner):
            return .convertPointer(kind: kind, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .invocation(let inner):
            return .invocation(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .createInvocation(let fnName, let args, let movedVars, let defaultArgIndices):
            return .createInvocation(
                functionName: fnName,
                args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                movedVars: movedVars,
                defaultArgIndices: defaultArgIndices
            )

        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(
                try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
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
                assocNames: assocNames,
                strictness: closureStrictness
            )
            return .closureExpr(annotations: annotations, captures: resolved.captures, params: resolved.params, returnType: resolved.returnType, isSingleExprBody: isSingleExprBody, body: resolved.body)

        case .loweredClosure:
            return expr
        }
    }

    private func resolveVariableExpr(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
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
        case .patternOrVariant(let patternName, let unionNames):
            return .variantCandidates(unionNames: unionNames, variant: patternName, args: nil)
        case .none:
            return .variable(name)
        }
    }

    private func resolveCallExpr(
        _ name: String,
        args: [LilaCallArg],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        let resArgs = try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        if activeTypeParams.contains(name) {
            return .call(name: name, args: resArgs)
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
        case .patternOrVariant(let patternName, let unionNames):
            return .variantCandidates(unionNames: unionNames, variant: patternName, args: resArgs)
        case .none:
            return .call(name: name, args: resArgs)
        }
    }

    private func resolveGenericCallExpr(
        _ name: String,
        typeArgs: [LilaType],
        args: [LilaCallArg],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        let resTypeArgs = try resolveTypeArguments(typeArgs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        let resArgs = try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        let resolvedName: String
        if name.contains(".") {
            let parts = name.split(separator: ".").map(String.init)
            if let first = parts.first, activeTypeParams.contains(first) {
                var target: LilaExpr = .variable(first)
                for segment in parts.dropFirst().dropLast() {
                    target = .memberAccess(target: target, member: segment)
                }
                return .genericMethodCall(
                    target: target,
                    method: String(parts.last ?? ""),
                    typeArgs: resTypeArgs,
                    args: resArgs
                )
            }
            if let first = parts.first, !activeTypeParams.contains(first) {
                let firstLookup = try LilaModuleSystem.lookupUnqualified(
                    first,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    ignoreValueLocals: false,
                    tree: tree,
                    openTracker: openTracker
                )
                if case .localBinding = firstLookup, parts.count >= 2 {
                    var target: LilaExpr = .variable(first)
                    for segment in parts.dropFirst().dropLast() {
                        target = .memberAccess(target: target, member: segment)
                    }
                    return .genericMethodCall(
                        target: target,
                        method: String(parts.last ?? ""),
                        typeArgs: resTypeArgs,
                        args: resArgs
                    )
                }
                if case .module = firstLookup {
                    resolvedName = try LilaModuleSystem.resolveDottedDeclName(
                        parts,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        asType: false,
                        ignoreValueLocals: false,
                        tree: tree,
                        openTracker: openTracker
                    )
                    return .genericCall(name: resolvedName, typeArgs: resTypeArgs, args: resArgs)
                }
                return .genericCall(name: name, typeArgs: resTypeArgs, args: resArgs)
            }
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
            case .localBinding, .unionVariants, .patternOrVariant, .none:
                resolvedName = name
            }
        }
        return .genericCall(name: resolvedName, typeArgs: resTypeArgs, args: resArgs)
    }

    private func resolveMemberAccessExpr(
        target: LilaExpr,
        member: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
           let resolved = try resolveModulePrefixedExprChain(prefixChain + [member], in: moduleID, openScopeID: openScopeID, localScopes: localScopes) {
            return buildMemberChainExpr(from: resolved.canonicalName, members: resolved.remaining[...])
        }
        return .memberAccess(
            target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
            member: member
        )
    }

    private func resolveMethodCallExpr(
        target: LilaExpr,
        method: String,
        args: [LilaCallArg],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        let resArgs = try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
           let resolved = try resolveModulePrefixedExprChain(prefixChain + [method], in: moduleID, openScopeID: openScopeID, localScopes: localScopes) {
            guard let lastMember = resolved.remaining.last else {
                return .call(name: resolved.canonicalName, args: resArgs)
            }
            let chainTarget = buildMemberChainExpr(from: resolved.canonicalName, members: resolved.remaining.dropLast())
            return .methodCall(target: chainTarget, method: lastMember, args: resArgs)
        }
        return .methodCall(
            target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
            method: method,
            args: resArgs
        )
    }

    private func resolveGenericMethodCallExpr(
        target: LilaExpr,
        method: String,
        typeArgs: [LilaType],
        args: [LilaCallArg],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaExpr {
        let resTypeArgs = try resolveTypeArguments(typeArgs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        let resArgs = try resolveCallArguments(args, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
           let resolved = try resolveModulePrefixedExprChain(prefixChain + [method], in: moduleID, openScopeID: openScopeID, localScopes: localScopes) {
            if resolved.remaining.isEmpty {
                return .genericCall(name: resolved.canonicalName, typeArgs: resTypeArgs, args: resArgs)
            }
            let chainTarget = buildMemberChainExpr(from: resolved.canonicalName, members: resolved.remaining.dropLast())
            let lastMember = resolved.remaining.last ?? method
            return .genericMethodCall(target: chainTarget, method: lastMember, typeArgs: resTypeArgs, args: resArgs)
        }
        return .genericMethodCall(
            target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
            method: method,
            typeArgs: resTypeArgs,
            args: resArgs
        )
    }

    private func buildMemberChainExpr(from canonicalName: String, members: ArraySlice<String>) -> LilaExpr {
        var current: LilaExpr = .variable(canonicalName)
        for member in members {
            current = .memberAccess(target: current, member: member)
        }
        return current
    }

    private func resolveCallArguments(
        _ args: [LilaCallArg],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> [LilaCallArg] {
        try args.map { arg in
            LilaCallArg(
                label: arg.label,
                marker: arg.marker,
                expr: try resolveExpr(arg.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )
        }
    }

    private func resolveTypeArguments(
        _ typeArgs: [LilaType],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> [LilaType] {
        try typeArgs.map { typeArg in
            try resolveType(typeArg, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        }
    }

    /// Looks up visible union-variant candidates for a pattern identifier and records
    /// open-usage tags. Ambiguous module references are ignored intentionally because
    /// an unqualified pattern identifier may still resolve to a nested binding.
    private func lookupPatternUnionCandidates(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        ignoreAmbiguity: Bool = false
    ) throws -> [String]? {
        do {
            switch try LilaModuleSystem.lookupUnqualified(
                name,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                tree: tree,
                openTracker: openTracker
            ) {
            case .unionVariants(var unionNames):
                appendBuiltinUnionVariantCandidates(for: name, to: &unionNames)
                return unionNames.isEmpty ? nil : unionNames
            case .patternOrVariant(_, let unionNames):
                return unionNames.isEmpty ? nil : unionNames
            case .localBinding, .module, .declaration, .none:
                return nil
            }
        } catch let err as LilaCompileError {
            guard case .ambiguousName = err.kind else {
                throw err
            }
            if ignoreAmbiguity { return nil }
            throw err
        }
    }

    func resolvePattern(
        _ pattern: LilaPattern,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        isTopLevel: Bool,
        boundNames: inout Set<String>,
        patternCandidates: inout [String: [String]]
    ) throws -> LilaPattern {
        switch pattern {
        case .wildcard:
            return .wildcard
        case .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .identifier(let name):
            let unionCandidates = try lookupPatternUnionCandidates(
                name,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes
            )
            if isTopLevel {
                return .identifier(name)
            }
            if let candidates = unionCandidates {
                patternCandidates[name] = candidates
            } else {
                boundNames.insert(name)
            }
            return .identifier(name)
        case .binding(let name):
            boundNames.insert(name)
            return .binding(name)
        case .mutableBinding(let name):
            boundNames.insert(name)
            return .mutableBinding(name)
        case .variant(let rawTypeName, let variantName, let subs):
            let resTypeName: String?
            if let tn = rawTypeName {
                resTypeName = try resolveNamedTypeOrTypespec(tn, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            } else {
                _ = try lookupPatternUnionCandidates(
                    variantName,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    ignoreAmbiguity: true
                )
                resTypeName = nil
            }
            let resSubs = try subs.map {
                try resolvePattern(
                    $0,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    isTopLevel: false,
                    boundNames: &boundNames,
                    patternCandidates: &patternCandidates
                )
            }
            return .variant(typeName: resTypeName, name: variantName, subpatterns: resSubs)
        case .tuple(let subs):
            let resSubs = try subs.map {
                try resolvePattern(
                    $0,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    isTopLevel: false,
                    boundNames: &boundNames,
                    patternCandidates: &patternCandidates
                )
            }
            return .tuple(resSubs)
        }
    }
}
