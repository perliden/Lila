// ModuleResolver.swift
//
// Pass 2 of module compilation: canonical name resolution, AST lowering,
// reachability pruning, and module-level constant topological sorting.

import Foundation

extension LilaModuleSystem {
    // MARK: - Pass 2: Resolution, Lowering & Constant Topological Sort

    public static func resolveAndFlatten(
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool = false,
        onlyNewEntryItemsFrom entryStartIndex: Int? = nil,
        newSubmoduleStartID: Int? = nil
    ) throws -> ResolvedProgram {
        var moduleConstStmts: [(canonicalName: String, isStdlib: Bool, stmt: LilaStmt)] = []
        var entryGlobalStmts: [LilaStmt] = []
        var otherDeclStmts: [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)] = []
        var canonicalAliasTargets: [String: String] = [:]
        var stdlibCanonicalNames: Set<String> = []
        var funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)] = [:]
        var warnings: [LilaCompileWarning] = (entryStartIndex == nil) ? tree.buildWarnings : []
        var usedWherePrefixes: Set<String> = []
        var hasUserItems = false
        var declStrictness: [String: LilaStrictnessLevel] = [:]
        let entryStrictness: LilaStrictnessLevel = tree.entryOpenScopeID.map { tree.openScopes[$0].strictness } ?? .easy
        let openTracker = OpenUsageTracker()

        for scope in tree.openScopes {
            if let minSub = newSubmoduleStartID {
                if tree.nodes[scope.moduleID].isEntry || scope.moduleID < minSub {
                    continue
                }
            }
            let skipInteractiveEntry = isInteractiveRoot && tree.nodes[scope.moduleID].isEntry
            openTracker.registerModuleScope(scope, isInteractiveEntry: skipInteractiveEntry)
        }

        func checkMissingDoc(
            kind: String,
            name: String,
            hasDoc: Bool,
            strictness: LilaStrictnessLevel
        ) throws {
            guard !hasDoc else { return }
            switch strictness {
            case .easy:
                break
            case .moderate:
                warnings.append(LilaCompileWarning(message: "[missingDocumentation] public \(kind) '\(name)' is missing documentation"))
            case .laborious:
                throw LilaCompileError.strictnessMissingDocumentation(kind: kind, name: name)
            }
        }

        func applyOpenToLocalScope(
            isPublic: Bool,
            path: [String],
            kind: LilaOpenKind,
            in moduleID: ModuleID,
            viewerFileID: FileID?,
            strictness: LilaStrictnessLevel,
            into localScope: inout LocalScope
        ) throws {
            if isPublic {
                throw LilaCompileError.publicOpenNotAllowedInScope
            }
            let targetID = try resolveOpenPath(path, from: moduleID, viewerFileID: viewerFileID, in: tree)
            let tagIDs = openTracker.registerDirective(path: path, kind: kind, strictness: strictness)
            try applyResolvedOpen(
                targetID: targetID,
                kind: kind,
                tags: tagIDs,
                viewerModule: moduleID,
                viewerFileID: viewerFileID,
                into: &localScope.bindings,
                in: tree
            )
        }

        func allocateWherePrefix(forEnclosing canonicalName: String) -> String {
            let direct = "\(canonicalName).where"
            if usedWherePrefixes.insert(direct).inserted {
                return direct
            }
            var idx = 2
            while true {
                let candidate = "\(canonicalName)#\(idx).where"
                if usedWherePrefixes.insert(candidate).inserted {
                    return candidate
                }
                idx += 1
            }
        }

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
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                    let resolvedName = try resolveDottedDeclName(parts, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, asType: true, ignoreValueLocals: true, tree: tree, openTracker: openTracker)
                    return .generic(name: resolvedName, args: resolvedArgs)
                }
                if activeTypeParams.contains(name) || assocNames.contains(name) {
                    return .generic(name: name, args: resolvedArgs)
                }
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                case .module:
                    throw LilaCompileError.moduleUsedAsType(name)
                case .declaration(let decl):
                    return .generic(name: decl.canonicalName, args: resolvedArgs)
                case .localBinding, .unionVariants, .none:
                    return .generic(name: name, args: resolvedArgs)
                }

            case .associated(let base, let member):
                if let chain = extractDottedCustomChain(type) {
                    if let first = chain.first,
                       !activeTypeParams.contains(first),
                       !assocNames.contains(first),
                       first != "Self" {
                        if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                            let (decl, remaining) = try walkModulePathToDecl(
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
                return try resolveDottedDeclName(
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
            switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
            guard case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) else {
                return nil
            }
            let (decl, remaining) = try walkModulePathToDecl(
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
                    return LilaTypeParam(name: tp.name, constraint: resC, kind: .type)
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
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                    resolvedName = try resolveDottedDeclName(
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
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                if let chain = extractDottedExprChain(expr),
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
                if let prefixChain = extractDottedExprChain(target),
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
                if case .declaration(let decl) = try lookupUnqualified("Array", in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker),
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
                if case .unionVariants = try? lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                    if case .unionVariants = try? lookupUnqualified(variantName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                case .funcDecl(_, _, _, let name, _, _, _, _, _):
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
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree, openTracker: openTracker) {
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
                    if let prefixChain = extractDottedExprChain(target),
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

                case .ifElse(let cond, let thenB, let elseB):
                    let resCond = try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resThen = try resolveBlockStatements(thenB, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    let resElse = try elseB.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    }
                    out.append(.ifElse(cond: resCond, thenBranch: resThen, elseBranch: resElse))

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
                        return LilaMatchArm(pattern: resPat, guardExpr: resGuard, body: resBody, visibleModuleNames: [])
                    }
                    out.append(.matchStmt(subject: resSub, arms: resArms))

                case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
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
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere))
                    } else {
                        var fnScopes = scopes
                        fnScopes.append(LocalScope(valueLocals: fnLocals))
                        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: strictness)
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: []))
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
                        } else if case .funcDecl(_, _, _, let wName, _, _, _, _, _) = wd.unwrappingDoc.stmt {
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

        func resolveAliasTargetName(_ target: String, in moduleID: ModuleID, openScopeID: OpenScopeID?, localScopes: [LocalScope]) throws -> String {
            if target.contains(".") {
                return try resolveDottedDeclName(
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
            switch try lookupUnqualified(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                    let resolvedBase = try resolveDottedDeclName(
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
                switch try lookupUnqualified(baseName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: false, tree: tree, openTracker: openTracker) {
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

        func resolvePermittedTypeName(_ name: String, in moduleID: ModuleID, openScopeID: OpenScopeID?, localScopes: [LocalScope]) throws -> String {
            try resolveNamedTypeOrTypespec(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes)
        }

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
                let resParams = try resolveParams(m.params, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
                let resRet = try resolveType(m.returnType, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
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
                    return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere, docComment: m.docComment)
                }
                var mScopes = baseScopes
                mScopes.append(LocalScope(valueLocals: Set(m.params.map(\.name))))
                let resBody = try resolveBlockStatements(m.body, in: moduleID, openScopeID: openScopeID, localScopes: mScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody, docComment: m.docComment)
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
                    return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere, docComment: op.docComment)
                }
                var opScopes = baseScopes
                opScopes.append(LocalScope(valueLocals: Set(op.params.map(\.name))))
                let resBody = try resolveBlockStatements(op.body, in: moduleID, openScopeID: openScopeID, localScopes: opScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody, docComment: op.docComment)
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
                case .funcDecl(_, _, let isCt, let name, _, _, _, _, _):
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
                try checkLocalBindingDoesNotShadowVisibleModule(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree)
                if let outerLookup = try? lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree) {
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

                case .funcDecl(_, let ann, let isCt, let name, let tp, let params, let ret, let body, let nestedWhere):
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
                    collectExprReferences(in: resBody, into: &refs)
                    collectExprReferences(in: resNestedWhere, into: &refs)
                    whereFuncRefs[canon] = refs
                    funcReferencesByCanonical[canon] = refs
                    whereOtherDecls.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resNestedWhere))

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

            let sortedWhereConsts = try sortModuleConstants(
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

        func canonicalName(for simpleName: String, visibility: LilaVisibility, fileID: FileID?, in moduleID: ModuleID) -> String {
            tree.nodes[moduleID].canonicalMemberName(simpleName, visibility: visibility, fileID: fileID)
        }

        func recordDeclCanon(_ canon: String, isStdlib: Bool) {
            if isStdlib {
                stdlibCanonicalNames.insert(canon)
            } else {
                hasUserItems = true
            }
        }

        func resolveModule(_ moduleID: ModuleID, startItemIndex: Int = 0) throws {
            let node = tree.nodes[moduleID]
            let modIsStdlib = node.isStdlib
            if startItemIndex == 0 && node.hasInlineDeclaration && node.visibility == .public {
                try checkMissingDoc(
                    kind: "module",
                    name: node.canonicalPrefix,
                    hasDoc: node.hasDocComment,
                    strictness: node.strictness ?? .easy
                )
            }
            for item in node.childDeclOrder.dropFirst(startItemIndex) {
                switch item {
                case .submodule(let childID):
                    try resolveModule(childID)

                case .statement(let stmt, let stmtOpenScopeID):
                    let stmtFileID = tree.openScopes[stmtOpenScopeID].fileID
                    let stmtStrictness = tree.openScopes[stmtOpenScopeID].strictness
                    func checkPublicDeclDoc(_ name: String, vis: LilaVisibility, kind: String, canon: String) throws {
                        guard !node.isEntry, vis == .public else { return }
                        let hasDoc = node.declarations[name]?.hasDocComment ?? false
                        try checkMissingDoc(kind: kind, name: canon, hasDoc: hasDoc, strictness: stmtStrictness)
                    }
                    switch stmt {
                    case .letDecl(let vis, let name, let rawType, let val):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "constant", canon: canon)
                        let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
                        let resVal = try resolveExpr(val, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        if node.isEntry {
                            entryGlobalStmts.append(.letDecl(visibility: vis, name: canon, type: resType, value: resVal))
                        } else {
                            let wrappedVal: LilaExpr
                            if case .comptimeExpr = resVal {
                                wrappedVal = resVal
                            } else {
                                wrappedVal = .comptimeExpr(resVal)
                            }
                            moduleConstStmts.append((canon, modIsStdlib, .letDecl(visibility: vis, name: canon, type: resType, value: wrappedVal)))
                        }

                    case .varDecl(let name, let rawType, let val):
                        let canon = canonicalName(for: name, visibility: .private, fileID: stmtFileID, in: moduleID)
                        hasUserItems = true
                        declStrictness[canon] = stmtStrictness
                        let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
                        let resVal = try resolveExpr(val, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        entryGlobalStmts.append(.varDecl(name: canon, type: resType, value: resVal))

                    case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "function", canon: canon)
                        let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resParams = try resolveParams(params, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: [])
                        let resRet = try resolveType(ret, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: [])
                        let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                        let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                        let resWhere: [LilaStmt]
                        let resBody: [LilaStmt]
                        if !whereDecls.isEmpty {
                            (resWhere, resBody) = try resolveWhereModule(
                                whereDecls: whereDecls,
                                wherePrefix: allocateWherePrefix(forEnclosing: canon),
                                enclosingDisplayName: name,
                                enclosingParamNames: Set(params.map(\.name)),
                                enclosingComptimeNames: fnComptimes,
                                enclosingTypeParamNames: fnTypeParams,
                                enclosingAssocNames: [],
                                enclosingBody: body,
                                outerScopes: [],
                                in: moduleID,
                                openScopeID: stmtOpenScopeID,
                                enclosingStrictness: stmtStrictness
                            )
                        } else {
                            resWhere = []
                            let fnScopes = [LocalScope(valueLocals: fnLocals)]
                            resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: stmtStrictness)
                        }
                        var refs = (vars: Set<String>(), calls: Set<String>())
                        collectExprReferences(in: resBody, into: &refs)
                        collectExprReferences(in: resWhere, into: &refs)
                        funcReferencesByCanonical[canon] = refs
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere)))

                    case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "struct", canon: canon)
                        let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams)
                        let resFields = try fields.map {
                            LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams, assocNames: []))
                        }
                        let deinitScopes = [LocalScope(valueLocals: Set(resFields.map(\.name)))]
                        let resDeinit = try deinitBody.map {
                            try resolveBlockStatements($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: stmtStrictness)
                        }
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .structDecl(visibility: vis, isLocal: isLocal, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit)))

                    case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "union", canon: canon)
                        if !node.isEntry && vis == .public {
                            for method in methods where method.visibility == .public {
                                try checkMissingDoc(kind: "method", name: "\(canon).\(method.name)", hasDoc: isNonEmptyLilaDocComment(method.docComment), strictness: stmtStrictness)
                            }
                            for op in ops where op.visibility == .public {
                                try checkMissingDoc(kind: "operator", name: "\(canon).operator \(op.op.rawValue)", hasDoc: isNonEmptyLilaDocComment(op.docComment), strictness: stmtStrictness)
                            }
                        }
                        let resolvedUnion = try resolveUnionDeclBody(
                            visibility: vis,
                            annotations: ann,
                            canonicalName: canon,
                            typeParams: tp,
                            conformances: conf,
                            variants: variants,
                            associatedTypes: assoc,
                            methods: methods,
                            operators: ops,
                            in: moduleID,
                            openScopeID: stmtOpenScopeID,
                            localScopes: [],
                            outerTypeParams: [],
                            strictness: stmtStrictness
                        )
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, resolvedUnion))

                    case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "object", canon: canon)
                        if !node.isEntry && vis == .public {
                            for field in fields where field.visibility == .public {
                                try checkMissingDoc(kind: "field", name: "\(canon).\(field.name)", hasDoc: isNonEmptyLilaDocComment(field.docComment), strictness: stmtStrictness)
                            }
                            if let initDecl, initDecl.visibility == .public {
                                try checkMissingDoc(kind: "initializer", name: "\(canon).init", hasDoc: isNonEmptyLilaDocComment(initDecl.docComment), strictness: stmtStrictness)
                            }
                            for method in methods where method.visibility == .public {
                                try checkMissingDoc(kind: "method", name: "\(canon).\(method.name)", hasDoc: isNonEmptyLilaDocComment(method.docComment), strictness: stmtStrictness)
                            }
                            for op in ops where op.visibility == .public {
                                try checkMissingDoc(kind: "operator", name: "\(canon).operator \(op.op.rawValue)", hasDoc: isNonEmptyLilaDocComment(op.docComment), strictness: stmtStrictness)
                            }
                        }
                        let resolvedObj = try resolveObjectDeclBody(
                            visibility: vis, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, canonicalName: canon,
                            displayName: name,
                            typeParams: tp, conformances: conf, associatedTypes: assoc,
                            fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                            methods: methods, operators: ops, whereDecls: whereDecls,
                            in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [],
                            strictness: stmtStrictness
                        )
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, resolvedObj))

                    case .newtypeDecl(let vis, let name, let underlying, let conf):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "newtype", canon: canon)
                        let resU = try resolveType(underlying, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                        let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .newtypeDecl(visibility: vis, name: canon, underlyingType: resU, conformances: resConf)))

                    case .aliasDecl(let vis, let name, let target):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                        let resTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [])
                        canonicalAliasTargets[canon] = resTarget
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .aliasDecl(visibility: vis, name: canon, target: resTarget)))

                    case .aliasTypeDecl(let vis, let name, let targetType):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                        let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .aliasTypeDecl(visibility: vis, name: canon, targetType: resTarget)))

                    case .genericAliasDecl(let vis, let name, let tp, let targetType):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                        let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: gaParams, assocNames: [])
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .genericAliasDecl(visibility: vis, name: canon, typeParams: resTp, targetType: resTarget)))

                    case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "typespec", canon: canon)
                        let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: []) }
                        let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: tsParams) }
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .typespecDecl(visibility: vis, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody)))

                    case .comptimeBlock(let body):
                        if !modIsStdlib { hasUserItems = true }
                        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], strictness: stmtStrictness)
                        otherDeclStmts.append((nil, modIsStdlib, moduleID, stmtStrictness, .comptimeBlock(resBody)))

                    default:
                        if isInteractiveRoot && node.isEntry {
                            hasUserItems = true
                            let resolved = try resolveBlockStatements([stmt], in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], strictness: stmtStrictness)
                            for s in resolved {
                                otherDeclStmts.append((nil, false, moduleID, stmtStrictness, s))
                            }
                        }
                    }
                }
            }
        }

        if let entryStartIndex {
            _ = newSubmoduleStartID
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID, startItemIndex: entryStartIndex)
            }
        } else {
            // Resolve all top-level named modules in deterministic order, then the entry module.
            for topName in tree.nodes[tree.rootID].childModules.keys.sorted() {
                if let topID = tree.nodes[tree.rootID].childModules[topName] {
                    try resolveModule(topID)
                }
            }
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID)
            }
        }

        for entry in openTracker.entries where !entry.isUsed {
            switch entry.strictness {
            case .easy:
                break
            case .moderate:
                warnings.append(LilaCompileWarning(message: "[unusedOpen] unused '\(entry.description)'"))
            case .laborious:
                throw LilaCompileError.strictnessUnusedOpen(description: entry.description)
            }
        }

        // Prune unreachable stdlib declarations when compiling a user program (not standalone stdlib check or REPL).
        var finalConstStmts = moduleConstStmts.map { ($0.canonicalName, $0.stmt) }
        var finalOtherEntries = otherDeclStmts

        if !isInteractiveRoot && entryStartIndex == nil && hasUserItems {
            var stdlibDeclMap: [String: (moduleID: ModuleID, stmt: LilaStmt)] = [:]
            for item in moduleConstStmts where item.isStdlib {
                stdlibDeclMap[item.canonicalName] = (tree.declVisibilityMap[item.canonicalName]?.ownerModule ?? 0, item.stmt)
            }
            for item in otherDeclStmts where item.isStdlib {
                if let canon = item.canonicalName {
                    stdlibDeclMap[canon] = (item.moduleID, item.stmt)
                }
            }

            var reachableNames = Set<String>()
            var reachableModules = Set<ModuleID>()
            var worklist: [LilaStmt] = entryGlobalStmts
            for item in moduleConstStmts where !item.isStdlib {
                worklist.append(item.stmt)
            }
            for item in otherDeclStmts where !item.isStdlib {
                worklist.append(item.stmt)
            }

            var cursor = 0
            while cursor < worklist.count {
                let current = worklist[cursor]
                cursor += 1
                var refs = Set<String>()
                collectCanonicalRefs(in: current, into: &refs)
                for name in refs {
                    if reachableNames.insert(name).inserted {
                        if let found = stdlibDeclMap[name] {
                            reachableModules.insert(found.moduleID)
                            worklist.append(found.stmt)
                        }
                    }
                }
            }

            finalConstStmts = moduleConstStmts.compactMap { item in
                if !item.isStdlib || reachableNames.contains(item.canonicalName) {
                    return (item.canonicalName, item.stmt)
                }
                return nil
            }
            finalOtherEntries = otherDeclStmts.filter { item in
                if !item.isStdlib {
                    return true
                }
                if let canon = item.canonicalName {
                    return reachableNames.contains(canon)
                }
                return reachableModules.contains(item.moduleID)
            }
        }

        var finalOtherStmts: [LilaStmt] = []
        var comptimeBlockStrictness: [Int: LilaStrictnessLevel] = [:]
        finalOtherStmts.reserveCapacity(finalOtherEntries.count)
        for (idx, item) in finalOtherEntries.enumerated() {
            finalOtherStmts.append(item.stmt)
            if case .comptimeBlock = item.stmt {
                comptimeBlockStrictness[idx] = item.strictness
            }
        }

        // Topologically sort module-level `let` constants and detect cycles.
        let sortedModuleConsts = try sortModuleConstants(
            finalConstStmts,
            funcReferencesByCanonical: funcReferencesByCanonical
        )

        return ResolvedProgram(
            moduleConstStmts: sortedModuleConsts,
            entryGlobalStmts: entryGlobalStmts,
            otherDeclStmts: finalOtherStmts,
            moduleTree: tree,
            canonicalAliasTargets: canonicalAliasTargets,
            stdlibCanonicalNames: stdlibCanonicalNames,
            warnings: warnings,
            declStrictness: declStrictness,
            entryStrictness: entryStrictness,
            comptimeBlockStrictness: comptimeBlockStrictness
        )
    }

    // MARK: - Qualified Path Helpers

    static func extractDottedCustomChain(_ type: LilaType) -> [String]? {
        switch type {
        case .custom(let n):
            return [n]
        case .associated(let base, let member):
            guard let prefix = extractDottedCustomChain(base) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    static func extractDottedExprChain(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .variable(let n):
            return [n]
        case .memberAccess(let target, let member):
            guard let prefix = extractDottedExprChain(target) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    static func walkModulePathToDecl(
        _ segments: [String],
        startModule: ModuleID,
        fullPath: String,
        viewerModule: ModuleID,
        viewerFileID: FileID? = nil,
        asType: Bool,
        tree: LilaModuleTree
    ) throws -> (decl: ModuleDeclEntry, remaining: [String]) {
        var curMod = startModule
        for idx in 0..<segments.count {
            let seg = segments[idx]
            let node = tree.nodes[curMod]
            if let childID = node.lookupChildModule(seg, viewerFileID: viewerFileID) {
                guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule("\(node.canonicalPrefix).\(seg)")
                }
                if idx == segments.count - 1 {
                    if asType {
                        throw LilaCompileError.moduleUsedAsType(fullPath)
                    } else {
                        throw LilaCompileError.moduleUsedAsValue(fullPath)
                    }
                }
                curMod = childID
            } else if let decl = node.lookupDecl(seg, viewerFileID: viewerFileID) {
                guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                }
                return (decl, Array(segments[(idx + 1)...]))
            } else {
                if asType {
                    throw LilaCompileError.undefinedType(fullPath)
                } else {
                    throw LilaCompileError.undefinedMember(type: node.canonicalPrefix, member: seg)
                }
            }
        }
        if asType {
            throw LilaCompileError.moduleUsedAsType(fullPath)
        } else {
            throw LilaCompileError.moduleUsedAsValue(fullPath)
        }
    }

    static func resolveDottedDeclName(
        _ parts: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        asType: Bool,
        ignoreValueLocals: Bool,
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker? = nil
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        let fullPath = parts.joined(separator: ".")
        let makeUndefined: () -> LilaCompileError = {
            asType ? .undefinedType(fullPath) : .undefinedFunction(fullPath)
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: ignoreValueLocals, tree: tree, openTracker: openTracker) else {
            throw makeUndefined()
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: fullPath,
            viewerModule: moduleID,
            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
            asType: asType,
            tree: tree
        )
        guard remaining.isEmpty else {
            throw makeUndefined()
        }
        return decl.canonicalName
    }

    // MARK: - Reachability Pruning Helpers

    static func collectCanonicalRefs(in type: LilaType, into refs: inout Set<String>) {
        switch type {
        case .custom(let n):
            refs.insert(n)
        case .generic(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .pointer(_, let p):
            collectCanonicalRefs(in: p, into: &refs)
        case .buffer(let e):
            collectCanonicalRefs(in: e, into: &refs)
        case .associated(let b, _):
            collectCanonicalRefs(in: b, into: &refs)
        case .function(let ps, let r, _, _):
            for p in ps { collectCanonicalRefs(in: p, into: &refs) }
            collectCanonicalRefs(in: r, into: &refs)
        case .invocation(let r, _, _), .threadHandle(let r):
            collectCanonicalRefs(in: r, into: &refs)
        case .localComposite(let inner):
            collectCanonicalRefs(in: inner, into: &refs)
        default:
            break
        }
    }

    static func collectCanonicalRefs(in ts: LilaTypespecExpr, into refs: inout Set<String>) {
        switch ts {
        case .named(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .behavioral(let members):
            for m in members {
                switch m {
                case .associatedType(_, let c):
                    if let c { collectCanonicalRefs(in: c, into: &refs) }
                case .field(_, _, let t):
                    collectCanonicalRefs(in: t, into: &refs)
                case .method(_, _, _, let ps, let r), .operatorReq(_, _, let ps, let r):
                    for p in ps { collectCanonicalRefs(in: p.type, into: &refs) }
                    collectCanonicalRefs(in: r, into: &refs)
                }
            }
        case .intersection(let l, let r), .union(let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        }
    }

    static func collectCanonicalRefs(in pattern: LilaPattern, into refs: inout Set<String>) {
        switch pattern {
        case .variant(let tn, _, let subs):
            if let tn { refs.insert(tn) }
            for s in subs { collectCanonicalRefs(in: s, into: &refs) }
        default:
            break
        }
    }

    static func collectCanonicalRefs(in expr: LilaExpr, into refs: inout Set<String>) {
        switch expr {
        case .variable(let n), .functionRef(let n):
            refs.insert(n)
        case .call(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .genericCall(let n, let tArgs, let args):
            refs.insert(n)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .qualifiedVariant(let tn, let tArgs, _, let args):
            refs.insert(tn)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .variantCandidates(let us, _, let args):
            for u in us { refs.insert(u) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .constructUnion(let t, _, let args):
            refs.insert(t)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .constructObjectDirect(let t, let fields):
            refs.insert(t)
            for f in fields { collectCanonicalRefs(in: f.expr, into: &refs) }
        case .numericConvert(let t, let e):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .unary(_, let e), .comptimeExpr(let e), .compileError(let e),
             .take(let e), .mutBorrow(let e), .allocPointer(_, let e), .convertPointer(_, let e),
             .invocation(let e), .tryExpr(let e, _):
            collectCanonicalRefs(in: e, into: &refs)
        case .optionalTake(let target, let unionType):
            collectCanonicalRefs(in: target, into: &refs)
            collectCanonicalRefs(in: unionType, into: &refs)
        case .binary(_, let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        case .memberAccess(let t, _):
            collectCanonicalRefs(in: t, into: &refs)
        case .methodCall(let t, _, let args):
            collectCanonicalRefs(in: t, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectCanonicalRefs(in: c, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems):
            refs.insert(LilaStdlibNames.array)
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .constructBuffer(let elems, _):
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
        case .rangeExpr(let s, let e, let isInclusive):
            refs.insert(isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range)
            collectCanonicalRefs(in: s, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            refs.insert(LilaStdlibNames.slice)
            collectCanonicalRefs(in: t, into: &refs)
            if let s { collectCanonicalRefs(in: s, into: &refs) }
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .intrinsicCall(_, let tArgs, let args):
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .reflectCall(_, let targetType, let args):
            refs.insert(LilaStdlibNames.array)
            if let targetType { collectCanonicalRefs(in: targetType, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.insert(fnName)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .closureExpr(_, _, let params, let ret, _, let body):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .loweredClosure(_, _, let captures, let params, let ret, let body):
            for c in captures {
                collectCanonicalRefs(in: c.type, into: &refs)
                collectCanonicalRefs(in: c.initExpr, into: &refs)
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .matchExpr(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.statements { collectCanonicalRefs(in: s, into: &refs) }
                if let v = arm.valueExpr { collectCanonicalRefs(in: v, into: &refs) }
            }
        default:
            break
        }
    }

    static func collectCanonicalRefs(in stmt: LilaStmt, into refs: inout Set<String>) {
        switch stmt {
        case .letDecl(_, _, let t, let v), .varDecl(_, let t, let v):
            if let t { collectCanonicalRefs(in: t, into: &refs) }
            collectCanonicalRefs(in: v, into: &refs)
        case .assignment(_, let v):
            collectCanonicalRefs(in: v, into: &refs)
        case .memberAssignment(let t, _, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .subscriptAssignment(let t, let i, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .ifElse(let c, let t, let e):
            collectCanonicalRefs(in: c, into: &refs)
            for s in t { collectCanonicalRefs(in: s, into: &refs) }
            if let e { for s in e { collectCanonicalRefs(in: s, into: &refs) } }
        case .whileLoop(let c, let b):
            collectCanonicalRefs(in: c, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forLoop(_, let st, let en, let b), .forRangeLoop(_, let st, let en, _, let b):
            collectCanonicalRefs(in: st, into: &refs)
            collectCanonicalRefs(in: en, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forEachLoop(_, _, let coll, let b):
            collectCanonicalRefs(in: coll, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .returnStmt(let e):
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .matchStmt(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.body { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .funcDecl(_, _, _, _, let tp, let params, let ret, let body, let whereDecls):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .structDecl(_, _, _, let tp, let conf, let fields, let deinitBody):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for f in fields { collectCanonicalRefs(in: f.type, into: &refs) }
            if let deinitBody { for s in deinitBody { collectCanonicalRefs(in: s, into: &refs) } }
        case .unionDecl(_, _, _, let tp, let conf, let variants, let assoc, let methods, let ops):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for v in variants {
                for f in v.fields { collectCanonicalRefs(in: f.type, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .objectDecl(_, _, _, _, _, _, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for f in fields {
                collectCanonicalRefs(in: f.type, into: &refs)
                if let d = f.defaultValue { collectCanonicalRefs(in: d, into: &refs) }
            }
            if let initDecl {
                for p in initDecl.params { collectCanonicalRefs(in: p.type, into: &refs) }
                for s in initDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in initDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            if let deinitDecl {
                for s in deinitDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in deinitDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .newtypeDecl(_, _, let u, let conf):
            collectCanonicalRefs(in: u, into: &refs)
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
        case .aliasDecl(_, _, let target):
            refs.insert(target)
        case .aliasTypeDecl(_, _, let targetType):
            collectCanonicalRefs(in: targetType, into: &refs)
        case .genericAliasDecl(_, _, let tp, let targetType):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            collectCanonicalRefs(in: targetType, into: &refs)
        case .typespecDecl(_, _, _, let tp, let permitted, let body):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            if let permitted { for p in permitted { refs.insert(p) } }
            if let body { collectCanonicalRefs(in: body, into: &refs) }
        case .comptimeBlock(let body), .block(let body):
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .closureDecl(_, _, _, let params, let ret, _, let body, let whereDecls):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .stmtWithWhere(let innerStmt, let whereDecls):
            collectCanonicalRefs(in: innerStmt, into: &refs)
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .expr(let e):
            collectCanonicalRefs(in: e, into: &refs)
        default:
            break
        }
    }

    // MARK: - Module Constant Dependency Graph & Topological Sort

    static func collectExprReferences(
        in stmts: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        for stmt in stmts {
            switch stmt {
            case .letDecl(_, _, _, let val), .varDecl(_, _, let val), .assignment(_, let val):
                collectExprReferences(val, into: &refs)
            case .memberAssignment(let t, _, let v):
                collectExprReferences(t, into: &refs)
                collectExprReferences(v, into: &refs)
            case .subscriptAssignment(let t, let i, let v):
                collectExprReferences(t, into: &refs)
                collectExprReferences(i, into: &refs)
                collectExprReferences(v, into: &refs)
            case .ifElse(let cond, let thenB, let elseB):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: thenB, into: &refs)
                if let elseB { collectExprReferences(in: elseB, into: &refs) }
            case .whileLoop(let cond, let body):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forLoop(_, let s, let e, let body), .forRangeLoop(_, let s, let e, _, let body):
                collectExprReferences(s, into: &refs)
                collectExprReferences(e, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forEachLoop(_, _, let c, let body):
                collectExprReferences(c, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .returnStmt(let expr):
                if let expr { collectExprReferences(expr, into: &refs) }
            case .matchStmt(let sub, let arms):
                collectExprReferences(sub, into: &refs)
                for arm in arms {
                    if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                    collectExprReferences(in: arm.body, into: &refs)
                }
            case .funcDecl(_, _, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .comptimeBlock(let body), .block(let body):
                collectExprReferences(in: body, into: &refs)
            case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .stmtWithWhere(let innerStmt, let whereDecls):
                collectExprReferences(in: [innerStmt], into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .expr(let e):
                collectExprReferences(e, into: &refs)
            default:
                break
            }
        }
    }

    static func collectExprReferences(
        _ expr: LilaExpr,
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        switch expr {
        case .variable(let name):
            refs.vars.insert(name)
        case .functionRef(let name):
            refs.calls.insert(name)
        case .call(let name, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .genericCall(let name, _, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .numericConvert(_, let e), .unary(_, let e), .comptimeExpr(let e),
             .compileError(let e), .take(let e), .mutBorrow(let e), .allocPointer(_, let e),
             .convertPointer(_, let e), .invocation(let e), .tryExpr(let e, _),
             .optionalTake(let e, _):
            collectExprReferences(e, into: &refs)
        case .binary(_, let l, let r):
            collectExprReferences(l, into: &refs)
            collectExprReferences(r, into: &refs)
        case .memberAccess(let t, _):
            collectExprReferences(t, into: &refs)
        case .methodCall(let t, _, let args):
            collectExprReferences(t, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectExprReferences(c, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .qualifiedVariant(_, _, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .variantCandidates(_, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .constructUnion(_, _, let args):
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems), .constructBuffer(let elems, _):
            for e in elems { collectExprReferences(e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectExprReferences(t, into: &refs)
            collectExprReferences(i, into: &refs)
        case .rangeExpr(let s, let e, _):
            collectExprReferences(s, into: &refs)
            collectExprReferences(e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            collectExprReferences(t, into: &refs)
            if let s { collectExprReferences(s, into: &refs) }
            if let e { collectExprReferences(e, into: &refs) }
        case .intrinsicCall(_, _, let args), .reflectCall(_, _, let args):
            for a in args { collectExprReferences(a, into: &refs) }
        case .constructObjectDirect(_, let fields):
            for f in fields { collectExprReferences(f.expr, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.calls.insert(fnName)
            for a in args { collectExprReferences(a, into: &refs) }
        case .closureExpr(_, _, _, _, _, let body):
            collectExprReferences(in: body, into: &refs)
        case .loweredClosure(_, _, let captures, _, _, let body):
            for c in captures { collectExprReferences(c.initExpr, into: &refs) }
            collectExprReferences(in: body, into: &refs)
        case .matchExpr(let sub, let arms):
            collectExprReferences(sub, into: &refs)
            for arm in arms {
                if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                collectExprReferences(in: arm.statements, into: &refs)
                if let v = arm.valueExpr { collectExprReferences(v, into: &refs) }
            }
        default:
            break
        }
    }

    static func sortModuleConstants(
        _ consts: [(canonicalName: String, stmt: LilaStmt)],
        funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)]
    ) throws -> [LilaStmt] {
        guard !consts.isEmpty else { return [] }
        let constSet = Set(consts.map(\.canonicalName))
        let stmtByName = Dictionary(uniqueKeysWithValues: consts.map { ($0.canonicalName, $0.stmt) })

        var funcCache: [String: Set<String>] = [:]
        func transitiveConstDeps(ofFunc fnName: String, visitedFuncs: inout Set<String>) -> Set<String> {
            if let cached = funcCache[fnName] { return cached }
            guard !visitedFuncs.contains(fnName), let refs = funcReferencesByCanonical[fnName] else { return [] }
            visitedFuncs.insert(fnName)
            var deps = refs.vars.intersection(constSet)
            for callee in refs.calls {
                deps.formUnion(transitiveConstDeps(ofFunc: callee, visitedFuncs: &visitedFuncs))
            }
            funcCache[fnName] = deps
            return deps
        }

        var directDeps: [String: [String]] = [:]
        for (name, stmt) in consts {
            guard case .letDecl(_, _, _, let val) = stmt else { continue }
            var refs = (vars: Set<String>(), calls: Set<String>())
            collectExprReferences(val, into: &refs)
            var deps = refs.vars.intersection(constSet)
            for fnName in refs.calls {
                if constSet.contains(fnName) {
                    deps.insert(fnName)
                }
                var vf = Set<String>()
                deps.formUnion(transitiveConstDeps(ofFunc: fnName, visitedFuncs: &vf))
            }
            directDeps[name] = deps.sorted()
        }

        var state: [String: Int] = [:] // 0 = unvisited, 1 = visiting, 2 = visited
        var stack: [String] = []
        var sorted: [LilaStmt] = []

        func dfs(_ name: String) throws {
            switch state[name] {
            case 2:
                return
            case 1:
                if let idx = stack.firstIndex(of: name) {
                    throw LilaCompileError.circularConstant(Array(stack[idx...]) + [name])
                }
                throw LilaCompileError.circularConstant([name, name])
            default:
                state[name] = 1
                stack.append(name)
                for dep in directDeps[name] ?? [] {
                    try dfs(dep)
                }
                stack.removeLast()
                state[name] = 2
                if let stmt = stmtByName[name] {
                    sorted.append(stmt)
                }
            }
        }

        for (name, _) in consts {
            try dfs(name)
        }
        return sorted
    }
}
