// ModuleTypeResolution.swift
//
// Type, parameter, typespec, conformance, and alias target resolution
// for `ModuleResolutionContext`.

import Foundation

extension ModuleResolutionContext {
    func resolveType(
        _ type: LilaType,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>
    ) throws -> LilaType {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType, .constant, .reflectDescriptor, .inferred,
             .pipeControlHandle, .pendingHandle:
            return type

        case .buffer(let elem):
            return .buffer(try resolveType(elem, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .moveRoot(let elem):
            return .moveRoot(try resolveType(elem, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .channelHandle(let elem):
            return .channelHandle(try resolveType(elem, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveType(pointee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .tuple(let elements):
            return .tuple(try elements.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            })

        case .custom(let name):
            return try resolveCustomType(
                name,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames
            )

        case .generic(let name, let args):
            return try resolveGenericType(
                name: name,
                args: args,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames,
                asType: true,
                ignoreValueLocals: true
            )

        case .associated(let base, let member):
            return try resolveAssociatedType(
                type,
                base: base,
                member: member,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames
            )

        case .function(let params, let ret, let effects):
            return .function(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                effects: effects
            )

        case .erasedClosure(let params, let ret, let effects):
            return .erasedClosure(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                effects: effects
            )

        case .invocation(let ret, let effects):
            return .invocation(
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                effects: effects
            )

        case .threadHandle(let ret):
            return .threadHandle(
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .localComposite(let inner):
            return .localComposite(try resolveType(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))
        }
    }

    private func resolveCustomType(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>
    ) throws -> LilaType {
        if activeTypeParams.contains(name) || assocNames.contains(name) {
            return .custom(name)
        }
        if LilaType.builtInTypeNames.contains(name) || LilaType.builtInTypespecNames.contains(name) {
            return .custom(name)
        }
        return .custom(try resolveUnqualifiedTypeName(
            name,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            ignoreValueLocals: true
        ))
    }

    private func resolveGenericType(
        name: String,
        args: [LilaType],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>,
        asType: Bool,
        ignoreValueLocals: Bool
    ) throws -> LilaType {
        let resolvedArgs = try args.map {
            try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        }
        if name == "__Buffer" {
            return .generic(name: name, args: resolvedArgs)
        }
        if name.contains(".") {
            let resolvedName = try resolveDottedTypeName(
                name,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                asType: asType,
                ignoreValueLocals: ignoreValueLocals
            )
            return .generic(name: resolvedName, args: resolvedArgs)
        }
        if activeTypeParams.contains(name) || assocNames.contains(name) {
            return .generic(name: name, args: resolvedArgs)
        }
        let resolvedName = try resolveUnqualifiedTypeName(
            name,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            ignoreValueLocals: ignoreValueLocals
        )
        return .generic(name: resolvedName, args: resolvedArgs)
    }

    private func resolveAssociatedType(
        _ type: LilaType,
        base: LilaType,
        member: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>
    ) throws -> LilaType {
        if let chain = LilaModuleSystem.extractDottedCustomChain(type),
           let first = chain.first,
           !activeTypeParams.contains(first),
           !assocNames.contains(first),
           first != "Self",
           case .module(let startMod) = try LilaModuleSystem.lookupUnqualified(
               first,
               in: moduleID,
               openScopeID: openScopeID,
               localScopes: localScopes,
               ignoreValueLocals: true,
               tree: tree,
               openTracker: openTracker
           ) {
            let (decl, remaining) = try LilaModuleSystem.walkModulePathToDecl(
                Array(chain.dropFirst()),
                startModule: startMod,
                fullPath: chain.joined(separator: "."),
                viewerModule: moduleID,
                viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
                asType: true,
                tree: tree
            )
            var result: LilaType = .custom(decl.canonicalName)
            for rem in remaining {
                result = .associated(base: result, member: rem)
            }
            return result
        }
        let resolvedBase = try resolveType(base, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        return .associated(base: resolvedBase, member: member)
    }

    private func resolveDottedTypeName(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        asType: Bool,
        ignoreValueLocals: Bool
    ) throws -> String {
        try LilaModuleSystem.resolveDottedDeclName(
            name.split(separator: ".").map(String.init),
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            asType: asType,
            ignoreValueLocals: ignoreValueLocals,
            tree: tree,
            openTracker: openTracker
        )
    }

    private func resolveUnqualifiedTypeName(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        ignoreValueLocals: Bool
    ) throws -> String {
        switch try LilaModuleSystem.lookupUnqualified(
            name,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            ignoreValueLocals: ignoreValueLocals,
            tree: tree,
            openTracker: openTracker
        ) {
        case .module:
            throw LilaCompileError.moduleUsedAsType(name)
        case .declaration(let decl):
            return decl.canonicalName
        case .localBinding, .unionVariants, .patternOrVariant, .none:
            return name
        }
    }

    func resolveNamedTypeOrTypespec(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope]
    ) throws -> String {
        if name.contains(".") {
            return try resolveDottedTypeName(
                name,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                asType: true,
                ignoreValueLocals: true
            )
        }
        return try resolveUnqualifiedTypeName(
            name,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            ignoreValueLocals: true
        )
    }

    func resolveParams(
        _ params: [LilaParam],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>,
        preserveInferred: Bool = false
    ) throws -> [LilaParam] {
        let paramNames = Set(params.map(\.name))
        return try params.map { p in
            let resT: LilaType = (preserveInferred && p.type == .inferred)
                ? .inferred
                : try resolveType(p.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            let resDefault: LilaExpr?
            if let rawDefault = p.defaultValue {
                try Self.validateDefaultExprNoParamOrSelfRefs(
                    rawDefault,
                    paramName: p.name,
                    allParamNames: paramNames
                )
                resDefault = try resolveExpr(
                    rawDefault,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    activeTypeParams: activeTypeParams,
                    assocNames: assocNames
                )
            } else {
                resDefault = nil
            }
            return LilaParam(
                name: p.name,
                type: resT,
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: resDefault
            )
        }
    }

    static func validateDefaultExprNoParamOrSelfRefs(
        _ expr: LilaExpr,
        paramName: String,
        allParamNames: Set<String>
    ) throws {
        var shadowed = Set<String>()
        try scanDefaultExprForParamOrSelf(
            expr,
            paramName: paramName,
            allParamNames: allParamNames,
            shadowed: &shadowed
        )
    }

    private static func scanDefaultExprForParamOrSelf(
        _ expr: LilaExpr,
        paramName: String,
        allParamNames: Set<String>,
        shadowed: inout Set<String>
    ) throws {
        switch expr {
        case .selfRef:
            throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: "self")
        case .variable(let name):
            if !shadowed.contains(name) && allParamNames.contains(name) {
                throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: name)
            }
        case .closureExpr(_, let captures, let closureParams, _, _, let body):
            for cap in captures {
                switch cap {
                case .copyPath(let path), .mutBorrowPath(let path):
                    if let head = path.first {
                        if head == "self" {
                            throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: "self")
                        }
                        if !shadowed.contains(head) && allParamNames.contains(head) {
                            throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: head)
                        }
                    }
                case .moveVar(let name), .mutVarCopy(let name):
                    if !shadowed.contains(name) && allParamNames.contains(name) {
                        throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: name)
                    }
                case .aliasExpr(_, let initExpr, _):
                    try Self.scanDefaultExprForParamOrSelf(
                        initExpr,
                        paramName: paramName,
                        allParamNames: allParamNames,
                        shadowed: &shadowed
                    )
                }
            }
            var innerShadowed = shadowed
            for cp in closureParams { innerShadowed.insert(cp.name) }
            try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &innerShadowed)
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .functionRef, .methodReference:
            break
        case .interpolatedString(let parts):
            for part in parts {
                if case .expression(let inner, _) = part {
                    try scanDefaultExprForParamOrSelf(inner, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
                }
            }
        case .numericConvert(_, let inner), .unary(_, let inner), .memberAccess(let inner, _),
             .comptimeExpr(let inner), .compileError(let inner), .take(let inner),
             .mutBorrow(let inner), .allocPointer(_, let inner), .convertPointer(_, let inner),
             .invocation(let inner), .tryExpr(let inner, _), .optionalTake(let inner, _):
            try scanDefaultExprForParamOrSelf(inner, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
        case .binary(_, let lhs, let rhs), .subscriptAccess(let lhs, let rhs), .rangeExpr(let lhs, let rhs, _):
            try scanDefaultExprForParamOrSelf(lhs, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            try scanDefaultExprForParamOrSelf(rhs, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
        case .rangeSlice(let target, let start, let end, _):
            try scanDefaultExprForParamOrSelf(target, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            if let start { try scanDefaultExprForParamOrSelf(start, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed) }
            if let end { try scanDefaultExprForParamOrSelf(end, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed) }
        case .call(_, let args), .genericCall(_, _, let args), .constructUnion(_, _, let args):
            for arg in args {
                try scanDefaultExprForParamOrSelf(arg.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .methodCall(let target, _, let args),
             .genericMethodCall(let target, _, _, let args):
            try scanDefaultExprForParamOrSelf(target, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            for arg in args {
                try scanDefaultExprForParamOrSelf(arg.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .callValue(let callee, let args):
            try scanDefaultExprForParamOrSelf(callee, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            for arg in args {
                try scanDefaultExprForParamOrSelf(arg.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .qualifiedVariant(_, _, _, let args), .variantCandidates(_, _, let args):
            if let args {
                for arg in args {
                    try scanDefaultExprForParamOrSelf(arg.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
                }
            }
        case .qualifiedGenericCall(_, _, _, _, let args):
            for arg in args {
                try scanDefaultExprForParamOrSelf(arg.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .tupleLiteral(let elems), .arrayLiteral(let elems), .unopenedArrayLiteral(let elems),
             .constructBuffer(let elems, _), .intrinsicCall(_, _, let elems),
             .reflectCall(_, _, let elems), .createInvocation(_, let elems, _, _):
            for el in elems {
                try scanDefaultExprForParamOrSelf(el, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .constructObjectDirect(_, let fields):
            for field in fields {
                try scanDefaultExprForParamOrSelf(field.expr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
        case .loweredClosure(_, _, let captures, let closureParams, _, let body):
            for cap in captures {
                try scanDefaultExprForParamOrSelf(cap.initExpr, paramName: paramName, allParamNames: allParamNames, shadowed: &shadowed)
            }
            var innerShadowed = shadowed
            for cp in closureParams { innerShadowed.insert(cp.name) }
            try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &innerShadowed)
        }
    }

    private static func scanDefaultStmtsForParamOrSelf(
        _ stmts: [LilaStmt],
        paramName: String,
        allParamNames: Set<String>,
        shadowed: inout Set<String>
    ) throws {
        var blockShadowed = shadowed
        for stmt in stmts {
            switch stmt {
            case .letDecl(_, let name, _, let value), .varDecl(let name, _, let value):
                try scanDefaultExprForParamOrSelf(value, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                blockShadowed.insert(name)
            case .letDestructure(_, let pattern, _, let value):
                try scanDefaultExprForParamOrSelf(value, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                collectDefaultPatternBindings(pattern, into: &blockShadowed)
            case .assignment(let name, let value):
                if !blockShadowed.contains(name) && allParamNames.contains(name) {
                    throw LilaCompileError.defaultValueReferencesParamOrSelf(param: paramName, referenced: name)
                }
                try scanDefaultExprForParamOrSelf(value, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .memberAssignment(let target, _, let value):
                try scanDefaultExprForParamOrSelf(target, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                try scanDefaultExprForParamOrSelf(value, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .subscriptAssignment(let target, let index, let value):
                try scanDefaultExprForParamOrSelf(target, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                try scanDefaultExprForParamOrSelf(index, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                try scanDefaultExprForParamOrSelf(value, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .ifElse(let cond, let thenB, let elseB, _):
                try scanDefaultExprForParamOrSelf(cond, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var thenS = blockShadowed
                try scanDefaultStmtsForParamOrSelf(thenB, paramName: paramName, allParamNames: allParamNames, shadowed: &thenS)
                if let elseB {
                    var elseS = blockShadowed
                    try scanDefaultStmtsForParamOrSelf(elseB, paramName: paramName, allParamNames: allParamNames, shadowed: &elseS)
                }
            case .whileLoop(let cond, let body):
                try scanDefaultExprForParamOrSelf(cond, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var bodyS = blockShadowed
                try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &bodyS)
            case .forLoop(let vn, let start, let end, let body), .forRangeLoop(let vn, let start, let end, _, let body):
                try scanDefaultExprForParamOrSelf(start, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                try scanDefaultExprForParamOrSelf(end, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var bodyS = blockShadowed
                bodyS.insert(vn)
                try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &bodyS)
            case .forEachLoop(let vn, _, let coll, let body):
                try scanDefaultExprForParamOrSelf(coll, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var bodyS = blockShadowed
                bodyS.insert(vn)
                try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &bodyS)
            case .forEachPatternLoop(let pat, _, let coll, let body):
                try scanDefaultExprForParamOrSelf(coll, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var bodyS = blockShadowed
                collectDefaultPatternBindings(pat, into: &bodyS)
                try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &bodyS)
            case .returnStmt(let expr):
                if let expr { try scanDefaultExprForParamOrSelf(expr, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed) }
            case .expr(let expr):
                try scanDefaultExprForParamOrSelf(expr, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .block(let body), .comptimeBlock(let body):
                var innerS = blockShadowed
                try scanDefaultStmtsForParamOrSelf(body, paramName: paramName, allParamNames: allParamNames, shadowed: &innerS)
            case .matchStmt(let subject, let arms):
                try scanDefaultExprForParamOrSelf(subject, paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                for arm in arms {
                    var armS = blockShadowed
                    collectDefaultPatternBindings(arm.pattern, into: &armS)
                    if let g = arm.guardExpr { try scanDefaultExprForParamOrSelf(g, paramName: paramName, allParamNames: allParamNames, shadowed: &armS) }
                    try scanDefaultStmtsForParamOrSelf(arm.body, paramName: paramName, allParamNames: allParamNames, shadowed: &armS)
                }
            case .stmtWithWhere(let inner, let whereDecls):
                try scanDefaultStmtsForParamOrSelf([inner], paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
                var wS = blockShadowed
                try scanDefaultStmtsForParamOrSelf(whereDecls, paramName: paramName, allParamNames: allParamNames, shadowed: &wS)
            case .documented(_, let inner):
                try scanDefaultStmtsForParamOrSelf([inner], paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .allowWarnings(let payload):
                try scanDefaultStmtsForParamOrSelf([payload.stmt], paramName: paramName, allParamNames: allParamNames, shadowed: &blockShadowed)
            case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
                 .breakStmt, .continueStmt, .funcDecl, .structDecl, .unionDecl,
                 .objectDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl,
                 .typespecDecl, .comptimeIf, .comptimeMatch, .closureDecl:
                break
            }
        }
    }

    private static func collectDefaultPatternBindings(_ pattern: LilaPattern, into names: inout Set<String>) {
        switch pattern {
        case .identifier(let n), .binding(let n), .mutableBinding(let n):
            names.insert(n)
        case .tuple(let subs):
            for s in subs { collectDefaultPatternBindings(s, into: &names) }
        case .variant(_, _, let subs):
            for s in subs { collectDefaultPatternBindings(s, into: &names) }
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    func resolveTypeParams(
        _ typeParams: [LilaTypeParam],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        outerTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> ([LilaTypeParam], Set<String>) {
        // Register every type parameter before resolving constraints so each
        // constraint may reference sibling parameters regardless of order.
        var innerTypeParams = outerTypeParams
        for tp in typeParams {
            innerTypeParams.insert(tp.name)
        }
        let resolved = try typeParams.map { tp -> LilaTypeParam in
            switch tp.kind {
            case .type:
                let resC = try tp.constraint.map {
                    try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: assocNames)
                }
                return LilaTypeParam(name: tp.name, constraint: resC, kind: .type, allowsLocal: tp.allowsLocal)
            case .comptimeValue(let declared):
                let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: assocNames)
                return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
            case .comptimeFunction(let declared):
                let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: assocNames)
                return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
            }
        }
        return (resolved, innerTypeParams)
    }

    func resolveTypespecExpr(
        _ expr: LilaTypespecExpr,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String> = []
    ) throws -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            let resolvedName = try resolveNamedTypeOrTypespec(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            let resolvedArgs = try args.map {
                try resolveType(
                    $0,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    activeTypeParams: activeTypeParams,
                    assocNames: assocNames
                )
            }
            return .named(name: resolvedName, typeArgs: resolvedArgs)

        case .behavioral(let members):
            return .behavioral(members: try resolveBehavioralTypespecMembers(
                members,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams
            ))

        case .callable(let tier, let annotations, let params, let returnType):
            let resolvedParams = try params.map { p in
                LilaFunctionParam(
                    type: try resolveType(
                        p.type,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        activeTypeParams: activeTypeParams,
                        assocNames: assocNames
                    ),
                    isTake: p.isTake
                )
            }
            let resolvedRet = try resolveType(
                returnType,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames
            )
            return .callable(tier: tier, annotations: annotations, params: resolvedParams, returnType: resolvedRet)

        case .intersection(let l, let r):
            return .intersection(
                try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .union(let l, let r):
            return .union(
                try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )
        }
    }

    private func resolveBehavioralTypespecMembers(
        _ members: [LilaTypespecMember],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>
    ) throws -> [LilaTypespecMember] {
        // Collect every associated type name before resolving member signatures
        // so fields and methods can reference associated types declared later.
        var assocNames = Set<String>()
        for m in members {
            if case .associatedType(let aName, _) = m { assocNames.insert(aName) }
        }
        return try members.map { m in
            switch m {
            case .associatedType(let aName, let c):
                return .associatedType(
                    name: aName,
                    constraint: try c.map {
                        try resolveTypespecExpr(
                            $0,
                            in: moduleID,
                            openScopeID: openScopeID,
                            localScopes: localScopes,
                            activeTypeParams: activeTypeParams,
                            assocNames: assocNames
                        )
                    }
                )
            case .field(let isMut, let fName, let fType):
                return .field(
                    isMutable: isMut,
                    name: fName,
                    type: try resolveType(fType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                )
            case .method(let ann, let isMut, let isCons, let mName, let typeParams, let params, let ret, let defaultImpl):
                try LilaTypeChecker.validateTypespecMethodTypeParamNames(
                    typeParams,
                    enclosingTypeParamNames: activeTypeParams,
                    assocNames: assocNames
                )
                let (resTPs, methodTypeParams) = try resolveTypeParams(
                    typeParams,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    outerTypeParams: activeTypeParams,
                    assocNames: assocNames
                )
                let resP = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: methodTypeParams, assocNames: assocNames).map { p in
                    LilaParam(
                        name: p.name,
                        type: p.type,
                        isTake: p.isTake,
                        isComptime: p.isComptime,
                        isMutable: p.isMutable,
                        defaultValue: p.defaultValue,
                        isGenericTake: p.isTake && LilaTypeChecker.containsAnyTypeParam(p.type, methodTypeParams)
                    )
                }
                let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: methodTypeParams, assocNames: assocNames)
                return .method(annotations: ann, isMutating: isMut, isConsuming: isCons, name: mName, typeParams: resTPs, params: resP, returnType: resR, defaultImpl: defaultImpl)
            case .operatorReq(let ann, let op, let params, let ret, let defaultImpl):
                let resP = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                return .operatorReq(annotations: ann, op: op, params: resP, returnType: resR, defaultImpl: defaultImpl)
            case .staticConstant(let name, let type):
                return .staticConstant(
                    name: name,
                    type: try resolveType(type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                )
            case .staticMethod(let ann, let name, let typeParams, let params, let ret, let defaultImpl):
                try LilaTypeChecker.validateTypespecMethodTypeParamNames(
                    typeParams,
                    enclosingTypeParamNames: activeTypeParams,
                    assocNames: assocNames
                )
                let (resTPs, methodTypeParams) = try resolveTypeParams(
                    typeParams,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    outerTypeParams: activeTypeParams,
                    assocNames: assocNames
                )
                let resP = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: methodTypeParams, assocNames: assocNames).map { p in
                    LilaParam(
                        name: p.name,
                        type: p.type,
                        isTake: p.isTake,
                        isComptime: p.isComptime,
                        isMutable: p.isMutable,
                        defaultValue: p.defaultValue,
                        isGenericTake: p.isTake && LilaTypeChecker.containsAnyTypeParam(p.type, methodTypeParams)
                    )
                }
                let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: methodTypeParams, assocNames: assocNames)
                return .staticMethod(annotations: ann, name: name, typeParams: resTPs, params: resP, returnType: resR, defaultImpl: defaultImpl)
            }
        }
    }

    func resolveConformances(
        _ refs: [LilaTypespecRef],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>
    ) throws -> [LilaTypespecRef] {
        try refs.map { ref in
            let resolvedName = try resolveNamedTypeOrTypespec(ref.name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            let resolvedArgs = try ref.typeArgs.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            }
            return LilaTypespecRef(name: resolvedName, typeArgs: resolvedArgs)
        }
    }

    func resolveAliasTargetName(
        _ target: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        assocNames: Set<String> = []
    ) throws -> String {
        if !target.contains(".") && assocNames.contains(target) {
            return target
        }
        if target.contains(".") {
            return try resolveDottedTypeName(
                target,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                asType: false,
                ignoreValueLocals: true
            )
        }
        return try resolveUnqualifiedTypeName(
            target,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            ignoreValueLocals: false
        )
    }

    func resolveAliasTargetType(
        _ type: LilaType,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        assocNames: Set<String>
    ) throws -> LilaType {
        if case .generic(let baseName, let args) = type {
            // Alias targets resolve in type position: local value bindings are
            // ignored so they cannot mask a visible module/type (or generic
            // function) declaration before canonicalization.
            return try resolveGenericType(
                name: baseName,
                args: args,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                activeTypeParams: activeTypeParams,
                assocNames: assocNames,
                asType: true,
                ignoreValueLocals: true
            )
        }
        return try resolveType(type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
    }

    func resolvePermittedTypeName(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope]
    ) throws -> String {
        try resolveNamedTypeOrTypespec(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
    }
}
