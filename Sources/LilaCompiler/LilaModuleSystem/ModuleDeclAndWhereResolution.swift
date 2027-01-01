// ModuleDeclAndWhereResolution.swift
//
// Union, object, member, and `where` module declaration resolution
// for `ModuleResolutionContext`.

import Foundation

private struct ResolvedCallableBody {
    let whereDecls: [LilaStmt]
    let body: [LilaStmt]
}

private struct ObjectWhereResolution {
    let resolvedDecls: [LilaStmt]
    let whereScope: LilaModuleSystem.LocalScope?
}

private struct WhereModuleDeclCollection {
    let entries: [String: ModuleDeclEntry]
    let declaredNames: [String]
    let declAllowedWarnings: [String: LilaAllowedWarnings]
    let openScope: LilaModuleSystem.LocalScope
    let hasOpens: Bool
}

/// Shared immutable inputs for resolving declarations inside a single `where` module.
private struct WhereDeclResolutionContext {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID?
    let entries: [String: ModuleDeclEntry]
    let innerScopes: [LilaModuleSystem.LocalScope]
    let typeParamNames: Set<String>
    let assocNames: Set<String>
    let strictness: LilaStrictnessLevel
    let allowedWarnings: LilaAllowedWarnings

    func canonicalName(for name: String) throws -> String {
        guard let entry = entries[name] else {
            // Pass 1 registers every allowed declaration before pass 2 resolves it.
            throw LilaCompileError.whereDeclNotAllowed(kind: "'\(name)' declaration")
        }
        return entry.canonicalName
    }
}

private struct ResolvedWhereConst {
    let canonicalName: String
    let stmt: LilaStmt
}

extension ModuleResolutionContext {
    private func resolveTypeMembers(
        canonicalName: String,
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        bodyScopes: [LocalScope],
        signatureScopes: [LocalScope]? = nil,
        whereOuterScopes: [LocalScope],
        outerAssocNames: Set<String> = [],
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> (Set<String>, [LilaAssociatedTypeBinding], [LilaObjectMethod], [LilaOperatorDecl]) {
        let memberSignatureScopes = signatureScopes ?? bodyScopes
        let assocNames = Set(associatedTypes.map(\.name)).union(outerAssocNames)
        let resAssoc = try associatedTypes.map {
            LilaAssociatedTypeBinding(
                name: $0.name,
                type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: memberSignatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                allowedWarnings: $0.allowedWarnings
            )
        }
        let resMethods = try methods.map {
            try resolveObjectMethod(
                $0,
                canonicalName: canonicalName,
                objComptimeNames: objComptimeNames,
                objTypeParams: objTypeParams,
                assocNames: assocNames,
                bodyScopes: bodyScopes,
                signatureScopes: memberSignatureScopes,
                whereOuterScopes: whereOuterScopes,
                in: moduleID,
                openScopeID: openScopeID,
                strictness: strictness,
                ownerAllowedWarnings: allowedWarnings
            )
        }
        let resOps = try operators.map {
            try resolveOperatorMember(
                $0,
                canonicalName: canonicalName,
                objComptimeNames: objComptimeNames,
                objTypeParams: objTypeParams,
                assocNames: assocNames,
                bodyScopes: bodyScopes,
                signatureScopes: memberSignatureScopes,
                whereOuterScopes: whereOuterScopes,
                in: moduleID,
                openScopeID: openScopeID,
                strictness: strictness,
                ownerAllowedWarnings: allowedWarnings
            )
        }
        return (assocNames, resAssoc, resMethods, resOps)
    }

    /// Resolves a callable's body, either through its nested `where` module or a
    /// plain block with parameter locals. Prefix allocation is deferred inside the
    /// `where` branch so non-`where` callables never consume a prefix.
    private func resolveCallableBody(
        whereDecls: [LilaStmt],
        whereEnclosingCanonical: String,
        enclosingDisplayName: String,
        paramNames: Set<String>,
        enclosingComptimeNames: Set<String>,
        enclosingTypeParamNames: Set<String>,
        enclosingAssocNames: Set<String>,
        enclosingBody: [LilaStmt],
        whereOuterScopes: [LocalScope],
        bodyBaseScopes: [LocalScope],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        enclosingStrictness: LilaStrictnessLevel,
        enclosingAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> ResolvedCallableBody {
        if !whereDecls.isEmpty {
            let resolved = try resolveWhereModule(
                whereDecls: whereDecls,
                wherePrefix: allocateWherePrefix(forEnclosing: whereEnclosingCanonical),
                enclosingDisplayName: enclosingDisplayName,
                enclosingParamNames: paramNames,
                enclosingComptimeNames: enclosingComptimeNames,
                enclosingTypeParamNames: enclosingTypeParamNames,
                enclosingAssocNames: enclosingAssocNames,
                enclosingBody: enclosingBody,
                outerScopes: whereOuterScopes,
                in: moduleID,
                openScopeID: openScopeID,
                enclosingStrictness: enclosingStrictness,
                enclosingAllowedWarnings: enclosingAllowedWarnings
            )
            return ResolvedCallableBody(whereDecls: resolved.resolvedWhere, body: resolved.resolvedBody)
        }
        var bodyScopes = bodyBaseScopes
        if !paramNames.isEmpty {
            bodyScopes.append(LocalScope(valueLocals: paramNames))
        }
        let resolvedBody = try resolveBlockStatements(
            enclosingBody,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: bodyScopes,
            activeTypeParams: enclosingTypeParamNames,
            activeAssocNames: enclosingAssocNames,
            strictness: enclosingStrictness,
            allowedWarnings: enclosingAllowedWarnings
        )
        return ResolvedCallableBody(whereDecls: [], body: resolvedBody)
    }

    private func resolveObjectMethod(
        _ m: LilaObjectMethod,
        canonicalName: String,
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        assocNames: Set<String>,
        bodyScopes: [LocalScope],
        signatureScopes: [LocalScope],
        whereOuterScopes: [LocalScope],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        strictness: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> LilaObjectMethod {
        for tp in m.typeParams {
            let shadows = tp.name == "Self"
                || objTypeParams.contains(tp.name)
                || objComptimeNames.contains(tp.name)
                || assocNames.contains(tp.name)
                || LilaType.builtInTypeNames.contains(tp.name)
                || LilaType.builtInTypespecNames.contains(tp.name)
            if shadows {
                throw LilaCompileError.duplicateTypeParameter(tp.name)
            }
        }
        let (resolvedMethodTypeParams, methodTypeParamSet) = try resolveTypeParams(
            m.typeParams,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: signatureScopes,
            outerTypeParams: objTypeParams
        )
        let methodComptimeNames = objComptimeNames.union(resolvedMethodTypeParams.filter(\.isComptime).map(\.name))
        var methodBodyScopes = bodyScopes
        if !methodComptimeNames.isEmpty {
            methodBodyScopes.append(LocalScope(valueLocals: methodComptimeNames))
        }
        // Isolated member signatures resolve against body scopes, which include
        // the enclosing type's `where` declarations.
        var methodSigScopes = (m.visibility == .isolated) ? bodyScopes : signatureScopes
        if !resolvedMethodTypeParams.filter(\.isComptime).map(\.name).isEmpty {
            methodSigScopes.append(LocalScope(valueLocals: Set(resolvedMethodTypeParams.filter(\.isComptime).map(\.name))))
        }
        let resParams = try resolveParams(m.params, in: moduleID, openScopeID: openScopeID, localScopes: methodSigScopes, activeTypeParams: methodTypeParamSet, assocNames: assocNames)
        let resRet = try resolveType(m.returnType, in: moduleID, openScopeID: openScopeID, localScopes: methodSigScopes, activeTypeParams: methodTypeParamSet, assocNames: assocNames)
        var methodWhereOuterScopes = whereOuterScopes
        if !resolvedMethodTypeParams.filter(\.isComptime).map(\.name).isEmpty {
            methodWhereOuterScopes.append(LocalScope(valueLocals: Set(resolvedMethodTypeParams.filter(\.isComptime).map(\.name))))
        }
        let resolved = try resolveCallableBody(
            whereDecls: m.whereDecls,
            whereEnclosingCanonical: "\(canonicalName).\(m.name)",
            enclosingDisplayName: m.name,
            paramNames: Set(m.params.map(\.name)),
            enclosingComptimeNames: methodComptimeNames,
            enclosingTypeParamNames: methodTypeParamSet,
            enclosingAssocNames: assocNames,
            enclosingBody: m.body,
            whereOuterScopes: methodWhereOuterScopes,
            bodyBaseScopes: methodBodyScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: strictness,
            enclosingAllowedWarnings: ownerAllowedWarnings.union(m.annotations.allowedWarnings)
        )
        return LilaObjectMethod(
            annotations: m.annotations,
            visibility: m.visibility,
            isMutating: m.isMutating,
            isConsuming: m.isConsuming,
            name: m.name,
            params: resParams,
            returnType: resRet,
            isSingleExprBody: m.isSingleExprBody,
            body: resolved.body,
            whereDecls: resolved.whereDecls,
            docComment: m.docComment,
            isStatic: m.isStatic,
            isStaticConstant: m.isStaticConstant,
            typeParams: resolvedMethodTypeParams
        )
    }

    private func resolveOperatorMember(
        _ op: LilaOperatorDecl,
        canonicalName: String,
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        assocNames: Set<String>,
        bodyScopes: [LocalScope],
        signatureScopes: [LocalScope],
        whereOuterScopes: [LocalScope],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        strictness: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> LilaOperatorDecl {
        let resParams = try resolveParams(op.params, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
        let resRet = try resolveType(op.returnType, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
        let resolved = try resolveCallableBody(
            whereDecls: op.whereDecls,
            whereEnclosingCanonical: "\(canonicalName).op_\(op.op.mangledName)",
            enclosingDisplayName: "operator \(op.op.rawValue)",
            paramNames: Set(op.params.map(\.name)),
            enclosingComptimeNames: objComptimeNames,
            enclosingTypeParamNames: objTypeParams,
            enclosingAssocNames: assocNames,
            enclosingBody: op.body,
            whereOuterScopes: whereOuterScopes,
            bodyBaseScopes: bodyScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: strictness,
            enclosingAllowedWarnings: ownerAllowedWarnings.union(op.annotations.allowedWarnings)
        )
        return LilaOperatorDecl(
            annotations: op.annotations,
            visibility: op.visibility,
            op: op.op,
            params: resParams,
            returnType: resRet,
            isSingleExprBody: op.isSingleExprBody,
            body: resolved.body,
            whereDecls: resolved.whereDecls,
            docComment: op.docComment
        )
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
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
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
            bodyScopes: uBaseScopes,
            whereOuterScopes: localScopes,
            outerAssocNames: outerAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings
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
        outerAssocNames: Set<String> = [],
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> LilaStmt {
        let (resTp, objTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
        let objComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
        var objSigScopes = localScopes
        if !objComptimeNames.isEmpty {
            objSigScopes.append(LocalScope(valueLocals: objComptimeNames))
        }

        let objectWhere = try resolveObjectWhereBlock(
            whereDecls: whereDecls,
            canonicalName: canonicalName,
            displayName: displayName,
            typeParams: typeParams,
            fields: fields,
            methods: methods,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: localScopes,
            outerAssocNames: outerAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings
        )
        let resWhereDecls = objectWhere.resolvedDecls

        var objBodyScopes = localScopes
        var objWhereOuterScopes = localScopes
        if let ws = objectWhere.whereScope {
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
            bodyScopes: objBodyScopes,
            signatureScopes: objSigScopes,
            whereOuterScopes: objWhereOuterScopes,
            outerAssocNames: outerAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings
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
                docComment: f.docComment,
                allowedWarnings: f.allowedWarnings
            )
        }
        let resInit = try initializer.map {
            try resolveObjectInitializer(
                $0,
                canonicalName: canonicalName,
                signatureScopes: objSigScopes,
                bodyBaseScopes: objBodyScopes,
                whereOuterScopes: objWhereOuterScopes,
                objComptimeNames: objComptimeNames,
                objTypeParams: objTypeParams,
                assocNames: assocNames,
                in: moduleID,
                openScopeID: openScopeID,
                strictness: strictness,
                ownerAllowedWarnings: allowedWarnings
            )
        }
        let resDeinit = try deinitDecl.map {
            try resolveObjectDeinit(
                $0,
                canonicalName: canonicalName,
                bodyBaseScopes: objBodyScopes,
                whereOuterScopes: objWhereOuterScopes,
                objComptimeNames: objComptimeNames,
                objTypeParams: objTypeParams,
                assocNames: assocNames,
                in: moduleID,
                openScopeID: openScopeID,
                strictness: strictness,
                ownerAllowedWarnings: allowedWarnings
            )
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

    private func resolveObjectWhereBlock(
        whereDecls: [LilaStmt],
        canonicalName: String,
        displayName: String,
        typeParams: [LilaTypeParam],
        fields: [LilaObjectField],
        methods: [LilaObjectMethod],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        outerAssocNames: Set<String>,
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> ObjectWhereResolution {
        guard !whereDecls.isEmpty else {
            return ObjectWhereResolution(resolvedDecls: [], whereScope: nil)
        }
        var collisionNames = Set(typeParams.map(\.name))
        collisionNames.formUnion(fields.map(\.name))
        collisionNames.formUnion(methods.map(\.name))
        let (resolvedWhere, _, entries) = try resolveWhereModuleWithEntries(
            whereDecls: whereDecls,
            wherePrefix: allocateWherePrefix(forEnclosing: canonicalName),
            enclosingDisplayName: displayName,
            enclosingParamNames: collisionNames,
            enclosingComptimeNames: [],
            enclosingTypeParamNames: [],
            enclosingAssocNames: outerAssocNames,
            enclosingBody: [],
            outerScopes: localScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: strictness,
            enclosingAllowedWarnings: allowedWarnings
        )
        return ObjectWhereResolution(
            resolvedDecls: resolvedWhere,
            whereScope: LocalScope(whereDecls: entries)
        )
    }

    private func resolveObjectInitializer(
        _ initDef: LilaObjectInit,
        canonicalName: String,
        signatureScopes: [LocalScope],
        bodyBaseScopes: [LocalScope],
        whereOuterScopes: [LocalScope],
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        assocNames: Set<String>,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        strictness: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> LilaObjectInit {
        let resParams = try resolveParams(initDef.params, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
        let resolved = try resolveCallableBody(
            whereDecls: initDef.whereDecls,
            whereEnclosingCanonical: "\(canonicalName).init",
            enclosingDisplayName: "init",
            paramNames: Set(initDef.params.map(\.name)),
            enclosingComptimeNames: objComptimeNames,
            enclosingTypeParamNames: objTypeParams,
            enclosingAssocNames: assocNames,
            enclosingBody: initDef.body,
            whereOuterScopes: whereOuterScopes,
            bodyBaseScopes: bodyBaseScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: strictness,
            enclosingAllowedWarnings: ownerAllowedWarnings.union(initDef.annotations.allowedWarnings)
        )
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: resParams,
            body: resolved.body,
            whereDecls: resolved.whereDecls,
            docComment: initDef.docComment
        )
    }

    private func resolveObjectDeinit(
        _ d: LilaObjectDeinit,
        canonicalName: String,
        bodyBaseScopes: [LocalScope],
        whereOuterScopes: [LocalScope],
        objComptimeNames: Set<String>,
        objTypeParams: Set<String>,
        assocNames: Set<String>,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        strictness: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> LilaObjectDeinit {
        let resolved = try resolveCallableBody(
            whereDecls: d.whereDecls,
            whereEnclosingCanonical: "\(canonicalName).deinit",
            enclosingDisplayName: "deinit",
            paramNames: [],
            enclosingComptimeNames: objComptimeNames,
            enclosingTypeParamNames: objTypeParams,
            enclosingAssocNames: assocNames,
            enclosingBody: d.body,
            whereOuterScopes: whereOuterScopes,
            bodyBaseScopes: bodyBaseScopes,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: strictness,
            enclosingAllowedWarnings: ownerAllowedWarnings.union(d.annotations.allowedWarnings)
        )
        return LilaObjectDeinit(
            annotations: d.annotations,
            body: resolved.body,
            whereDecls: resolved.whereDecls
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
        enclosingStrictness: LilaStrictnessLevel,
        enclosingAllowedWarnings: LilaAllowedWarnings = .empty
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
            enclosingStrictness: enclosingStrictness,
            enclosingAllowedWarnings: enclosingAllowedWarnings
        )
        return (rw, rb)
    }

    private func resolveWhereModuleWithEntries(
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
        enclosingStrictness: LilaStrictnessLevel,
        enclosingAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt], whereEntries: [String: ModuleDeclEntry]) {
        // 1. Validate permitted constructs and collect `open` directives + declared entries.
        let collection = try collectWhereModuleEntries(
            whereDecls: whereDecls,
            wherePrefix: wherePrefix,
            enclosingDisplayName: enclosingDisplayName,
            enclosingParamNames: enclosingParamNames,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: enclosingStrictness,
            enclosingAllowedWarnings: enclosingAllowedWarnings
        )
        let whereEntries = collection.entries

        // 2. Check module collisions and emit shadowing warnings against outer declarations.
        try checkWhereShadowingWarnings(
            declaredNames: collection.declaredNames,
            declAllowedWarnings: collection.declAllowedWarnings,
            enclosingAllowedWarnings: enclosingAllowedWarnings,
            outerScopes: outerScopes,
            whereOpenScope: collection.hasOpens ? collection.openScope : nil,
            enclosingDisplayName: enclosingDisplayName,
            in: moduleID,
            openScopeID: openScopeID
        )

        // 3. Build inner lookup scopes for declarations inside `where`
        // (`whereOpens` stays strictly inside `whereInnerScopes` and never enters `bodyScopes`).
        var whereInnerScopes = outerScopes
        if !enclosingComptimeNames.isEmpty {
            whereInnerScopes.append(LocalScope(valueLocals: enclosingComptimeNames))
        }
        if collection.hasOpens {
            whereInnerScopes.append(collection.openScope)
        }
        whereInnerScopes.append(LocalScope(whereDecls: whereEntries))

        let resolvedWhereDecls = try resolveWhereModuleDeclarations(
            whereDecls: whereDecls,
            entries: whereEntries,
            innerScopes: whereInnerScopes,
            enclosingTypeParamNames: enclosingTypeParamNames,
            enclosingAssocNames: enclosingAssocNames,
            in: moduleID,
            openScopeID: openScopeID,
            enclosingStrictness: enclosingStrictness,
            enclosingAllowedWarnings: enclosingAllowedWarnings
        )

        // 4. Resolve enclosing body: inner locals -> params -> `where` decls -> outer scopes.
        // Notice `whereOpens` is omitted so `open` in `where` does not leak into enclosingBody.
        var bodyScopes = outerScopes
        bodyScopes.append(LocalScope(whereDecls: whereEntries))
        let bodyLocals = enclosingParamNames.union(enclosingComptimeNames)
        if !bodyLocals.isEmpty {
            bodyScopes.append(LocalScope(valueLocals: bodyLocals))
        }
        let resolvedBody = try resolveBlockStatements(
            enclosingBody,
            in: moduleID,
            openScopeID: openScopeID,
            localScopes: bodyScopes,
            activeTypeParams: enclosingTypeParamNames,
            activeAssocNames: enclosingAssocNames,
            strictness: enclosingStrictness,
            allowedWarnings: enclosingAllowedWarnings
        )
        return (resolvedWhereDecls, resolvedBody, whereEntries)
    }

    private func collectWhereModuleEntries(
        whereDecls: [LilaStmt],
        wherePrefix: String,
        enclosingDisplayName: String,
        enclosingParamNames: Set<String>,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        enclosingStrictness: LilaStrictnessLevel,
        enclosingAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> WhereModuleDeclCollection {
        var whereOpenScope = LocalScope()
        var hasWhereOpens = false
        var whereEntries: [String: ModuleDeclEntry] = [:]
        var declaredNames: [String] = []
        var whereDeclAllowByName: [String: LilaAllowedWarnings] = [:]
        let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }

        func registerWhereDecl(
            name: String,
            kind: ModuleDeclKind,
            unionVariants: [String] = [],
            allowedWarnings: LilaAllowedWarnings
        ) throws {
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
            declAllowedWarnings[canon] = allowedWarnings
            let entry = ModuleDeclEntry(
                name: name,
                canonicalName: canon,
                kind: kind,
                visibility: .private,
                ownerModule: moduleID,
                fileID: nil,
                unionVariantNames: unionVariants,
                allowedWarnings: allowedWarnings
            )
            whereEntries[name] = entry
            declaredNames.append(name)
            whereDeclAllowByName[name] = allowedWarnings
        }

        for rawDecl in whereDecls {
            let (_, stmtAllow, decl) = rawDecl.unwrappingDocAndAllow
            let baseAllow = enclosingAllowedWarnings.union(stmtAllow)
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
                    allowedWarnings: baseAllow,
                    into: &whereOpenScope
                )
            case .funcDecl(_, let ann, _, let name, _, _, _, _, _, _):
                try registerWhereDecl(name: name, kind: .funcDecl, allowedWarnings: baseAllow.union(ann.allowedWarnings))
            case .letDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .letDecl, allowedWarnings: baseAllow)
            case .letDestructure:
                throw LilaCompileError.whereDeclNotAllowed(kind: "destructuring 'let' declaration")
            case .structDecl(_, _, let name, _, _, _, _):
                try registerWhereDecl(name: name, kind: .structDecl, allowedWarnings: baseAllow)
            case .unionDecl(_, let ann, let name, _, _, let variants, _, _, _):
                try registerWhereDecl(name: name, kind: .unionDecl, unionVariants: variants.map(\.name), allowedWarnings: baseAllow.union(ann.allowedWarnings))
            case .objectDecl(_, let ann, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                try registerWhereDecl(name: name, kind: .objectDecl, allowedWarnings: baseAllow.union(ann.allowedWarnings))
            case .newtypeDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .newtypeDecl, allowedWarnings: baseAllow)
            case .aliasDecl(_, let name, _), .aliasTypeDecl(_, let name, _), .genericAliasDecl(_, let name, _, _):
                try registerWhereDecl(name: name, kind: .aliasDecl, allowedWarnings: baseAllow)
            case .typespecDecl(_, let name, _, _, _, _):
                try registerWhereDecl(name: name, kind: .typespecDecl, allowedWarnings: baseAllow)
            case .comptimeBlock:
                break
            case .varDecl:
                throw LilaCompileError.whereDeclNotAllowed(kind: "mutable 'var' declaration")
            case .moduleDecl, .moduleHeader, .strictnessDirective:
                throw LilaCompileError.whereDeclNotAllowed(kind: "'module' declaration")
            case .comptimeIf, .comptimeMatch:
                throw LilaCompileError.whereDeclNotAllowed(kind: "compile-time conditional statement")
            case .documented, .allowWarnings, .assignment, .memberAssignment, .subscriptAssignment,
                 .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop,
                 .forEachPatternLoop, .breakStmt, .continueStmt, .returnStmt, .block,
                 .matchStmt, .closureDecl, .stmtWithWhere, .expr:
                throw LilaCompileError.whereDeclNotAllowed(kind: "executable statement")
            }
        }

        return WhereModuleDeclCollection(
            entries: whereEntries,
            declaredNames: declaredNames,
            declAllowedWarnings: whereDeclAllowByName,
            openScope: whereOpenScope,
            hasOpens: hasWhereOpens
        )
    }

    private func checkWhereShadowingWarnings(
        declaredNames: [String],
        declAllowedWarnings: [String: LilaAllowedWarnings],
        enclosingAllowedWarnings: LilaAllowedWarnings,
        outerScopes: [LocalScope],
        whereOpenScope: LocalScope?,
        enclosingDisplayName: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?
    ) throws {
        var checkOuterScopes = outerScopes
        if let whereOpenScope {
            checkOuterScopes.append(whereOpenScope)
        }
        for name in declaredNames {
            try LilaModuleSystem.checkLocalBindingDoesNotShadowVisibleModule(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree)
            if enclosingAllowedWarnings.contains(.whereShadowing) || (declAllowedWarnings[name]?.contains(.whereShadowing) ?? false) {
                continue
            }
            // Warning is best-effort; an ambiguous outer lookup must not fail compilation here.
            if let outerLookup = try? LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree) {
                switch outerLookup {
                case .localBinding, .declaration, .unionVariants, .patternOrVariant:
                    warnings.append(
                        LilaCompileWarning(
                            message: "[whereShadowing] '\(name)' in 'where' module of '\(enclosingDisplayName)' shadows an outer declaration"
                        )
                    )
                case .module, .none:
                    break
                }
            }
        }
    }

    private func resolveWhereModuleDeclarations(
        whereDecls: [LilaStmt],
        entries: [String: ModuleDeclEntry],
        innerScopes: [LocalScope],
        enclosingTypeParamNames: Set<String>,
        enclosingAssocNames: Set<String>,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        enclosingStrictness: LilaStrictnessLevel,
        enclosingAllowedWarnings: LilaAllowedWarnings = .empty
    ) throws -> [LilaStmt] {
        let ctx = WhereDeclResolutionContext(
            moduleID: moduleID,
            openScopeID: openScopeID,
            entries: entries,
            innerScopes: innerScopes,
            typeParamNames: enclosingTypeParamNames,
            assocNames: enclosingAssocNames,
            strictness: enclosingStrictness,
            allowedWarnings: enclosingAllowedWarnings
        )
        var whereConsts: [(canonicalName: String, stmt: LilaStmt)] = []
        var whereOtherDecls: [LilaStmt] = []

        for rawDecl in whereDecls {
            let (_, stmtAllow, decl) = rawDecl.unwrappingDocAndAllow
            let declAllow = enclosingAllowedWarnings.union(stmtAllow)
            switch decl {
            case .openDecl:
                break

            case .letDecl(_, let name, let rawType, let val):
                let resolved = try resolveWhereLetDecl(name: name, rawType: rawType, value: val, in: ctx)
                let wrapped: LilaStmt = stmtAllow.isEmpty
                    ? resolved.stmt
                    : .allowWarnings(AllowWarningsPayload(allowedWarnings: stmtAllow, stmt: resolved.stmt))
                whereConsts.append((canonicalName: resolved.canonicalName, stmt: wrapped))

            case .letDestructure:
                throw LilaCompileError.whereDeclNotAllowed(kind: "destructuring 'let' declaration")

            case .funcDecl(_, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let nestedWhere):
                whereOtherDecls.append(try resolveWhereFuncDecl(
                    annotations: ann,
                    isComptime: isCt,
                    name: name,
                    typeParams: tp,
                    params: params,
                    returnType: ret,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    nestedWhere: nestedWhere,
                    allowedWarnings: declAllow.union(ann.allowedWarnings),
                    in: ctx
                ))

            case .structDecl(_, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                let resolved = try resolveWhereStructDecl(
                    isLocal: isLocal,
                    name: name,
                    typeParams: tp,
                    conformances: conf,
                    fields: fields,
                    deinitBody: deinitBody,
                    allowedWarnings: declAllow,
                    in: ctx
                )
                recordNominalReferences(for: resolved)
                whereOtherDecls.append(resolved)

            case .unionDecl(_, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                let canon = try ctx.canonicalName(for: name)
                let resolved = try resolveUnionDeclBody(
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
                    localScopes: innerScopes,
                    outerTypeParams: enclosingTypeParamNames,
                    outerAssocNames: enclosingAssocNames,
                    strictness: enclosingStrictness,
                    allowedWarnings: declAllow.union(ann.allowedWarnings)
                )
                recordNominalReferences(for: resolved)
                whereOtherDecls.append(resolved)

            case .objectDecl(_, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let nestedWhereDecls):
                let canon = try ctx.canonicalName(for: name)
                let resolved = try resolveObjectDeclBody(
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
                    localScopes: innerScopes,
                    outerTypeParams: enclosingTypeParamNames,
                    outerAssocNames: enclosingAssocNames,
                    strictness: enclosingStrictness,
                    allowedWarnings: declAllow.union(ann.allowedWarnings)
                )
                recordNominalReferences(for: resolved)
                whereOtherDecls.append(resolved)

            case .newtypeDecl(_, let name, let underlying, let conf):
                let canon = try ctx.canonicalName(for: name)
                let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, activeTypeParams: enclosingTypeParamNames)
                whereOtherDecls.append(.newtypeDecl(visibility: .private, name: canon, underlyingType: resU, conformances: resConf))

            case .aliasDecl(_, let name, let target):
                let canon = try ctx.canonicalName(for: name)
                let resTarget = try resolveAliasTargetName(
                    target,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: innerScopes,
                    assocNames: enclosingAssocNames
                )
                canonicalAliasTargets[canon] = resTarget
                whereOtherDecls.append(.aliasDecl(visibility: .private, name: canon, target: resTarget))

            case .aliasTypeDecl(_, let name, let targetType):
                let canon = try ctx.canonicalName(for: name)
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                whereOtherDecls.append(.aliasTypeDecl(visibility: .private, name: canon, targetType: resTarget))

            case .genericAliasDecl(_, let name, let tp, let targetType):
                let canon = try ctx.canonicalName(for: name)
                let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, outerTypeParams: enclosingTypeParamNames)
                let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, activeTypeParams: gaParams, assocNames: enclosingAssocNames)
                whereOtherDecls.append(.genericAliasDecl(visibility: .private, name: canon, typeParams: resTp, targetType: resTarget))

            case .typespecDecl(_, let name, let isSealed, let tp, let permitted, let body):
                let canon = try ctx.canonicalName(for: name)
                let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, outerTypeParams: enclosingTypeParamNames)
                let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes) }
                let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: innerScopes, activeTypeParams: tsParams) }
                whereOtherDecls.append(.typespecDecl(visibility: .private, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

            case .comptimeBlock(let body):
                let rawBody = try resolveBlockStatements(
                    body,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: innerScopes,
                    activeTypeParams: enclosingTypeParamNames,
                    activeAssocNames: enclosingAssocNames,
                    strictness: enclosingStrictness,
                    allowedWarnings: declAllow
                )
                let resBody = stmtAllow.isEmpty
                    ? rawBody
                    : rawBody.map { .allowWarnings(AllowWarningsPayload(allowedWarnings: stmtAllow, stmt: $0)) }
                whereOtherDecls.append(.comptimeBlock(resBody))

            // Rejected in pass 1; listed explicitly to keep this switch exhaustive.
            case .varDecl, .moduleDecl, .moduleHeader, .strictnessDirective,
                 .documented, .allowWarnings, .assignment, .memberAssignment, .subscriptAssignment,
                 .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop,
                 .forEachPatternLoop, .breakStmt, .continueStmt, .returnStmt, .block,
                 .matchStmt, .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                break
            }
        }

        let sortedWhereConsts = try LilaModuleSystem.sortModuleConstants(
            whereConsts,
            funcReferencesByCanonical: funcReferencesByCanonical,
            nominalReferencesByCanonical: nominalReferencesByCanonical
        )
        return sortedWhereConsts + whereOtherDecls
    }

    private func resolveWhereLetDecl(
        name: String,
        rawType: LilaType?,
        value: LilaExpr,
        in ctx: WhereDeclResolutionContext
    ) throws -> ResolvedWhereConst {
        let canon = try ctx.canonicalName(for: name)
        let resType = try rawType.map {
            try resolveType($0, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: ctx.typeParamNames, assocNames: ctx.assocNames)
        }
        let resVal = try resolveExpr(value, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: ctx.typeParamNames)
        let wrappedVal: LilaExpr
        if case .comptimeExpr = resVal {
            wrappedVal = resVal
        } else {
            wrappedVal = .comptimeExpr(resVal)
        }
        return ResolvedWhereConst(
            canonicalName: canon,
            stmt: .letDecl(visibility: .private, name: canon, type: resType, value: wrappedVal)
        )
    }

    private func resolveWhereFuncDecl(
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        nestedWhere: [LilaStmt],
        allowedWarnings: LilaAllowedWarnings,
        in ctx: WhereDeclResolutionContext
    ) throws -> LilaStmt {
        let canon = try ctx.canonicalName(for: name)
        let (resTp, fnTypeParams) = try resolveTypeParams(typeParams, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, outerTypeParams: ctx.typeParamNames)
        let resParams = try resolveParams(params, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: fnTypeParams, assocNames: ctx.assocNames)
        let resRet = try resolveType(returnType, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: fnTypeParams, assocNames: ctx.assocNames)
        let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
        let fnLocals = Set(params.map(\.name)).union(fnComptimes)
        let resNestedWhere: [LilaStmt]
        let resBody: [LilaStmt]
        if !nestedWhere.isEmpty {
            let resolved = try resolveWhereModule(
                whereDecls: nestedWhere,
                wherePrefix: allocateWherePrefix(forEnclosing: canon),
                enclosingDisplayName: name,
                enclosingParamNames: Set(params.map(\.name)),
                enclosingComptimeNames: fnComptimes,
                enclosingTypeParamNames: fnTypeParams,
                enclosingAssocNames: ctx.assocNames,
                enclosingBody: body,
                outerScopes: ctx.innerScopes,
                in: ctx.moduleID,
                openScopeID: ctx.openScopeID,
                enclosingStrictness: ctx.strictness,
                enclosingAllowedWarnings: allowedWarnings
            )
            resNestedWhere = resolved.resolvedWhere
            resBody = resolved.resolvedBody
        } else {
            resNestedWhere = []
            var fnScopes = ctx.innerScopes
            fnScopes.append(LocalScope(valueLocals: fnLocals))
            resBody = try resolveBlockStatements(
                body,
                in: ctx.moduleID,
                openScopeID: ctx.openScopeID,
                localScopes: fnScopes,
                activeTypeParams: fnTypeParams,
                activeAssocNames: ctx.assocNames,
                strictness: ctx.strictness,
                allowedWarnings: allowedWarnings
            )
        }
        var refs = (vars: Set<String>(), calls: Set<String>())
        LilaModuleSystem.collectExprReferences(in: resBody, into: &refs)
        LilaModuleSystem.collectExprReferences(in: resNestedWhere, into: &refs)
        funcReferencesByCanonical[canon] = refs
        return .funcDecl(
            visibility: .private,
            annotations: annotations,
            isComptime: isComptime,
            name: canon,
            typeParams: resTp,
            params: resParams,
            returnType: resRet,
            isSingleExprBody: isSingleExprBody,
            body: resBody,
            whereDecls: resNestedWhere
        )
    }

    private func resolveWhereStructDecl(
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?,
        allowedWarnings: LilaAllowedWarnings,
        in ctx: WhereDeclResolutionContext
    ) throws -> LilaStmt {
        let canon = try ctx.canonicalName(for: name)
        let (resTp, stParams) = try resolveTypeParams(typeParams, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, outerTypeParams: ctx.typeParamNames)
        let resConf = try resolveConformances(conformances, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: stParams)
        let resFields = try fields.map {
            LilaStructField(
                name: $0.name,
                type: try resolveType($0.type, in: ctx.moduleID, openScopeID: ctx.openScopeID, localScopes: ctx.innerScopes, activeTypeParams: stParams, assocNames: ctx.assocNames)
            )
        }
        var deinitScopes = ctx.innerScopes
        deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
        let resDeinit = try deinitBody.map {
            try resolveBlockStatements(
                $0,
                in: ctx.moduleID,
                openScopeID: ctx.openScopeID,
                localScopes: deinitScopes,
                activeTypeParams: stParams,
                activeAssocNames: ctx.assocNames,
                strictness: ctx.strictness,
                allowedWarnings: allowedWarnings
            )
        }
        return .structDecl(
            visibility: .private,
            isLocal: isLocal,
            name: canon,
            typeParams: resTp,
            conformances: resConf,
            fields: resFields,
            deinitBody: resDeinit
        )
    }
}
