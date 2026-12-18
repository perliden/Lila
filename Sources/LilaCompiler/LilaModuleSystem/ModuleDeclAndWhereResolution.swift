// ModuleDeclAndWhereResolution.swift
//
// Union, object, member, and `where` module declaration resolution
// for `ModuleResolutionContext`.

import Foundation

extension ModuleResolutionContext {
    func resolveTypeMembers(
        canonicalName: String,
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        baseScopes: [LocalScope],
        sigScopes: [LocalScope]? = nil,
        whereOuterScopes: [LocalScope]? = nil,
        outerAssocNames: Set<String> = [],
        strictness: LilaStrictnessLevel
    ) throws -> (Set<String>, [LilaAssociatedTypeBinding], [LilaObjectMethod], [LilaOperatorDecl]) {
        let signatureScopes = sigScopes ?? baseScopes
        let memberWhereOuter = whereOuterScopes ?? localScopes
        let assocNames = Set(associatedTypes.map(\.name)).union(outerAssocNames)
        let resAssoc = try associatedTypes.map {
            LilaAssociatedTypeBinding(
                name: $0.name,
                type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            )
        }
        let resMethods = try methods.map { m -> LilaObjectMethod in
            let methodSigScopes = (m.visibility == .isolated) ? baseScopes : signatureScopes
            let resParams = try resolveParams(m.params, in: moduleID, openScopeID: openScopeID, localScopes: methodSigScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            let resRet = try resolveType(m.returnType, in: moduleID, openScopeID: openScopeID, localScopes: methodSigScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            if !m.whereDecls.isEmpty {
                let (resWhere, resBody) = try resolveWhereModule(
                    whereDecls: m.whereDecls,
                    wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).\(m.name)"),
                    enclosingDisplayName: m.name,
                    enclosingParamNames: Set(m.params.map(\.name)),
                    enclosingComptimeNames: objComptimeNames,
                    enclosingTypeParamNames: objTypeParams,
                    enclosingAssocNames: assocNames,
                    enclosingBody: m.body,
                    outerScopes: memberWhereOuter,
                    in: moduleID,
                    openScopeID: openScopeID,
                    enclosingStrictness: strictness
                )
                return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, isSingleExprBody: m.isSingleExprBody, body: resBody, whereDecls: resWhere, docComment: m.docComment)
            }
            var mScopes = baseScopes
            mScopes.append(LocalScope(valueLocals: Set(m.params.map(\.name))))
            let resBody = try resolveBlockStatements(m.body, in: moduleID, openScopeID: openScopeID, localScopes: mScopes, activeTypeParams: objTypeParams, strictness: strictness)
            return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, isSingleExprBody: m.isSingleExprBody, body: resBody, docComment: m.docComment)
        }
        let resOps = try operators.map { op -> LilaOperatorDecl in
            let resParams = try resolveParams(op.params, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            let resRet = try resolveType(op.returnType, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            if !op.whereDecls.isEmpty {
                let (resWhere, resBody) = try resolveWhereModule(
                    whereDecls: op.whereDecls,
                    wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).op_\(op.op.mangledName)"),
                    enclosingDisplayName: "operator \(op.op.rawValue)",
                    enclosingParamNames: Set(op.params.map(\.name)),
                    enclosingComptimeNames: objComptimeNames,
                    enclosingTypeParamNames: objTypeParams,
                    enclosingAssocNames: assocNames,
                    enclosingBody: op.body,
                    outerScopes: memberWhereOuter,
                    in: moduleID,
                    openScopeID: openScopeID,
                    enclosingStrictness: strictness
                )
                return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, isSingleExprBody: op.isSingleExprBody, body: resBody, whereDecls: resWhere, docComment: op.docComment)
            }
            var opScopes = baseScopes
            opScopes.append(LocalScope(valueLocals: Set(op.params.map(\.name))))
            let resBody = try resolveBlockStatements(op.body, in: moduleID, openScopeID: openScopeID, localScopes: opScopes, activeTypeParams: objTypeParams, strictness: strictness)
            return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, isSingleExprBody: op.isSingleExprBody, body: resBody, docComment: op.docComment)
        }
        return (assocNames, resAssoc, resMethods, resOps)
    }

    func resolveUnionDeclBody(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        canonicalName: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        outerTypeParams: Set<String>,
        outerAssocNames: Set<String> = [],
        strictness: LilaStrictnessLevel
    ) throws -> LilaStmt {
        let (resTp, uTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
        let uComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
        var uBaseScopes = localScopes
        if !uComptimeNames.isEmpty {
            uBaseScopes.append(LocalScope(valueLocals: uComptimeNames))
        }
        let (assocNames, resAssoc, resMethods, resOps) = try resolveTypeMembers(
            canonicalName: canonicalName,
            objComptimeNames: uComptimeNames,
            objTypeParams: uTypeParams,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            baseScopes: uBaseScopes,
            outerAssocNames: outerAssocNames,
            strictness: strictness
        )
        let resConf = try resolveConformances(conformances, in: moduleID, openScopeID: openScopeID, localScopes: uBaseScopes, activeTypeParams: uTypeParams)
        let resVariants = try variants.map { v in
            LilaUnionVariant(
                name: v.name,
                fields: try v.fields.map {
                    LilaStructField(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: uBaseScopes, activeTypeParams: uTypeParams, assocNames: assocNames)
                    )
                }
            )
        }
        return .unionDecl(
            visibility: visibility,
            annotations: annotations,
            name: canonicalName,
            typeParams: resTp,
            conformances: resConf,
            variants: resVariants,
            associatedTypes: resAssoc,
            methods: resMethods,
            operators: resOps
        )
    }

    func resolveObjectDeclBody(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        canonicalName: String,
        displayName: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        outerTypeParams: Set<String>,
        strictness: LilaStrictnessLevel
    ) throws -> LilaStmt {
        let (resTp, objTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
        let objComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
        var objSigScopes = localScopes
        if !objComptimeNames.isEmpty {
            objSigScopes.append(LocalScope(valueLocals: objComptimeNames))
        }

        let resWhereDecls: [LilaStmt]
        let objWhereScope: LocalScope?
        if !whereDecls.isEmpty {
            var collisionNames = Set(typeParams.map(\.name))
            collisionNames.formUnion(fields.map(\.name))
            collisionNames.formUnion(methods.map(\.name))
            let (rw, _, entries) = try resolveWhereModuleWithEntries(
                whereDecls: whereDecls,
                wherePrefix: allocateWherePrefix(forEnclosing: canonicalName),
                enclosingDisplayName: displayName,
                enclosingParamNames: collisionNames,
                enclosingComptimeNames: [],
                enclosingTypeParamNames: [],
                enclosingAssocNames: [],
                enclosingBody: [],
                outerScopes: localScopes,
                in: moduleID,
                openScopeID: openScopeID,
                enclosingStrictness: strictness
            )
            resWhereDecls = rw
            objWhereScope = LocalScope(whereDecls: entries)
        } else {
            resWhereDecls = []
            objWhereScope = nil
        }

        var objBodyScopes = localScopes
        var objWhereOuterScopes = localScopes
        if let ws = objWhereScope {
            objBodyScopes.append(ws)
            objWhereOuterScopes.append(ws)
        }
        if !objComptimeNames.isEmpty {
            objBodyScopes.append(LocalScope(valueLocals: objComptimeNames))
        }

        let (assocNames, resAssoc, resMethods, resOps) = try resolveTypeMembers(
            canonicalName: canonicalName,
            objComptimeNames: objComptimeNames,
            objTypeParams: objTypeParams,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            baseScopes: objBodyScopes,
            sigScopes: objSigScopes,
            whereOuterScopes: objWhereOuterScopes,
            strictness: strictness
        )
        let resConf = try resolveConformances(conformances, in: moduleID, openScopeID: openScopeID, localScopes: objSigScopes, activeTypeParams: objTypeParams)
        let resFields = try fields.map { f in
            LilaObjectField(
                visibility: f.visibility,
                isMutable: f.isMutable,
                name: f.name,
                type: try resolveType(f.type, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                defaultValue: try f.defaultValue.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams)
                },
                docComment: f.docComment
            )
        }
        let resInit = try initializer.map { initDef -> LilaObjectInit in
            let resParams = try resolveParams(initDef.params, in: moduleID, openScopeID: openScopeID, localScopes: objSigScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
            if !initDef.whereDecls.isEmpty {
                let (resWhere, resBody) = try resolveWhereModule(
                    whereDecls: initDef.whereDecls,
                    wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).init"),
                    enclosingDisplayName: "init",
                    enclosingParamNames: Set(initDef.params.map(\.name)),
                    enclosingComptimeNames: objComptimeNames,
                    enclosingTypeParamNames: objTypeParams,
                    enclosingAssocNames: assocNames,
                    enclosingBody: initDef.body,
                    outerScopes: objWhereOuterScopes,
                    in: moduleID,
                    openScopeID: openScopeID,
                    enclosingStrictness: strictness
                )
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody, whereDecls: resWhere, docComment: initDef.docComment)
            }
            var initScopes = objBodyScopes
            initScopes.append(LocalScope(valueLocals: Set(initDef.params.map(\.name))))
            let resBody = try resolveBlockStatements(initDef.body, in: moduleID, openScopeID: openScopeID, localScopes: initScopes, activeTypeParams: objTypeParams, strictness: strictness)
            return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody, docComment: initDef.docComment)
        }
        let resDeinit = try deinitDecl.map { d -> LilaObjectDeinit in
            if !d.whereDecls.isEmpty {
                let (resWhere, resBody) = try resolveWhereModule(
                    whereDecls: d.whereDecls,
                    wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).deinit"),
                    enclosingDisplayName: "deinit",
                    enclosingParamNames: [],
                    enclosingComptimeNames: objComptimeNames,
                    enclosingTypeParamNames: objTypeParams,
                    enclosingAssocNames: assocNames,
                    enclosingBody: d.body,
                    outerScopes: objWhereOuterScopes,
                    in: moduleID,
                    openScopeID: openScopeID,
                    enclosingStrictness: strictness
                )
                return LilaObjectDeinit(annotations: d.annotations, body: resBody, whereDecls: resWhere)
            }
            let resBody = try resolveBlockStatements(d.body, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams, strictness: strictness)
            return LilaObjectDeinit(annotations: d.annotations, body: resBody)
        }
        return .objectDecl(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: isLocal,
            name: canonicalName,
            typeParams: resTp,
            conformances: resConf,
            associatedTypes: resAssoc,
            fields: resFields,
            initializer: resInit,
            deinitDecl: resDeinit,
            methods: resMethods,
            operators: resOps,
            whereDecls: resWhereDecls
        )
    }

    func resolveWhereModule(
        whereDecls: [LilaStmt],
        wherePrefix: String,
        enclosingDisplayName: String,
        enclosingParamNames: Set<String>,
        enclosingComptimeNames: Set<String>,
        enclosingTypeParamNames: Set<String>,
        enclosingAssocNames: Set<String>,
        enclosingBody: [LilaStmt],
        outerScopes: [LocalScope],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        enclosingStrictness: LilaStrictnessLevel
    ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt]) {
        let (rw, rb, _) = try resolveWhereModuleWithEntries(
            whereDecls: whereDecls,
            wherePrefix: wherePrefix,
            enclosingDisplayName: enclosingDisplayName,
            enclosingParamNames: enclosingParamNames,
            enclosingComptimeNames: enclosingComptimeNames,
            enclosingTypeParamNames: enclosingTypeParamNames,
            enclosingAssocNames: enclosingAssocNames,
            enclosingBody: enclosingBody,
            outerScopes: outerScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: enclosingStrictness
        )
        return (rw, rb)
    }

    func resolveWhereModuleWithEntries(
        whereDecls: [LilaStmt],
        wherePrefix: String,
        enclosingDisplayName: String,
        enclosingParamNames: Set<String>,
        enclosingComptimeNames: Set<String>,
        enclosingTypeParamNames: Set<String>,
        enclosingAssocNames: Set<String>,
        enclosingBody: [LilaStmt],
        outerScopes: [LocalScope],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        enclosingStrictness: LilaStrictnessLevel
    ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt], whereEntries: [String: ModuleDeclEntry]) {
        // 1. Validate permitted constructs and collect `open` directives + declared entries.
        var whereOpenScope = LocalScope()
        var hasWhereOpens = false
        var whereEntries: [String: ModuleDeclEntry] = [:]
        var declaredOrder: [(name: String, entry: ModuleDeclEntry)] = []
        let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }

        func registerWhereDecl(name: String, kind: ModuleDeclKind, unionVariants: [String] = [], isComptimeFunc: Bool = false) throws {
            if LilaType.builtInTypeNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInType(name)
            }
            if LilaType.builtInTypespecNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
            }
            if whereEntries[name] != nil {
                throw LilaCompileError.duplicateDeclaration(name)
            }
            if name == enclosingDisplayName {
                throw LilaCompileError.whereDeclConflictsWithEnclosing(name: name, enclosing: enclosingDisplayName)
            }
            if enclosingParamNames.contains(name) {
                throw LilaCompileError.whereDeclConflictsWithParameter(name: name, param: name, enclosing: enclosingDisplayName)
            }
            let canon = "\(wherePrefix).\(name)"
            if tree.nodes[moduleID].isStdlib {
                stdlibCanonicalNames.insert(canon)
            }
            declStrictness[canon] = enclosingStrictness
            let entry = ModuleDeclEntry(
                name: name,
                canonicalName: canon,
                kind: kind,
                visibility: .private,
                ownerModule: moduleID,
                fileID: nil,
                unionVariantNames: unionVariants
            )
            whereEntries[name] = entry
            declaredOrder.append((name: name, entry: entry))
        }

        for rawDecl in whereDecls {
            let decl = rawDecl.unwrappingDoc.stmt
            switch decl {
            case .openDecl(let isPublic, let path, let kind):
                if isPublic {
                    throw LilaCompileError.whereDeclNotAllowed(kind: "'public open'")
                }
                hasWhereOpens = true
                try applyOpenToLocalScope(
                    isPublic: false,
                    path: path,
                    kind: kind,
                    in: moduleID,
                    viewerFileID: viewerFileID,
                    strictness: enclosingStrictness,
                    into: &whereOpenScope
                )
            case .funcDecl(_, _, let isCt, let name, _, _, _, _, _, _):
                try registerWhereDecl(name: name, kind: .funcDecl, isComptimeFunc: isCt)
            case .letDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .letDecl)
            case .structDecl(_, _, let name, _, _, _, _):
                try registerWhereDecl(name: name, kind: .structDecl)
            case .unionDecl(_, _, let name, _, _, let variants, _, _, _):
                try registerWhereDecl(name: name, kind: .unionDecl, unionVariants: variants.map(\.name))
            case .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                try registerWhereDecl(name: name, kind: .objectDecl)
            case .newtypeDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .newtypeDecl)
            case .aliasDecl(_, let name, _), .aliasTypeDecl(_, let name, _), .genericAliasDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .aliasDecl)
            case .typespecDecl(_, let name, _, _, _, _):
                try registerWhereDecl(name: name, kind: .typespecDecl)
            case .comptimeBlock:
                break
            case .varDecl:
                throw LilaCompileError.whereDeclNotAllowed(kind: "mutable 'var' declaration")
            case .moduleDecl, .moduleHeader, .strictnessDirective:
                throw LilaCompileError.whereDeclNotAllowed(kind: "'module' declaration")
            default:
                throw LilaCompileError.whereDeclNotAllowed(kind: "executable statement")
            }
        }

        // 2. Check module collisions and emit shadowing warnings against outer declarations.
        var checkOuterScopes = outerScopes
        if hasWhereOpens {
            checkOuterScopes.append(whereOpenScope)
        }
        for (name, _) in declaredOrder {
            try LilaModuleSystem.checkLocalBindingDoesNotShadowVisibleModule(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree)
            if let outerLookup = try? LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree) {
                switch outerLookup {
                case .localBinding, .declaration, .unionVariants:
                    warnings.append(
                        LilaCompileWarning(
                            message: "'\(name)' in 'where' module of '\(enclosingDisplayName)' shadows an outer declaration"
                        )
                    )
                case .module, .none:
                    break
                }
            }
        }

        // 3. Build inner lookup scopes for declarations inside `where`
        // (`whereOpens` stays strictly inside `whereInnerScopes` and never enters `bodyScopes`).
        var whereInnerScopes = outerScopes
        if !enclosingComptimeNames.isEmpty {
            whereInnerScopes.append(LocalScope(valueLocals: enclosingComptimeNames))
        }
        if hasWhereOpens {
            whereInnerScopes.append(whereOpenScope)
        }
        whereInnerScopes.append(LocalScope(whereDecls: whereEntries))

        var whereConsts: [(canonicalName: String, stmt: LilaStmt)] = []
        var whereOtherDecls: [LilaStmt] = []
        var whereFuncRefs: [String: (vars: Set<String>, calls: Set<String>)] = [:]

        for rawDecl in whereDecls {
            let decl = rawDecl.unwrappingDoc.stmt
            switch decl {
            case .openDecl:
                break

            case .letDecl(_, let name, let rawType, let val):
                let canon = whereEntries[name]!.canonicalName
                let resType = try rawType.map {
                    try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                }
                let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames)
                let wrappedVal: LilaExpr
                if case .comptimeExpr = resVal {
                    wrappedVal = resVal
                } else {
                    wrappedVal = .comptimeExpr(resVal)
                }
                whereConsts.append((canon, .letDecl(visibility: .private, name: canon, type: resType, value: wrappedVal)))

            case .funcDecl(_, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let nestedWhere):
                let canon = whereEntries[name]!.canonicalName
                let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                let resParams = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: fnTypeParams, assocNames: enclosingAssocNames)
                let resRet = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: fnTypeParams, assocNames: enclosingAssocNames)
                let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                let resNestedWhere: [LilaStmt]
                let resBody: [LilaStmt]
                if !nestedWhere.isEmpty {
                    (resNestedWhere, resBody) = try resolveWhereModule(
                        whereDecls: nestedWhere,
                        wherePrefix: allocateWherePrefix(forEnclosing: canon),
                        enclosingDisplayName: name,
                        enclosingParamNames: Set(params.map(\.name)),
                        enclosingComptimeNames: fnComptimes,
                        enclosingTypeParamNames: fnTypeParams,
                        enclosingAssocNames: enclosingAssocNames,
                        enclosingBody: body,
                        outerScopes: whereInnerScopes,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: enclosingStrictness
                    )
                } else {
                    resNestedWhere = []
                    var fnScopes = whereInnerScopes
                    fnScopes.append(LocalScope(valueLocals: fnLocals))
                    resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: enclosingStrictness)
                }
                var refs = (vars: Set<String>(), calls: Set<String>())
                LilaModuleSystem.collectExprReferences(in: resBody, into: &refs)
                LilaModuleSystem.collectExprReferences(in: resNestedWhere, into: &refs)
                whereFuncRefs[canon] = refs
                funcReferencesByCanonical[canon] = refs
                whereOtherDecls.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: resNestedWhere))

            case .structDecl(_, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                let canon = whereEntries[name]!.canonicalName
                let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: stParams)
                let resFields = try fields.map {
                    LilaStructField(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: stParams, assocNames: enclosingAssocNames)
                    )
                }
                var deinitScopes = whereInnerScopes
                deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
                let resDeinit = try deinitBody.map {
                    try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: enclosingStrictness)
                }
                whereOtherDecls.append(.structDecl(visibility: .private, isLocal: isLocal, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

            case .unionDecl(_, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                let canon = whereEntries[name]!.canonicalName
                whereOtherDecls.append(try resolveUnionDeclBody(
                    visibility: .private,
                    annotations: ann,
                    canonicalName: canon,
                    typeParams: tp,
                    conformances: conf,
                    variants: variants,
                    associatedTypes: assoc,
                    methods: methods,
                    operators: ops,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: whereInnerScopes,
                    outerTypeParams: enclosingTypeParamNames,
                    outerAssocNames: enclosingAssocNames,
                    strictness: enclosingStrictness
                ))

            case .objectDecl(_, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let nestedWhereDecls):
                let canon = whereEntries[name]!.canonicalName
                whereOtherDecls.append(try resolveObjectDeclBody(
                    visibility: .private,
                    annotations: ann,
                    isSynchronized: isSync,
                    isIsolated: isIso,
                    isLocal: isLocal,
                    canonicalName: canon,
                    displayName: name,
                    typeParams: tp,
                    conformances: conf,
                    associatedTypes: assoc,
                    fields: fields,
                    initializer: initDecl,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: ops,
                    whereDecls: nestedWhereDecls,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: whereInnerScopes,
                    outerTypeParams: enclosingTypeParamNames,
                    strictness: enclosingStrictness
                ))

            case .newtypeDecl(_, let name, let underlying, let conf):
                let canon = whereEntries[name]!.canonicalName
                let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames)
                whereOtherDecls.append(.newtypeDecl(visibility: .private, name: canon, underlyingType: resU, conformances: resConf))

            case .aliasDecl(_, let name, let target):
                let canon = whereEntries[name]!.canonicalName
                let resTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes)
                canonicalAliasTargets[canon] = resTarget
                whereOtherDecls.append(.aliasDecl(visibility: .private, name: canon, target: resTarget))

            case .aliasTypeDecl(_, let name, let targetType):
                let canon = whereEntries[name]!.canonicalName
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                whereOtherDecls.append(.aliasTypeDecl(visibility: .private, name: canon, targetType: resTarget))

            case .genericAliasDecl(_, let name, let tp, let targetType):
                let canon = whereEntries[name]!.canonicalName
                let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: gaParams, assocNames: enclosingAssocNames)
                whereOtherDecls.append(.genericAliasDecl(visibility: .private, name: canon, typeParams: resTp, targetType: resTarget))

            case .typespecDecl(_, let name, let isSealed, let tp, let permitted, let body):
                let canon = whereEntries[name]!.canonicalName
                let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes) }
                let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: tsParams) }
                whereOtherDecls.append(.typespecDecl(visibility: .private, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

            case .comptimeBlock(let body):
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, strictness: enclosingStrictness)
                whereOtherDecls.append(.comptimeBlock(resBody))

            default:
                break
            }
        }

        let sortedWhereConsts = try LilaModuleSystem.sortModuleConstants(
            whereConsts,
            funcReferencesByCanonical: whereFuncRefs.merging(funcReferencesByCanonical) { a, _ in a }
        )
        let resolvedWhereDecls = sortedWhereConsts + whereOtherDecls

        // 4. Resolve enclosing body: inner locals -> params -> `where` decls -> outer scopes.
        // Notice `whereOpens` is omitted so `open` in `where` does not leak into enclosingBody.
        var bodyScopes = outerScopes
        bodyScopes.append(LocalScope(whereDecls: whereEntries))
        let bodyLocals = enclosingParamNames.union(enclosingComptimeNames)
        if !bodyLocals.isEmpty {
            bodyScopes.append(LocalScope(valueLocals: bodyLocals))
        }
        let resolvedBody = try resolveBlockStatements(enclosingBody, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: enclosingTypeParamNames, strictness: enclosingStrictness)
        return (resolvedWhereDecls, resolvedBody, whereEntries)
    }
}
