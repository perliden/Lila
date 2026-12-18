// ModuleStmtResolution.swift
//
// Function/block-level statement resolution and local visibility validation
// for `ModuleResolutionContext`.

import Foundation

extension ModuleResolutionContext {
    func resolveBlockStatements(
        _ stmts: [LilaStmt],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        strictness: LilaStrictnessLevel
    ) throws -> [LilaStmt] {
        var scopes = localScopes
        scopes.append(LocalScope())
        // Pre-populate block-local declarations so forward-referenced/mutually-recursive local decls shadow outer opens.
        for rawStmt in stmts {
            let stmt = rawStmt.unwrappingDoc.stmt
            switch stmt {
            case .closureDecl(_, let name, _, _, _, _, _, _):
                scopes[scopes.count - 1].valueLocals.insert(name)
            case .funcDecl(_, _, _, let name, _, _, _, _, _, _):
                scopes[scopes.count - 1].valueLocals.insert(name)
            case .structDecl(_, _, let name, _, _, _, _),
                 .unionDecl(_, _, let name, _, _, _, _, _, _),
                 .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
                 .newtypeDecl(_, let name, _, _),
                 .typespecDecl(_, let name, _, _, _, _):
                scopes[scopes.count - 1].typeLocals.insert(name)
            case .aliasDecl(_, let name, _),
                 .aliasTypeDecl(_, let name, _),
                 .genericAliasDecl(_, let name, _, _):
                scopes[scopes.count - 1].valueLocals.insert(name)
                scopes[scopes.count - 1].typeLocals.insert(name)
            default:
                break
            }
        }
        var out: [LilaStmt] = []

        func validateLocalVisibility(_ vis: LilaVisibility, kind: String, name: String, nonPrivateMessage: String? = nil) throws {
            if vis == .fileprivate {
                throw LilaCompileError.fileprivateNotAllowed("local \(kind) '\(name)'")
            }
            guard vis == .private else {
                throw LilaCompileError.invalidTopLevelStatement(nonPrivateMessage ?? "visibility modifier on local \(kind) '\(name)'")
            }
        }

        for rawStmt in stmts {
            let stmt = rawStmt.unwrappingDoc.stmt
            switch stmt {
            case .strictnessDirective:
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
                )
            case .documented:
                break
            case .moduleDecl(_, let path, _, _):
                throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))
            case .moduleHeader(_, let path):
                throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))

            case .openDecl(let isPublic, let path, let kind):
                let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }
                try applyOpenToLocalScope(
                    isPublic: isPublic,
                    path: path,
                    kind: kind,
                    in: moduleID,
                    viewerFileID: viewerFileID,
                    strictness: strictness,
                    into: &scopes[scopes.count - 1]
                )

            case .letDecl(let vis, let name, let rawType, let val):
                try validateLocalVisibility(vis, kind: "'let'", name: name, nonPrivateMessage: "visibility modifier in function/block body")
                let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: []) }
                let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                scopes[scopes.count - 1].valueLocals.insert(name)
                out.append(.letDecl(visibility: .private, name: name, type: resType, value: resVal))

            case .varDecl(let name, let rawType, let val):
                let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: []) }
                let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                scopes[scopes.count - 1].valueLocals.insert(name)
                out.append(.varDecl(name: name, type: resType, value: resVal))

            case .assignment(let name, let val):
                let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree, openTracker: openTracker) {
                case .localBinding:
                    out.append(.assignment(name: name, value: resVal))
                case .module:
                    throw LilaCompileError.moduleUsedAsValue(name)
                case .declaration(let decl):
                    out.append(.assignment(name: decl.canonicalName, value: resVal))
                case .unionVariants, .none:
                    out.append(.assignment(name: name, value: resVal))
                }

            case .memberAssignment(let target, let member, let val):
                let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
                   let resolved = try resolveModulePrefixedExprChain(prefixChain + [member], in: moduleID, openScopeID: openScopeID, localScopes: scopes) {
                    if resolved.remaining.isEmpty {
                        out.append(.assignment(name: resolved.canonicalName, value: resVal))
                        break
                    }
                    var current: LilaExpr = .variable(resolved.canonicalName)
                    for rem in resolved.remaining.dropLast() {
                        current = .memberAccess(target: current, member: rem)
                    }
                    out.append(.memberAssignment(target: current, member: resolved.remaining.last!, value: resVal))
                    break
                }
                let resTarget = try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                out.append(.memberAssignment(target: resTarget, member: member, value: resVal))

            case .subscriptAssignment(let target, let index, let val):
                out.append(.subscriptAssignment(
                    target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                    index: try resolveExpr(index, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                    value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                ))

            case .ifElse(let cond, let thenB, let elseB, let isElseIf):
                let resCond = try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                let resThen = try resolveBlockStatements(thenB, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                let resElse = try elseB.map {
                    try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                }
                out.append(.ifElse(cond: resCond, thenBranch: resThen, elseBranch: resElse, isElseIf: isElseIf))

            case .whileLoop(let cond, let body):
                out.append(.whileLoop(
                    cond: try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                    body: try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                ))

            case .forLoop(let varName, let start, let end, let body):
                let resStart = try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                let resEnd = try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                var bodyScopes = scopes
                bodyScopes.append(LocalScope(valueLocals: [varName]))
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                out.append(.forLoop(varName: varName, start: resStart, end: resEnd, body: resBody))

            case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
                let resStart = try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                let resEnd = try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                var bodyScopes = scopes
                bodyScopes.append(LocalScope(valueLocals: [varName]))
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                out.append(.forRangeLoop(varName: varName, start: resStart, end: resEnd, isInclusive: isInclusive, body: resBody))

            case .forEachLoop(let varName, let mode, let coll, let body):
                let resColl = try resolveExpr(coll, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                var bodyScopes = scopes
                bodyScopes.append(LocalScope(valueLocals: [varName]))
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                out.append(.forEachLoop(varName: varName, mode: mode, collection: resColl, body: resBody))

            case .breakStmt, .continueStmt:
                out.append(stmt)

            case .returnStmt(let expr):
                out.append(.returnStmt(try expr.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                }))

            case .block(let body):
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                out.append(.block(resBody))

            case .matchStmt(let subject, let arms):
                let resSub = try resolveExpr(subject, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                let resArms: [LilaMatchArm] = try arms.map { arm in
                    var bound = Set<String>()
                    let resPat = try resolvePattern(arm.pattern, in: moduleID, openScopeID: openScopeID, localScopes: scopes, boundNames: &bound)
                    var armScopes = scopes
                    armScopes.append(LocalScope(valueLocals: bound))
                    let resGuard = try arm.guardExpr.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams)
                    }
                    let resBody = try resolveBlockStatements(arm.body, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    return LilaMatchArm(pattern: resPat, guardExpr: resGuard, body: resBody)
                }
                out.append(.matchStmt(subject: resSub, arms: resArms))

            case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let whereDecls):
                try validateLocalVisibility(vis, kind: "function", name: name)
                let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                let resParams = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: [])
                let resRet = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: [])
                scopes[scopes.count - 1].valueLocals.insert(name)
                let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                if !whereDecls.isEmpty {
                    let parentPrefix = tree.nodes[moduleID].canonicalPrefix
                    let enclCanonBase = parentPrefix.isEmpty ? name : "\(parentPrefix).\(name)"
                    let (resWhere, resBody) = try resolveWhereModule(
                        whereDecls: whereDecls,
                        wherePrefix: allocateWherePrefix(forEnclosing: enclCanonBase),
                        enclosingDisplayName: name,
                        enclosingParamNames: Set(params.map(\.name)),
                        enclosingComptimeNames: fnComptimes,
                        enclosingTypeParamNames: fnTypeParams,
                        enclosingAssocNames: [],
                        enclosingBody: body,
                        outerScopes: scopes,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: strictness
                    )
                    out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: resWhere))
                } else {
                    var fnScopes = scopes
                    fnScopes.append(LocalScope(valueLocals: fnLocals))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: strictness)
                    out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: []))
                }

            case .aliasDecl(let vis, let name, let target):
                try validateLocalVisibility(vis, kind: "alias", name: name)
                let resolvedTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes)
                scopes[scopes.count - 1].valueLocals.insert(name)
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.aliasDecl(visibility: .private, name: name, target: resolvedTarget))

            case .aliasTypeDecl(let vis, let name, let targetType):
                try validateLocalVisibility(vis, kind: "alias", name: name)
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                scopes[scopes.count - 1].valueLocals.insert(name)
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.aliasTypeDecl(visibility: .private, name: name, targetType: resTarget))

            case .genericAliasDecl(let vis, let name, let tp, let targetType):
                try validateLocalVisibility(vis, kind: "alias", name: name)
                let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: gaParams, assocNames: [])
                scopes[scopes.count - 1].valueLocals.insert(name)
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.genericAliasDecl(visibility: .private, name: name, typeParams: resTp, targetType: resTarget))

            case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                try validateLocalVisibility(vis, kind: "struct", name: name)
                let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: stParams)
                let resFields = try fields.map {
                    LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: stParams, assocNames: []))
                }
                var deinitScopes = scopes
                deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
                let resDeinit = try deinitBody.map {
                    try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: strictness)
                }
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.structDecl(visibility: .private, isLocal: isLocal, name: name, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

            case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                try validateLocalVisibility(vis, kind: "union", name: name)
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(try resolveUnionDeclBody(
                    visibility: .private,
                    annotations: ann,
                    canonicalName: name,
                    typeParams: tp,
                    conformances: conf,
                    variants: variants,
                    associatedTypes: assoc,
                    methods: methods,
                    operators: ops,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: scopes,
                    outerTypeParams: activeTypeParams,
                    strictness: strictness
                ))

            case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                try validateLocalVisibility(vis, kind: "object", name: name)
                let resolved = try resolveObjectDeclBody(
                    visibility: .private, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, canonicalName: name,
                    displayName: name,
                    typeParams: tp, conformances: conf, associatedTypes: assoc,
                    fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                    methods: methods, operators: ops, whereDecls: whereDecls,
                    in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams,
                    strictness: strictness
                )
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(resolved)

            case .newtypeDecl(let vis, let name, let underlying, let conf):
                try validateLocalVisibility(vis, kind: "newtype", name: name)
                let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.newtypeDecl(visibility: .private, name: name, underlyingType: resU, conformances: resConf))

            case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                try validateLocalVisibility(vis, kind: "typespec", name: name)
                let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes) }
                let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: tsParams) }
                scopes[scopes.count - 1].typeLocals.insert(name)
                out.append(.typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

            case .comptimeBlock(let body):
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                out.append(.comptimeBlock(resBody))

            case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingleExprBody, let body, let whereDecls):
                let resolved = try resolveClosureParts(
                    captures: captures,
                    params: params,
                    retType: ret,
                    body: body,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: scopes,
                    activeTypeParams: activeTypeParams,
                    strictness: strictness,
                    registerLocalName: name
                )
                scopes[scopes.count - 1].valueLocals.insert(name)
                out.append(.closureDecl(annotations: ann, name: name, captures: captures, params: resolved.params, returnType: resolved.returnType, isSingleExprBody: isSingleExprBody, body: resolved.body, whereDecls: whereDecls))

            case .stmtWithWhere(let innerStmt, let whereDecls):
                var whereNames = Set<String>()
                for wd in whereDecls {
                    if case .closureDecl(_, let wName, _, _, _, _, _, _) = wd.unwrappingDoc.stmt {
                        whereNames.insert(wName)
                    } else if case .funcDecl(_, _, _, let wName, _, _, _, _, _, _) = wd.unwrappingDoc.stmt {
                        whereNames.insert(wName)
                    }
                }
                var whereScopes = scopes
                whereScopes.append(LocalScope(valueLocals: whereNames))
                let resWhere = try resolveBlockStatements(whereDecls, in: moduleID, openScopeID: openScopeID, localScopes: whereScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                let resInnerList = try resolveBlockStatements([innerStmt], in: moduleID, openScopeID: openScopeID, localScopes: whereScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                let resInner = resInnerList[0]
                if case .letDecl(_, let n, _, _) = innerStmt.unwrappingDoc.stmt {
                    scopes[scopes.count - 1].valueLocals.insert(n)
                } else if case .varDecl(let n, _, _) = innerStmt.unwrappingDoc.stmt {
                    scopes[scopes.count - 1].valueLocals.insert(n)
                }
                out.append(.stmtWithWhere(stmt: resInner, whereDecls: resWhere))

            case .expr(let e):
                out.append(.expr(try resolveExpr(e, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)))
            }
        }
        return out
    }
}
