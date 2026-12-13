// TypeResolution.swift
//
// Unified type resolution (`TypeLookupProvider`, `LilaTypeResolver`) shared across
// committed `LilaTypeEnv` scopes (`CommittedScopeLookup`) and uncommitted multi-pass
// lexical declarations (`RawDeclLookup`) during Pass 2/3 scope resolution.

import Foundation

struct TypeResolutionOptions {
    var typeParamNames: Set<String> = []
    var assocNames: Set<String> = []
    var boundAssociatedTypes: [String: LilaType] = [:]
    var allowSelf: Bool = true
    var allowUnappliedGeneric: Bool = false
    var allowInternalBuffer: Bool = false
}

protocol TypeLookupProvider {
    func isLocalNominal(baseName: String, mangledName: String?) -> Bool
    mutating func resolveNamedType(_ name: String, allowUnappliedGeneric: Bool) throws -> LilaType
    mutating func resolveGenericApplication(name: String, resolvedArgs: [LilaType]) throws -> LilaType
    mutating func resolveFunctionConstantArg(_ name: String) throws -> LilaType?
}

enum LilaTypeResolver {
    static func resolve<L: TypeLookupProvider>(
        _ type: LilaType,
        options: TypeResolutionOptions,
        lookup: inout L
    ) throws -> LilaType {
        var childOptions = options
        childOptions.allowUnappliedGeneric = false

        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .constant, .reflectDescriptor, .inferred:
            return type

        case .selfType:
            guard options.allowSelf else {
                throw LilaCompileError.selfTypeOutsideTypeContext
            }
            return .selfType

        case .buffer(let elem):
            guard options.allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
            }
            return .buffer(try resolve(elem, options: options, lookup: &lookup))

        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolve(pointee, options: options, lookup: &lookup))

        case .localComposite(let inner):
            let resolvedInner = try resolve(inner, options: options, lookup: &lookup)
            switch resolvedInner {
            case .selfType:
                return .localComposite(.selfType)
            case .custom(let name):
                guard lookup.isLocalNominal(baseName: name, mangledName: nil) else {
                    throw DiagnosticBuilder.localModifierRequiresLocalType(found: resolvedInner)
                }
                return resolvedInner
            case .generic(let baseName, _):
                let mangled = LilaTypeChecker.mangleType(resolvedInner)
                guard lookup.isLocalNominal(baseName: baseName, mangledName: mangled) else {
                    throw DiagnosticBuilder.localModifierRequiresLocalType(found: resolvedInner)
                }
                return resolvedInner
            default:
                throw DiagnosticBuilder.localModifierRequiresLocalType(found: resolvedInner)
            }

        case .custom(let name):
            if options.typeParamNames.contains(name) {
                return .custom(name)
            }
            if options.assocNames.contains(name) {
                return .associated(base: .selfType, member: name)
            }
            if let bound = options.boundAssociatedTypes[name] {
                return bound
            }
            return try lookup.resolveNamedType(name, allowUnappliedGeneric: options.allowUnappliedGeneric)

        case .generic(let baseName, let args):
            let resolvedArgs = try args.map {
                try resolveGenericArg($0, options: childOptions, lookup: &lookup)
            }
            if baseName == "__Buffer" {
                guard options.allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                }
                guard resolvedArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: "__Buffer", expected: 1, actual: resolvedArgs.count
                    )
                }
                if resolvedArgs[0] == .void {
                    throw LilaCompileError.voidVariable("__Buffer element")
                }
                return .buffer(resolvedArgs[0])
            }
            return try lookup.resolveGenericApplication(name: baseName, resolvedArgs: resolvedArgs)

        case .associated(let base, let member):
            return .associated(base: try resolve(base, options: childOptions, lookup: &lookup), member: member)

        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map { try resolve($0, options: childOptions, lookup: &lookup) },
                returnType: try resolve(returnType, options: childOptions, lookup: &lookup),
                effects: effects,
                isPure: isPure
            )

        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: try resolve(returnType, options: childOptions, lookup: &lookup),
                effects: effects,
                isPure: isPure
            )

        case .threadHandle(let returnType):
            return .threadHandle(returnType: try resolve(returnType, options: childOptions, lookup: &lookup))
        }
    }

    static func resolveGenericArg<L: TypeLookupProvider>(
        _ arg: LilaType,
        options: TypeResolutionOptions,
        lookup: inout L
    ) throws -> LilaType {
        if case .custom(let name) = arg,
           !options.typeParamNames.contains(name),
           !options.assocNames.contains(name),
           options.boundAssociatedTypes[name] == nil,
           let fnConst = try lookup.resolveFunctionConstantArg(name)
        {
            return fnConst
        }
        return try resolve(arg, options: options, lookup: &lookup)
    }
}

struct CommittedScopeLookup: TypeLookupProvider {
    let env: LilaTypeEnv

    func isLocalNominal(baseName: String, mangledName: String?) -> Bool {
        if let mangledName {
            return env.instantiatedObjects[mangledName]?.isLocal == true
                || env.instantiatedStructs[mangledName]?.isLocal == true
                || env.lookupObject(baseName)?.isLocal == true
                || env.lookupStruct(baseName)?.isLocal == true
        }
        return env.instantiatedObjects[baseName]?.isLocal == true
            || env.instantiatedStructs[baseName]?.isLocal == true
            || env.lookupObject(baseName)?.isLocal == true
            || env.lookupStruct(baseName)?.isLocal == true
    }

    func resolveNamedType(_ name: String, allowUnappliedGeneric: Bool) throws -> LilaType {
        for scope in env.scopes.reversed() {
            if let ga = scope.genericAliases[name] {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: name, expected: ga.typeParams.count, actual: 0
                )
            }
            if let resolvedAlias = scope.typeAliases[name] {
                return resolvedAlias
            }
            if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            if scope.newtypes[name] != nil {
                return .custom(name)
            }
            if let st = scope.structs[name] {
                if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: st.typeParams.count, actual: 0
                    )
                }
                return .custom(name)
            }
            if let obj = scope.objects[name] {
                if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: obj.typeParams.count, actual: 0
                    )
                }
                return .custom(name)
            }
            if let u = scope.unions[name] {
                if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: u.typeParams.count, actual: 0
                    )
                }
                return .custom(name)
            }
            if scope.functions[name] != nil || scope.functionAliases[name] != nil
                || scope.variables[name] != nil
            {
                throw LilaCompileError.undefinedType(name)
            }
        }
        if LilaTypeEnv.builtInTypespecs[name] != nil {
            throw LilaCompileError.typespecUsedAsConcreteType(name)
        }
        throw LilaCompileError.undefinedType(name)
    }

    func resolveGenericApplication(name: String, resolvedArgs: [LilaType]) throws -> LilaType {
        for scope in env.scopes.reversed() {
            if let ga = scope.genericAliases[name] {
                return try LilaTypeEnv.expandGenericAlias(ga, args: resolvedArgs)
            }
            if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            if scope.structs[name] != nil || scope.objects[name] != nil
                || scope.unions[name] != nil
            {
                return .generic(name: name, args: resolvedArgs)
            }
            if scope.typeAliases[name] != nil || scope.newtypes[name] != nil {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: name, expected: 0, actual: resolvedArgs.count
                )
            }
            if scope.hasDeclarationNamed(name) {
                throw LilaCompileError.undefinedType(name)
            }
        }
        if LilaTypeEnv.builtInTypespecs[name] != nil {
            throw LilaCompileError.typespecUsedAsConcreteType(name)
        }
        throw LilaCompileError.undefinedType(name)
    }

    func resolveFunctionConstantArg(_ name: String) throws -> LilaType? {
        guard let fn = env.lookupFunctionForConstant(name) else { return nil }
        guard fn.typeParams.isEmpty else {
            throw LilaCompileError.invalidComptimeArgument(
                param: name,
                expected: "a non-generic function",
                actual: "generic function '\(name)'"
            )
        }
        return .constant(.function(fn.canonicalName))
    }
}

extension LilaTypeChecker {
    struct ContextBoundRawLookup: TypeLookupProvider {
        unowned let rawLookup: RawDeclLookup
        let ctx: CheckContext

        func isLocalNominal(baseName: String, mangledName: String?) -> Bool {
            let raw = rawLookup.raw
            let env = ctx.program.env
            if let mangledName {
                return raw.objects[baseName]?.isLocal == true
                    || raw.structs[baseName]?.isLocal == true
                    || env.lookupObject(baseName)?.isLocal == true
                    || env.lookupStruct(baseName)?.isLocal == true
                    || env.instantiatedObjects[mangledName]?.isLocal == true
                    || env.instantiatedStructs[mangledName]?.isLocal == true
            }
            return raw.objects[baseName]?.isLocal == true
                || raw.structs[baseName]?.isLocal == true
                || env.lookupObject(baseName)?.isLocal == true
                || env.lookupStruct(baseName)?.isLocal == true
                || env.instantiatedObjects[baseName]?.isLocal == true
                || env.instantiatedStructs[baseName]?.isLocal == true
        }

        func resolveNamedType(_ name: String, allowUnappliedGeneric: Bool) throws -> LilaType {
            if let hit = rawLookup.visiting.first(where: { $0.name == name }), hit.kind == .typespec {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            let sym = try rawLookup.resolveSymbolName(
                name,
                originatingAlias: nil,
                allowUnappliedGeneric: allowUnappliedGeneric,
                ctx: ctx
            )
            switch sym {
            case .type(let t):
                return t
            case .typespec(let tsName):
                throw LilaCompileError.typespecUsedAsConcreteType(tsName)
            case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                throw LilaCompileError.undefinedType(name)
            }
        }

        func resolveGenericApplication(name: String, resolvedArgs: [LilaType]) throws -> LilaType {
            let raw = rawLookup.raw
            if raw.genericAliases[name] != nil {
                guard let ga = try rawLookup.resolveRawGenericAlias(name, ctx: ctx) else {
                    throw LilaCompileError.undefinedType(name)
                }
                return try LilaTypeEnv.expandGenericAlias(ga, args: resolvedArgs)
            }
            if !raw.hasLocalDeclaration(name), let outer = ctx.program.env.lookupGenericAlias(name) {
                return try LilaTypeEnv.expandGenericAlias(outer, args: resolvedArgs)
            }
            if let hit = rawLookup.visiting.first(where: { $0.name == name }), hit.kind == .typespec {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            let sym = try rawLookup.resolveSymbolName(
                name,
                originatingAlias: nil,
                allowUnappliedGeneric: true,
                ctx: ctx
            )
            switch sym {
            case .type(.custom(let resolvedBase)):
                if raw.structs[resolvedBase] == nil && raw.objects[resolvedBase] == nil && raw.unions[resolvedBase] == nil &&
                   ctx.program.env.lookupStruct(resolvedBase) == nil &&
                   ctx.program.env.lookupObject(resolvedBase) == nil &&
                   ctx.program.env.lookupUnion(resolvedBase) == nil {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: resolvedBase, expected: 0, actual: resolvedArgs.count
                    )
                }
                return .generic(name: resolvedBase, args: resolvedArgs)
            case .type(let other):
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: other.descriptionName,
                    expected: 0,
                    actual: resolvedArgs.count
                )
            case .typespec(let tsName):
                throw LilaCompileError.typespecUsedAsConcreteType(tsName)
            case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                throw LilaCompileError.undefinedType(name)
            }
        }

        func resolveFunctionConstantArg(_ name: String) throws -> LilaType? {
            guard rawLookup.raw.genericAliases[name] == nil else { return nil }
            guard let sym = try? rawLookup.resolveSymbolName(name, originatingAlias: nil, ctx: ctx) else {
                return nil
            }
            switch sym {
            case .localRawFunction(let fname):
                guard rawLookup.raw.funcs[fname]?.typeParams.isEmpty == true else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: name, expected: "a non-generic function", actual: "generic function '\(name)'"
                    )
                }
                return .constant(.function(fname))
            case .existingFunction(let sig):
                guard sig.typeParams.isEmpty else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: name, expected: "a non-generic function", actual: "generic function '\(name)'"
                    )
                }
                return .constant(.function(sig.canonicalName))
            case .pendingGenericFunctionAlias(let gfaName):
                guard rawLookup.pendingGenericFunctionAliases[gfaName]?.aliasTypeParams.isEmpty == true else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: name, expected: "a non-generic function", actual: "generic function '\(name)'"
                    )
                }
                return .constant(.function(gfaName))
            case .existingGenericFunctionAlias(let gfa):
                guard gfa.aliasTypeParams.isEmpty else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: name, expected: "a non-generic function", actual: "generic function '\(name)'"
                    )
                }
                return .constant(.function(name))
            default:
                return nil
            }
        }
    }

    /// Heap-allocated Pass 2/3 declaration resolver so `checkStatementListWithDeclarations`
    /// keeps small stack frames under `-Onone` and never captures `inout CheckContext`.
    final class RawDeclLookup {
        let raw: RawScopeDecls
        var resolvedAliases: [String: ResolvedScopeSymbol] = [:]
        var resolvedAliasTypes: [String: LilaType] = [:]
        var resolvedNewtypes: [String: CheckedNewtypeDef] = [:]
        var resolvedTypespecs: [String: CheckedTypespecDef] = [:]
        var resolvedGenericAliases: [String: CheckedGenericAlias] = [:]
        var pendingGenericFunctionAliases: [String: PendingGenericFunctionAlias] = [:]
        var visiting: [(name: String, kind: VisitingKind)] = []

        init(raw: RawScopeDecls) {
            self.raw = raw
        }

        func resolveType(
            _ type: LilaType,
            typeParamNames: Set<String> = [],
            assocNames: Set<String> = [],
            allowSelf: Bool = false,
            allowUnappliedGeneric: Bool = false,
            ctx: CheckContext
        ) throws -> LilaType {
            var provider = ContextBoundRawLookup(rawLookup: self, ctx: ctx)
            let options = TypeResolutionOptions(
                typeParamNames: typeParamNames.union(ctx.callable.activeTypeParams.keys),
                assocNames: assocNames,
                boundAssociatedTypes: ctx.callable.associatedTypes,
                allowSelf: allowSelf,
                allowUnappliedGeneric: allowUnappliedGeneric,
                allowInternalBuffer: ctx.callable.isInsideStdlib
            )
            return try LilaTypeResolver.resolve(type, options: options, lookup: &provider)
        }

        func resolveGenericArg(
            _ arg: LilaType,
            typeParamNames: Set<String>,
            assocNames: Set<String>,
            allowSelf: Bool,
            ctx: CheckContext
        ) throws -> LilaType {
            var provider = ContextBoundRawLookup(rawLookup: self, ctx: ctx)
            let options = TypeResolutionOptions(
                typeParamNames: typeParamNames.union(ctx.callable.activeTypeParams.keys),
                assocNames: assocNames,
                boundAssociatedTypes: ctx.callable.associatedTypes,
                allowSelf: allowSelf,
                allowUnappliedGeneric: false,
                allowInternalBuffer: ctx.callable.isInsideStdlib
            )
            return try LilaTypeResolver.resolveGenericArg(arg, options: options, lookup: &provider)
        }

        func resolveTypeWithActiveContext(
            _ type: LilaType,
            allowSelf: Bool = false,
            ctx: CheckContext
        ) throws -> LilaType {
            let resolved = try resolveType(
                type,
                typeParamNames: Set(ctx.callable.activeTypeParams.keys),
                assocNames: Set(ctx.callable.associatedTypes.keys),
                allowSelf: allowSelf,
                ctx: ctx
            )
            return try LilaTypeChecker.resolveAssociatedType(resolved, ctx: ctx)
        }

        func resolveConformances(
            _ refs: [LilaTypespecRef],
            allowSelf: Bool,
            ctx: CheckContext
        ) throws -> [LilaTypespecRef] {
            try refs.map { ref in
                let resolvedSpecName = try resolveTypespecName(ref.name, ctx: ctx)
                let resolvedArgs = try ref.typeArgs.map {
                    try resolveTypeWithActiveContext($0, allowSelf: allowSelf, ctx: ctx)
                }
                return LilaTypespecRef(name: resolvedSpecName, typeArgs: resolvedArgs)
            }
        }

        func resolveParameterizedOrSpecializedAlias(
            name: String,
            rawTypeParams: [LilaTypeParam],
            rawTarget: LilaType,
            ctx: CheckContext
        ) throws -> PendingGenericFunctionAlias? {
            let params = try resolveTypeParams(rawTypeParams, ctx: ctx)
            let paramNames = Set(params.map(\.name))
            if case .generic(let baseName, let rawArgs) = rawTarget,
               !paramNames.contains(baseName),
               !ctx.callable.activeTypeParams.keys.contains(baseName),
               baseName != "__Buffer" {
                if let hit = visiting.first(where: { $0.name == baseName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(baseName)
                }
                let sym = try resolveSymbolName(baseName, originatingAlias: nil, allowUnappliedGeneric: true, ctx: ctx)
                switch sym {
                case .localRawFunction(let fname):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArg($0, typeParamNames: paramNames, assocNames: [], allowSelf: false, ctx: ctx)
                    }
                    let rawFn = raw.funcs[fname]!
                    guard resolvedArgs.count == rawFn.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: fname, expected: rawFn.typeParams.count, actual: resolvedArgs.count
                        )
                    }
                    return PendingGenericFunctionAlias(
                        name: name, aliasTypeParams: params, target: .localRaw(name: fname), targetTypeArgs: resolvedArgs
                    )

                case .existingFunction(let sig):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArg($0, typeParamNames: paramNames, assocNames: [], allowSelf: false, ctx: ctx)
                    }
                    guard resolvedArgs.count == sig.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: sig.canonicalName, expected: sig.typeParams.count, actual: resolvedArgs.count
                        )
                    }
                    return PendingGenericFunctionAlias(
                        name: name, aliasTypeParams: params, target: .existing(sig), targetTypeArgs: resolvedArgs
                    )

                case .pendingGenericFunctionAlias(let innerName):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArg($0, typeParamNames: paramNames, assocNames: [], allowSelf: false, ctx: ctx)
                    }
                    let inner = pendingGenericFunctionAliases[innerName]!
                    guard resolvedArgs.count == inner.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: innerName, expected: inner.aliasTypeParams.count, actual: resolvedArgs.count
                        )
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(inner.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try inner.targetTypeArgs.map {
                        try LilaTypeChecker.substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(
                        name: name, aliasTypeParams: params, target: inner.target, targetTypeArgs: combinedArgs
                    )

                case .existingGenericFunctionAlias(let gfa):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArg($0, typeParamNames: paramNames, assocNames: [], allowSelf: false, ctx: ctx)
                    }
                    guard resolvedArgs.count == gfa.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: gfa.canonicalName, expected: gfa.aliasTypeParams.count, actual: resolvedArgs.count
                        )
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try gfa.targetTypeArgs.map {
                        try LilaTypeChecker.substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(
                        name: name, aliasTypeParams: params, target: .existing(gfa.targetFunction), targetTypeArgs: combinedArgs
                    )

                case .type, .typespec:
                    break
                }
            }
            return nil
        }

        @discardableResult
        func resolveRawGenericAlias(_ name: String, ctx: CheckContext) throws -> CheckedGenericAlias? {
            if let cached = resolvedGenericAliases[name] { return cached }
            if pendingGenericFunctionAliases[name] != nil { return nil }
            if visiting.contains(where: { $0.name == name }) {
                throw LilaCompileError.circularAlias(name)
            }
            let rawAlias = raw.genericAliases[name]!
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                name: name,
                rawTypeParams: rawAlias.typeParams,
                rawTarget: rawAlias.target,
                ctx: ctx
            ) {
                pendingGenericFunctionAliases[name] = pendingFnAlias
                return nil
            }
            let params = try resolveTypeParams(rawAlias.typeParams, ctx: ctx)
            let target = try resolveType(rawAlias.target, typeParamNames: Set(params.map(\.name)), ctx: ctx)
            let def = CheckedGenericAlias(name: name, typeParams: params, target: target)
            resolvedGenericAliases[name] = def
            return def
        }

        func resolveTypespecName(_ name: String, ctx: CheckContext) throws -> String {
            let sym: ResolvedScopeSymbol
            do {
                sym = try resolveSymbolName(name, originatingAlias: nil, ctx: ctx)
            } catch LilaCompileError.undefinedType(let missing) {
                throw LilaCompileError.undefinedTypespec(missing)
            }
            switch sym {
            case .typespec(let tsName):
                return tsName
            case .type(let t):
                throw LilaCompileError.expectedTypespec(t.descriptionName)
            case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                throw LilaCompileError.undefinedTypespec(name)
            }
        }

        func resolveTypespecExpr(
            _ expr: LilaTypespecExpr,
            typeParamNames: Set<String>,
            allowBehavioral: Bool,
            ctx: CheckContext
        ) throws -> LilaTypespecExpr {
            switch expr {
            case .named(let name, let args):
                let resolvedName = try resolveTypespecName(name, ctx: ctx)
                let resolvedArgs = try args.map {
                    try resolveType($0, typeParamNames: typeParamNames, allowSelf: true, ctx: ctx)
                }
                return .named(name: resolvedName, typeArgs: resolvedArgs)

            case .behavioral(let members):
                guard allowBehavioral else {
                    throw LilaCompileError.anonymousBehavioralConstraintNotAllowed
                }
                let assocNames = Set(members.compactMap { member -> String? in
                    if case .associatedType(let name, _) = member { return name }
                    return nil
                })
                var seenAssoc = Set<String>()
                var seenMembers = Set<String>()
                var seenOperators = Set<OperatorKey>()
                let resolvedMembers: [LilaTypespecMember] = try members.map { member in
                    switch member {
                    case .associatedType(let name, let constraint):
                        if seenAssoc.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenAssoc.insert(name)
                        let resC = try constraint.map {
                            try resolveTypespecExpr($0, typeParamNames: typeParamNames, allowBehavioral: false, ctx: ctx)
                        }
                        return .associatedType(name: name, constraint: resC)

                    case .field(let isMutable, let name, let type):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        let resType = try resolveType(
                            type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                        )
                        if resType == .void {
                            throw LilaCompileError.voidVariable(name)
                        }
                        return .field(isMutable: isMutable, name: name, type: resType)

                    case .method(let annotations, let isMutating, let name, let params, let ret):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        try LilaTypeChecker.validateAnnotations(
                            annotations, context: "typespec method '\(name)'", isMutating: isMutating, allowLifetime: true
                        )
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveType(
                                p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                            )
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec method '\(name)'")
                            return LilaParam(name: p.name, type: pt, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
                        }
                        let resRet = try resolveType(
                            ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                        )
                        try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec method '\(name)'")
                        return .method(
                            annotations: annotations, isMutating: isMutating, name: name, params: resParams, returnType: resRet
                        )

                    case .operatorReq(let annotations, let op, let params, let ret):
                        let opKey = OperatorKey(op: op, arity: params.count)
                        if seenOperators.contains(opKey) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: "operator \(op.rawValue)")
                        }
                        seenOperators.insert(opKey)
                        try LilaTypeChecker.validateAnnotations(annotations, context: "typespec operator '\(op.rawValue)'")
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveType(
                                p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                            )
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec operator '\(op.rawValue)'")
                            return LilaParam(name: p.name, type: pt)
                        }
                        if !resParams.contains(where: { $0.type == .selfType }) {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "at least one parameter of operator '\(op.rawValue)' in a typespec must have type 'Self'"
                            )
                        }
                        let resRet = try resolveType(
                            ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                        )
                        if resRet == .void {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "operator '\(op.rawValue)' cannot return 'Void'"
                            )
                        }
                        try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec operator '\(op.rawValue)'")
                        return .operatorReq(annotations: annotations, op: op, params: resParams, returnType: resRet)
                    }
                }
                return .behavioral(members: resolvedMembers)

            case .intersection(let lhs, let rhs):
                return .intersection(
                    try resolveTypespecExpr(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, ctx: ctx),
                    try resolveTypespecExpr(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, ctx: ctx)
                )

            case .union(let lhs, let rhs):
                return .union(
                    try resolveTypespecExpr(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, ctx: ctx),
                    try resolveTypespecExpr(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, ctx: ctx)
                )
            }
        }

        func resolveTypeParams(_ rawParams: [LilaTypeParam], ctx: CheckContext) throws -> [LilaTypeParam] {
            var seen = Set<String>()
            let allNames = Set(rawParams.map(\.name)).union(ctx.callable.activeTypeParams.keys)
            return try rawParams.map { tp in
                if seen.contains(tp.name) {
                    throw LilaCompileError.duplicateTypeParameter(tp.name)
                }
                seen.insert(tp.name)
                switch tp.kind {
                case .type:
                    break
                case .comptimeValue(let declared):
                    let rt = try resolveType(declared, typeParamNames: allNames, ctx: ctx)
                    guard rt.isInteger || rt == .bool || rt == .string else {
                        throw LilaCompileError.invalidComptimeParameter(
                            name: tp.name,
                            reason: "compile-time value parameters must have an integer, Bool, or String type, found '\(rt.descriptionName)'"
                        )
                    }
                    return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
                case .comptimeFunction(let declared):
                    let rt = try resolveType(declared, typeParamNames: allNames, ctx: ctx)
                    return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
                }
                let resConstraint = try tp.constraint.map {
                    try resolveTypespecExpr($0, typeParamNames: allNames, allowBehavioral: false, ctx: ctx)
                }
                return LilaTypeParam(name: tp.name, constraint: resConstraint, allowsLocal: tp.allowsLocal)
            }
        }

        func resolveSymbolName(
            _ name: String,
            originatingAlias: String?,
            allowUnappliedGeneric: Bool = false,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol {
            if let hit = visiting.first(where: { $0.name == name }) {
                switch hit.kind {
                case .newtype:
                    throw LilaCompileError.circularNewtype(name)
                case .alias:
                    throw LilaCompileError.circularAlias(name)
                case .typespec:
                    throw LilaCompileError.circularTypespec(name)
                }
            }

            if let ga = raw.genericAliases[name] {
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                if allowUnappliedGeneric || originatingAlias != nil {
                    if try resolveRawGenericAlias(name, ctx: ctx) == nil {
                        return .pendingGenericFunctionAlias(name: name)
                    }
                }
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: name, expected: ga.typeParams.count, actual: 0
                )
            }

            if let aliasTarget = raw.aliases[name] {
                if let cached = resolvedAliases[name] {
                    return cached
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveSymbolName(
                    aliasTarget, originatingAlias: name, allowUnappliedGeneric: allowUnappliedGeneric, ctx: ctx
                )
                resolvedAliases[name] = resolved
                return resolved
            }

            if let rawAliasType = raw.aliasTypes[name] {
                if let cached = resolvedAliasTypes[name] {
                    return .type(cached)
                }
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                    name: name,
                    rawTypeParams: [],
                    rawTarget: rawAliasType,
                    ctx: ctx
                ) {
                    pendingGenericFunctionAliases[name] = pendingFnAlias
                    return .pendingGenericFunctionAlias(name: name)
                }
                let resolved = try resolveType(rawAliasType, ctx: ctx)
                resolvedAliasTypes[name] = resolved
                return .type(resolved)
            }

            if let rawNt = raw.newtypes[name] {
                if resolvedNewtypes[name] != nil {
                    return .type(.custom(name))
                }
                visiting.append((name, .newtype))
                defer { visiting.removeLast() }
                let resolvedUnderlying: LilaType
                do {
                    resolvedUnderlying = try resolveType(rawNt.underlyingType, ctx: ctx)
                } catch LilaCompileError.unresolvedAliasTarget(_, let target) {
                    throw LilaCompileError.undefinedType(target)
                } catch LilaCompileError.invalidAliasTarget(_, let target, _) {
                    throw LilaCompileError.undefinedType(target)
                }
                let baseRuntime: LilaType
                if case .custom(let uName) = resolvedUnderlying {
                    if let innerNt = resolvedNewtypes[uName] {
                        baseRuntime = innerNt.baseRuntimeType
                    } else if let outerNt = ctx.program.env.lookupNewtype(uName) {
                        baseRuntime = outerNt.baseRuntimeType
                    } else {
                        baseRuntime = resolvedUnderlying
                    }
                } else {
                    baseRuntime = resolvedUnderlying
                }
                if resolvedUnderlying == .void || baseRuntime == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                resolvedNewtypes[name] = CheckedNewtypeDef(
                    name: name,
                    immediateUnderlying: resolvedUnderlying,
                    baseRuntimeType: baseRuntime,
                    conformances: rawNt.conformances
                )
                return .type(.custom(name))
            }

            if let rawSpec = raw.typespecs[name] {
                if resolvedTypespecs[name] != nil {
                    return .typespec(name)
                }
                visiting.append((name, .typespec))
                defer { visiting.removeLast() }

                let resolvedParams = try resolveTypeParams(rawSpec.typeParams, ctx: ctx)
                let paramNames = Set(resolvedParams.map(\.name)).union(ctx.callable.activeTypeParams.keys)

                var resolvedPermitted: Set<String>? = nil
                if let permitted = rawSpec.permittedTypes {
                    var set = Set<String>()
                    for pName in permitted {
                        let resolvedPerm = try resolveType(LilaType(name: pName), allowUnappliedGeneric: true, ctx: ctx)
                        if let base = LilaTypeChecker.baseTypeName(of: resolvedPerm) {
                            set.insert(base)
                        } else {
                            set.insert(pName)
                        }
                    }
                    resolvedPermitted = set
                }

                let resolvedBody = try rawSpec.body.map {
                    try resolveTypespecExpr($0, typeParamNames: paramNames, allowBehavioral: true, ctx: ctx)
                }
                resolvedTypespecs[name] = CheckedTypespecDef(
                    name: name,
                    isBuiltIn: false,
                    isSealed: rawSpec.isSealed,
                    typeParams: resolvedParams,
                    permittedTypes: resolvedPermitted,
                    body: resolvedBody
                )
                return .typespec(name)
            }

            if let st = raw.structs[name] {
                if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: st.typeParams.count, actual: 0
                    )
                }
                return .type(.custom(name))
            }
            if let obj = raw.objects[name] {
                if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: obj.typeParams.count, actual: 0
                    )
                }
                return .type(.custom(name))
            }
            if let u = raw.unions[name] {
                if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: u.typeParams.count, actual: 0
                    )
                }
                return .type(.custom(name))
            }

            if raw.funcs[name] != nil {
                return .localRawFunction(name: name)
            }

            if raw.varNames.contains(name) {
                if let aliasName = originatingAlias {
                    throw LilaCompileError.invalidAliasTarget(
                        alias: aliasName,
                        target: name,
                        reason: "variables and constants cannot be aliased"
                    )
                }
                throw LilaCompileError.undefinedType(name)
            }

            if ctx.callable.activeTypeParams.keys.contains(name) {
                if LilaTypeChecker.comptimeParamType(name, ctx: ctx) != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                return .type(.custom(name))
            }

            for scope in ctx.program.env.scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: ga.typeParams.count, actual: 0
                    )
                }
                if scope.variables[name] != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                if let typeAlias = scope.typeAliases[name] {
                    return .type(typeAlias)
                }
                if let specAlias = scope.typespecAliases[name] {
                    return .typespec(specAlias)
                }
                if scope.typespecs[name] != nil {
                    return .typespec(name)
                }
                if scope.newtypes[name] != nil {
                    return .type(.custom(name))
                }
                if let st = scope.structs[name] {
                    if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: st.typeParams.count, actual: 0
                        )
                    }
                    return .type(.custom(name))
                }
                if let obj = scope.objects[name] {
                    if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: obj.typeParams.count, actual: 0
                        )
                    }
                    return .type(.custom(name))
                }
                if let u = scope.unions[name] {
                    if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: name, expected: u.typeParams.count, actual: 0
                        )
                    }
                    return .type(.custom(name))
                }
                if let gfa = scope.genericFunctionAliases[name] {
                    return .existingGenericFunctionAlias(gfa)
                }
                if let fn = scope.functions[name] {
                    return .existingFunction(fn)
                }
                if let fnAlias = scope.functionAliases[name] {
                    return .existingFunction(fnAlias)
                }
            }

            if LilaType.builtInTypespecNames.contains(name) {
                return .typespec(name)
            }

            if LilaType.builtInTypeNames.contains(name) {
                return .type(LilaType(name: name))
            }

            if let aliasName = originatingAlias {
                throw LilaCompileError.unresolvedAliasTarget(alias: aliasName, target: name)
            }
            throw LilaCompileError.undefinedType(name)
        }
    }
}
