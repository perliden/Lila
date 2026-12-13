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
             .float32, .float64, .string, .bool, .void, .selfType, .constant, .reflectDescriptor, .inferred:
            return type

        case .buffer(let elem):
            return .buffer(try resolveType(elem, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveType(pointee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

        case .custom(let name):
            if activeTypeParams.contains(name) || assocNames.contains(name) {
                return type
            }
            if LilaType.builtInTypeNames.contains(name) || LilaType.builtInTypespecNames.contains(name) {
                return type
            }
            switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(name)
            case .declaration(let decl):
                return .custom(decl.canonicalName)
            case .localBinding, .unionVariants, .none:
                return type
            }

        case .generic(let name, let args):
            let resolvedArgs = try args.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            if name == "__Buffer" {
                return .generic(name: name, args: resolvedArgs)
            }
            if name.contains(".") {
                let parts = name.split(separator: ".").map(String.init)
                let resolvedName = try LilaModuleSystem.resolveDottedDeclName(parts, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, asType: true, ignoreValueLocals: true, tree: tree, openTracker: openTracker)
                return .generic(name: resolvedName, args: resolvedArgs)
            }
            if activeTypeParams.contains(name) || assocNames.contains(name) {
                return .generic(name: name, args: resolvedArgs)
            }
            switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(name)
            case .declaration(let decl):
                return .generic(name: decl.canonicalName, args: resolvedArgs)
            case .localBinding, .unionVariants, .none:
                return .generic(name: name, args: resolvedArgs)
            }

        case .associated(let base, let member):
            if let chain = LilaModuleSystem.extractDottedCustomChain(type) {
                if let first = chain.first,
                   !activeTypeParams.contains(first),
                   !assocNames.contains(first),
                   first != "Self" {
                    if case .module(let startMod) = try LilaModuleSystem.lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                }
            }
            let resolvedBase = try resolveType(base, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            return .associated(base: resolvedBase, member: member)

        case .function(let params, let ret, let effects, let isPure):
            return .function(
                params: try params.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                effects: effects,
                isPure: isPure
            )

        case .invocation(let ret, let effects, let isPure):
            return .invocation(
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                effects: effects,
                isPure: isPure
            )

        case .threadHandle(let ret):
            return .threadHandle(
                returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            )

        case .localComposite(let inner):
            return .localComposite(try resolveType(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))
        }
    }

    func resolveNamedTypeOrTypespec(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope]
    ) throws -> String {
        if name.contains(".") {
            return try LilaModuleSystem.resolveDottedDeclName(
                name.split(separator: ".").map(String.init),
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                asType: true,
                ignoreValueLocals: true,
                tree: tree,
                openTracker: openTracker
            )
        }
        switch try LilaModuleSystem.lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
        case .module:
            throw LilaCompileError.moduleUsedAsType(name)
        case .declaration(let decl):
            return decl.canonicalName
        case .localBinding, .unionVariants, .none:
            return name
        }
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
        try params.map { p in
            let resT: LilaType = (preserveInferred && p.type == .inferred)
                ? .inferred
                : try resolveType(p.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            return LilaParam(name: p.name, type: resT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
        }
    }

    func resolveTypeParams(
        _ typeParams: [LilaTypeParam],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        outerTypeParams: Set<String>
    ) throws -> ([LilaTypeParam], Set<String>) {
        var innerTypeParams = outerTypeParams
        for tp in typeParams {
            innerTypeParams.insert(tp.name)
        }
        let resolved = try typeParams.map { tp -> LilaTypeParam in
            switch tp.kind {
            case .type:
                let resC = try tp.constraint.map {
                    try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams)
                }
                return LilaTypeParam(name: tp.name, constraint: resC, kind: .type, allowsLocal: tp.allowsLocal)
            case .comptimeValue(let declared):
                let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: [])
                return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
            case .comptimeFunction(let declared):
                let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: [])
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
        activeTypeParams: Set<String>
    ) throws -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            let resolvedName = try resolveNamedTypeOrTypespec(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
            let resolvedArgs = try args.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
            }
            return .named(name: resolvedName, typeArgs: resolvedArgs)

        case .behavioral(let members):
            var assocNames = Set<String>()
            for m in members {
                if case .associatedType(let aName, _) = m { assocNames.insert(aName) }
            }
            let resolvedMembers: [LilaTypespecMember] = try members.map { m in
                switch m {
                case .associatedType(let aName, let c):
                    return .associatedType(
                        name: aName,
                        constraint: try c.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) }
                    )
                case .field(let isMut, let fName, let fType):
                    return .field(
                        isMutable: isMut,
                        name: fName,
                        type: try resolveType(fType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                    )
                case .method(let ann, let isMut, let mName, let params, let ret):
                    let resP = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                    let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                    return .method(annotations: ann, isMutating: isMut, name: mName, params: resP, returnType: resR)
                case .operatorReq(let ann, let op, let params, let ret):
                    let resP = try resolveParams(params, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                    let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                    return .operatorReq(annotations: ann, op: op, params: resP, returnType: resR)
                }
            }
            return .behavioral(members: resolvedMembers)

        case .intersection(let l, let r):
            return .intersection(
                try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            )

        case .union(let l, let r):
            return .union(
                try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
            )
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
        localScopes: [LocalScope]
    ) throws -> String {
        if target.contains(".") {
            return try LilaModuleSystem.resolveDottedDeclName(
                target.split(separator: ".").map(String.init),
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                asType: false,
                ignoreValueLocals: true,
                tree: tree,
                openTracker: openTracker
            )
        }
        switch try LilaModuleSystem.lookupUnqualified(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
        case .module:
            throw LilaCompileError.moduleUsedAsType(target)
        case .declaration(let decl):
            return decl.canonicalName
        case .localBinding, .unionVariants, .none:
            return target
        }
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
            let resolvedArgs = try args.map {
                try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
            }
            if baseName == "__Buffer" {
                return .generic(name: baseName, args: resolvedArgs)
            }
            if baseName.contains(".") {
                let parts = baseName.split(separator: ".").map(String.init)
                let resolvedBase = try LilaModuleSystem.resolveDottedDeclName(
                    parts,
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    asType: false,
                    ignoreValueLocals: false,
                    tree: tree,
                    openTracker: openTracker
                )
                return .generic(name: resolvedBase, args: resolvedArgs)
            }
            if activeTypeParams.contains(baseName) || assocNames.contains(baseName) {
                return .generic(name: baseName, args: resolvedArgs)
            }
            switch try LilaModuleSystem.lookupUnqualified(baseName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: false, tree: tree, openTracker: openTracker) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(baseName)
            case .declaration(let decl):
                return .generic(name: decl.canonicalName, args: resolvedArgs)
            case .localBinding, .unionVariants, .none:
                return .generic(name: baseName, args: resolvedArgs)
            }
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
