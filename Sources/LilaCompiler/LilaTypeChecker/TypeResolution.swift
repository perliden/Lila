// TypeResolution.swift
//
// Unified type resolution (`TypeLookupProvider`, `LilaTypeResolver`) shared across
// committed `LilaTypeEnv` scopes (`CommittedScopeLookup`) and uncommitted multi-pass
// lexical declarations (`RawDeclLookup`) during Pass 2/3 scope resolution.

import Foundation

private func requireNoUnappliedGeneric(
    _ typeParams: [LilaTypeParam],
    name: String,
    allowUnappliedGeneric: Bool
) throws {
    guard allowUnappliedGeneric || typeParams.isEmpty else {
        throw LilaCompileError.genericArgumentCountMismatch(
            name: name, expected: typeParams.count, actual: 0
        )
    }
}

private func invalidGenericFunctionConstantArgument(_ name: String) -> LilaCompileError {
    return .invalidComptimeArgument(
        param: name,
        expected: "a non-generic function",
        actual: "generic function '\(name)'"
    )
}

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

        case .moveRoot(let elem):
            guard options.allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__MoveRoot")
            }
            return .moveRoot(try resolve(elem, options: options, lookup: &lookup))

        case .channelHandle(let elem):
            guard options.allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__ChannelHandle")
            }
            return .channelHandle(try resolve(elem, options: options, lookup: &lookup))

        case .pipeControlHandle:
            guard options.allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__PipeControlHandle")
            }
            return .pipeControlHandle

        case .pendingHandle:
            guard options.allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__PendingHandle")
            }
            return .pendingHandle

        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolve(pointee, options: options, lookup: &lookup))

        case .tuple(let elements):
            return .tuple(try elements.map { try resolve($0, options: childOptions, lookup: &lookup) })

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
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .constant, .reflectDescriptor,
                 .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
                 .localComposite, .inferred, .tuple:
                throw DiagnosticBuilder.localModifierRequiresLocalType(found: resolvedInner)
            }

        case .custom(let name):
            if name == "__PipeControlHandle" {
                guard options.allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__PipeControlHandle")
                }
                return .pipeControlHandle
            }
            if name == "__PendingHandle" {
                guard options.allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__PendingHandle")
                }
                return .pendingHandle
            }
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
                    throw LilaCompileError.voidVariable("Array element")
                }
                return .buffer(resolvedArgs[0])
            }
            if baseName == "__MoveRoot" {
                guard options.allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__MoveRoot")
                }
                guard resolvedArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: "__MoveRoot", expected: 1, actual: resolvedArgs.count
                    )
                }
                if resolvedArgs[0] == .void {
                    throw LilaCompileError.voidVariable("move root element")
                }
                return .moveRoot(resolvedArgs[0])
            }
            if baseName == "__ChannelHandle" {
                guard options.allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__ChannelHandle")
                }
                guard resolvedArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: "__ChannelHandle", expected: 1, actual: resolvedArgs.count
                    )
                }
                if resolvedArgs[0] == .void {
                    throw LilaCompileError.voidVariable("channel handle element")
                }
                return .channelHandle(resolvedArgs[0])
            }
            return try lookup.resolveGenericApplication(name: baseName, resolvedArgs: resolvedArgs)

        case .associated(let base, let member):
            return .associated(base: try resolve(base, options: childOptions, lookup: &lookup), member: member)

        case .function(let params, let returnType, let effects):
            return .function(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolve($0.type, options: childOptions, lookup: &lookup),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolve(returnType, options: childOptions, lookup: &lookup),
                effects: effects
            )

        case .erasedClosure(let params, let returnType, let effects):
            return .erasedClosure(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolve($0.type, options: childOptions, lookup: &lookup),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolve(returnType, options: childOptions, lookup: &lookup),
                effects: effects
            )

        case .invocation(let returnType, let effects):
            return .invocation(
                returnType: try resolve(returnType, options: childOptions, lookup: &lookup),
                effects: effects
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
        let instantiatedName = mangledName ?? baseName
        return env.instantiatedObjects[instantiatedName]?.isLocal == true
            || env.instantiatedStructs[instantiatedName]?.isLocal == true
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
                try requireNoUnappliedGeneric(
                    st.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .custom(name)
            }
            if let obj = scope.objects[name] {
                try requireNoUnappliedGeneric(
                    obj.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .custom(name)
            }
            if let u = scope.unions[name] {
                try requireNoUnappliedGeneric(
                    u.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .custom(name)
            }
            if scope.functions[name] != nil || scope.functionAliases[name] != nil
                || scope.variables[name] != nil
            {
                throw LilaCompileError.undefinedType(name)
            }
        }
        if let st = env.instantiatedStructs[name], st.callableInfo != nil {
            return .custom(name)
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
            throw invalidGenericFunctionConstantArgument(name)
        }
        return .constant(.function(fn.canonicalName))
    }
}

extension LilaTypeChecker {
    private struct ContextBoundRawLookup: TypeLookupProvider {
        unowned let rawLookup: RawDeclLookup
        let ctx: CheckContext

        func isLocalNominal(baseName: String, mangledName: String?) -> Bool {
            let raw = rawLookup.raw
            let env = ctx.program.env
            let instantiatedName = mangledName ?? baseName
            return raw.objects[baseName]?.isLocal == true
                || raw.structs[baseName]?.isLocal == true
                || env.lookupObject(baseName)?.isLocal == true
                || env.lookupStruct(baseName)?.isLocal == true
                || env.instantiatedObjects[instantiatedName]?.isLocal == true
                || env.instantiatedStructs[instantiatedName]?.isLocal == true
        }

        func resolveNamedType(_ name: String, allowUnappliedGeneric: Bool) throws -> LilaType {
            try rawLookup.requireNotVisitingTypespec(name)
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
            try rawLookup.requireNotVisitingTypespec(name)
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
            // Probe without throwing: non-function names fall back to normal type
            // resolution, which reports the authoritative diagnostic (preserving
            // resolveNamedType's visiting-typespec precedence).
            guard let sym = try? rawLookup.resolveSymbolName(name, originatingAlias: nil, ctx: ctx) else {
                return nil
            }
            switch sym {
            case .localRawFunction(let fname):
                guard let rawFn = rawLookup.raw.funcs[fname] else {
                    throw LilaCompileError.undefinedType(name)
                }
                return try functionConstant(fname, typeParamCount: rawFn.typeParams.count, param: name)
            case .existingFunction(let sig):
                return try functionConstant(
                    sig.canonicalName, typeParamCount: sig.typeParams.count, param: name
                )
            case .pendingGenericFunctionAlias(let gfaName):
                guard let pending = rawLookup.pendingGenericFunctionAliases[gfaName] else {
                    throw LilaCompileError.undefinedType(name)
                }
                return try functionConstant(
                    gfaName, typeParamCount: pending.aliasTypeParams.count, param: name
                )
            case .existingGenericFunctionAlias(let gfa):
                return try functionConstant(
                    name, typeParamCount: gfa.aliasTypeParams.count, param: name
                )
            case .type, .typespec:
                return nil
            }
        }

        private func functionConstant(
            _ target: String,
            typeParamCount: Int,
            param name: String
        ) throws -> LilaType {
            guard typeParamCount == 0 else {
                throw invalidGenericFunctionConstantArgument(name)
            }
            return .constant(.function(target))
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

        private func makeResolutionOptions(
            typeParamNames: Set<String>,
            assocNames: Set<String>,
            allowSelf: Bool,
            allowUnappliedGeneric: Bool,
            ctx: CheckContext
        ) -> TypeResolutionOptions {
            return TypeResolutionOptions(
                typeParamNames: typeParamNames.union(ctx.callable.activeTypeParams.keys),
                assocNames: assocNames,
                boundAssociatedTypes: ctx.callable.associatedTypes,
                allowSelf: allowSelf,
                allowUnappliedGeneric: allowUnappliedGeneric,
                allowInternalBuffer: ctx.callable.isInsideStdlib
            )
        }

        fileprivate func requireNotVisitingTypespec(_ name: String) throws {
            if let hit = visiting.first(where: { $0.name == name }), hit.kind == .typespec {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
        }

        private func valueReferenceAsTypeError(
            name: String,
            originatingAlias: String?
        ) -> LilaCompileError {
            if let aliasName = originatingAlias {
                return .invalidAliasTarget(
                    alias: aliasName,
                    target: name,
                    reason: "variables and constants cannot be aliased"
                )
            }
            return .undefinedType(name)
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
            let options = makeResolutionOptions(
                typeParamNames: typeParamNames,
                assocNames: assocNames,
                allowSelf: allowSelf,
                allowUnappliedGeneric: allowUnappliedGeneric,
                ctx: ctx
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
            let options = makeResolutionOptions(
                typeParamNames: typeParamNames,
                assocNames: assocNames,
                allowSelf: allowSelf,
                allowUnappliedGeneric: false,
                ctx: ctx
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

        private func resolveParameterizedOrSpecializedAlias(
            name: String,
            params: [LilaTypeParam],
            rawTarget: LilaType,
            ctx: CheckContext
        ) throws -> PendingGenericFunctionAlias? {
            let paramNames = Set(params.map(\.name))
            guard case .generic(let baseName, let rawArgs) = rawTarget,
                  !paramNames.contains(baseName),
                  !ctx.callable.activeTypeParams.keys.contains(baseName),
                  baseName != "__Buffer" else {
                return nil
            }
            try requireNotVisitingTypespec(baseName)
            let sym = try resolveSymbolName(
                baseName, originatingAlias: nil, allowUnappliedGeneric: true, ctx: ctx
            )
            switch sym {
            case .localRawFunction(let fname):
                guard let rawFn = raw.funcs[fname] else {
                    throw LilaCompileError.undefinedType(fname)
                }
                let resolvedArgs = try resolveAliasTargetArgs(
                    rawArgs,
                    expectedCount: rawFn.typeParams.count,
                    targetName: fname,
                    typeParamNames: paramNames,
                    ctx: ctx
                )
                return PendingGenericFunctionAlias(
                    name: name,
                    aliasTypeParams: params,
                    target: .localRaw(name: fname),
                    targetTypeArgs: resolvedArgs
                )

            case .existingFunction(let sig):
                let resolvedArgs = try resolveAliasTargetArgs(
                    rawArgs,
                    expectedCount: sig.typeParams.count,
                    targetName: sig.canonicalName,
                    typeParamNames: paramNames,
                    ctx: ctx
                )
                return PendingGenericFunctionAlias(
                    name: name,
                    aliasTypeParams: params,
                    target: .existing(sig),
                    targetTypeArgs: resolvedArgs
                )

            case .pendingGenericFunctionAlias(let innerName):
                guard let inner = pendingGenericFunctionAliases[innerName] else {
                    throw LilaCompileError.undefinedType(innerName)
                }
                let resolvedArgs = try resolveAliasTargetArgs(
                    rawArgs,
                    expectedCount: inner.aliasTypeParams.count,
                    targetName: innerName,
                    typeParamNames: paramNames,
                    ctx: ctx
                )
                let combinedArgs = try substituteAliasTargetTypeArgs(
                    inner.targetTypeArgs,
                    aliasTypeParams: inner.aliasTypeParams,
                    args: resolvedArgs,
                    ctx: ctx
                )
                return PendingGenericFunctionAlias(
                    name: name,
                    aliasTypeParams: params,
                    target: inner.target,
                    targetTypeArgs: combinedArgs
                )

            case .existingGenericFunctionAlias(let gfa):
                let resolvedArgs = try resolveAliasTargetArgs(
                    rawArgs,
                    expectedCount: gfa.aliasTypeParams.count,
                    targetName: gfa.canonicalName,
                    typeParamNames: paramNames,
                    ctx: ctx
                )
                let combinedArgs = try substituteAliasTargetTypeArgs(
                    gfa.targetTypeArgs,
                    aliasTypeParams: gfa.aliasTypeParams,
                    args: resolvedArgs,
                    ctx: ctx
                )
                return PendingGenericFunctionAlias(
                    name: name,
                    aliasTypeParams: params,
                    target: .existing(gfa.targetFunction),
                    targetTypeArgs: combinedArgs
                )

            case .type, .typespec:
                return nil
            }
        }

        private func resolveAliasTargetArgs(
            _ rawArgs: [LilaType],
            expectedCount: Int,
            targetName: String,
            typeParamNames: Set<String>,
            ctx: CheckContext
        ) throws -> [LilaType] {
            let resolvedArgs = try rawArgs.map {
                try resolveGenericArg(
                    $0, typeParamNames: typeParamNames, assocNames: [], allowSelf: false, ctx: ctx
                )
            }
            guard resolvedArgs.count == expectedCount else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: targetName, expected: expectedCount, actual: resolvedArgs.count
                )
            }
            return resolvedArgs
        }

        private func substituteAliasTargetTypeArgs(
            _ targetTypeArgs: [LilaType],
            aliasTypeParams: [LilaTypeParam],
            args: [LilaType],
            ctx: CheckContext
        ) throws -> [LilaType] {
            let map = Dictionary(uniqueKeysWithValues: zip(aliasTypeParams.map(\.name), args))
            return try targetTypeArgs.map {
                try LilaTypeChecker.substituteType($0, map: map, selfType: nil, ctx: ctx)
            }
        }

        @discardableResult
        func resolveRawGenericAlias(_ name: String, ctx: CheckContext) throws -> CheckedGenericAlias? {
            if let cached = resolvedGenericAliases[name] { return cached }
            if pendingGenericFunctionAliases[name] != nil { return nil }
            if visiting.contains(where: { $0.name == name }) {
                throw LilaCompileError.circularAlias(name)
            }
            guard let rawAlias = raw.genericAliases[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            let params = try resolveTypeParams(rawAlias.typeParams, ctx: ctx)
            if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                name: name,
                params: params,
                rawTarget: rawAlias.target,
                ctx: ctx
            ) {
                pendingGenericFunctionAliases[name] = pendingFnAlias
                return nil
            }
            let target = try resolveType(rawAlias.target, typeParamNames: Set(params.map(\.name)), ctx: ctx)
            let def = CheckedGenericAlias(name: name, typeParams: params, target: target)
            resolvedGenericAliases[name] = def
            return def
        }

        private func resolveTypespecName(_ name: String, ctx: CheckContext) throws -> String {
            let sym: ResolvedScopeSymbol
            do {
                sym = try resolveSymbolName(name, originatingAlias: nil, ctx: ctx)
            } catch let error as LilaCompileError {
                guard case .undefinedType(let missing) = error.kind else { throw error }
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

        private func resolveTypespecExpr(
            _ expr: LilaTypespecExpr,
            typeParamNames: Set<String>,
            allowBehavioral: Bool,
            assocNames: Set<String> = [],
            ctx: CheckContext
        ) throws -> LilaTypespecExpr {
            switch expr {
            case .named(let name, let args):
                let resolvedName = try resolveTypespecName(name, ctx: ctx)
                let resolvedArgs = try args.map {
                    try resolveType(
                        $0,
                        typeParamNames: typeParamNames,
                        assocNames: assocNames,
                        allowSelf: true,
                        ctx: ctx
                    )
                }
                return .named(name: resolvedName, typeArgs: resolvedArgs)

            case .behavioral(let members):
                guard allowBehavioral else {
                    throw LilaCompileError.anonymousBehavioralConstraintNotAllowed
                }
                return .behavioral(
                    members: try resolveBehavioralTypespecMembers(
                        members, typeParamNames: typeParamNames, ctx: ctx
                    )
                )

            case .callable(let tier, let annotations, let params, let returnType):
                let resolvedParams = try params.map { p in
                    LilaFunctionParam(
                        type: try resolveType(
                            p.type,
                            typeParamNames: typeParamNames,
                            assocNames: assocNames,
                            allowSelf: true,
                            ctx: ctx
                        ),
                        isTake: p.isTake
                    )
                }
                let resolvedRet = try resolveType(
                    returnType,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: true,
                    ctx: ctx
                )
                return .callable(tier: tier, annotations: annotations, params: resolvedParams, returnType: resolvedRet)

            case .intersection(let lhs, let rhs):
                return .intersection(
                    try resolveTypespecExpr(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, assocNames: assocNames, ctx: ctx),
                    try resolveTypespecExpr(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, assocNames: assocNames, ctx: ctx)
                )

            case .union(let lhs, let rhs):
                return .union(
                    try resolveTypespecExpr(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, assocNames: assocNames, ctx: ctx),
                    try resolveTypespecExpr(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral, assocNames: assocNames, ctx: ctx)
                )
            }
        }

        private func resolveBehavioralTypespecMembers(
            _ members: [LilaTypespecMember],
            typeParamNames: Set<String>,
            ctx: CheckContext
        ) throws -> [LilaTypespecMember] {
            // Collect every associated type name before resolving member signatures
            // so fields and methods can reference associated types declared later.
            var assocNames = Set<String>()
            for member in members {
                if case .associatedType(let name, _) = member {
                    assocNames.insert(name)
                }
            }
            var seenAssoc = Set<String>()
            var seenMembers = Set<String>()
            var seenOperators = Set<OperatorKey>()
            let resolvedMembers: [LilaTypespecMember] = try members.map { member -> LilaTypespecMember in
                switch member {
                case .associatedType(let name, let constraint):
                    guard seenAssoc.insert(name).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                    }
                    let resC = try constraint.map {
                        try resolveTypespecExpr(
                            $0,
                            typeParamNames: typeParamNames,
                            allowBehavioral: false,
                            assocNames: assocNames,
                            ctx: ctx
                        )
                    }
                    return .associatedType(name: name, constraint: resC)

                case .field(let isMutable, let name, let type):
                    guard seenMembers.insert(name).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                    }
                    let resType = try resolveType(
                        type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                    )
                    if resType == .void {
                        throw LilaCompileError.voidVariable(name)
                    }
                    return .field(isMutable: isMutable, name: name, type: resType)

                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, let defaultImpl):
                    guard seenMembers.insert(name).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                    }
                    try LilaTypeChecker.validateTypespecMethodTypeParamNames(
                        typeParams,
                        enclosingTypeParamNames: typeParamNames,
                        assocNames: assocNames
                    )
                    try LilaTypeChecker.validateAnnotations(
                        annotations,
                        context: "typespec method '\(name)'",
                        isMutating: isMutating,
                        allowLifetime: true,
                        allowForbidSideEffects: true
                    )
                    let resTypeParams = try resolveTypeParams(
                        typeParams,
                        enclosingTypeParamNames: typeParamNames,
                        assocNames: assocNames,
                        ctx: ctx
                    )
                    let memberTypeParamNames = typeParamNames.union(resTypeParams.map(\.name))
                    let contextDesc = "typespec method '\(name)'"
                    var seenP = Set<String>()
                    let resParams = try params.map { p in
                        let pt = try resolveTypespecMemberParam(
                            p,
                            typeParamNames: memberTypeParamNames,
                            assocNames: assocNames,
                            contextDesc: contextDesc,
                            seen: &seenP,
                            ctx: ctx
                        )
                        return LilaParam(
                            name: p.name,
                            type: pt,
                            isTake: p.isTake,
                            isComptime: p.isComptime,
                            isMutable: p.isMutable,
                            isGenericTake: p.isTake && LilaTypeChecker.containsAnyTypeParam(pt, memberTypeParamNames)
                        )
                    }
                    let resRet = try resolveType(
                        ret, typeParamNames: memberTypeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                    )
                    try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: contextDesc)
                    return .method(
                        annotations: annotations,
                        isMutating: isMutating,
                        isConsuming: isConsuming,
                        name: name,
                        typeParams: resTypeParams,
                        params: resParams,
                        returnType: resRet,
                        defaultImpl: defaultImpl
                    )

                case .operatorReq(let annotations, let op, let params, let ret, let defaultImpl):
                    for param in params where param.isTake {
                        throw LilaCompileError.pointerError(
                            "typespec operator '\(op.rawValue)' cannot declare 'take' parameter '\(param.name)'; operator application cannot express explicit consumption"
                        )
                    }
                    let opKey = OperatorKey(op: op, arity: params.count)
                    guard seenOperators.insert(opKey).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: "operator \(op.rawValue)")
                    }
                    try LilaTypeChecker.validateAnnotations(
                        annotations,
                        context: "typespec operator '\(op.rawValue)'",
                        allowLifetime: true,
                        allowForbidSideEffects: true
                    )
                    let contextDesc = "typespec operator '\(op.rawValue)'"
                    var seenP = Set<String>()
                    let resParams = try params.map { p in
                        let pt = try resolveTypespecMemberParam(
                            p,
                            typeParamNames: typeParamNames,
                            assocNames: assocNames,
                            contextDesc: contextDesc,
                            seen: &seenP,
                            ctx: ctx
                        )
                        return LilaParam(
                            name: p.name,
                            type: pt,
                            isTake: p.isTake,
                            isComptime: p.isComptime,
                            isMutable: p.isMutable
                        )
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
                    try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: contextDesc)
                    return .operatorReq(annotations: annotations, op: op, params: resParams, returnType: resRet, defaultImpl: defaultImpl)

                case .staticConstant(let name, let type):
                    guard seenMembers.insert(name).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                    }
                    let resType = try resolveType(
                        type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                    )
                    if resType == .void {
                        throw LilaCompileError.voidVariable(name)
                    }
                    try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resType, contextDesc: "static constant '\(name)'")
                    return .staticConstant(name: name, type: resType)

                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, let defaultImpl):
                    guard seenMembers.insert(name).inserted else {
                        throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                    }
                    try LilaTypeChecker.validateTypespecMethodTypeParamNames(
                        typeParams,
                        enclosingTypeParamNames: typeParamNames,
                        assocNames: assocNames
                    )
                    try LilaTypeChecker.validateAnnotations(
                        annotations,
                        context: "typespec static method '\(name)'",
                        allowLifetime: true,
                        allowForbidSideEffects: true
                    )
                    let resTypeParams = try resolveTypeParams(
                        typeParams,
                        enclosingTypeParamNames: typeParamNames,
                        assocNames: assocNames,
                        ctx: ctx
                    )
                    let memberTypeParamNames = typeParamNames.union(resTypeParams.map(\.name))
                    let contextDesc = "typespec static method '\(name)'"
                    var seenP = Set<String>()
                    let resParams = try params.map { p in
                        let pt = try resolveTypespecMemberParam(
                            p,
                            typeParamNames: memberTypeParamNames,
                            assocNames: assocNames,
                            contextDesc: contextDesc,
                            seen: &seenP,
                            ctx: ctx
                        )
                        return LilaParam(
                            name: p.name,
                            type: pt,
                            isTake: p.isTake,
                            isComptime: p.isComptime,
                            isMutable: p.isMutable,
                            isGenericTake: p.isTake && LilaTypeChecker.containsAnyTypeParam(pt, memberTypeParamNames)
                        )
                    }
                    let resRet = try resolveType(
                        ret, typeParamNames: memberTypeParamNames, assocNames: assocNames, allowSelf: true, ctx: ctx
                    )
                    try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: contextDesc)
                    return .staticMethod(
                        annotations: annotations,
                        name: name,
                        typeParams: resTypeParams,
                        params: resParams,
                        returnType: resRet,
                        defaultImpl: defaultImpl
                    )
                }
            }
            return resolvedMembers
        }

        private func resolveTypespecMemberParam(
            _ param: LilaParam,
            typeParamNames: Set<String>,
            assocNames: Set<String>,
            contextDesc: String,
            seen: inout Set<String>,
            ctx: CheckContext
        ) throws -> LilaType {
            guard seen.insert(param.name).inserted else {
                throw LilaCompileError.duplicateParameter(param.name)
            }
            let pt = try resolveType(
                param.type,
                typeParamNames: typeParamNames,
                assocNames: assocNames,
                allowSelf: true,
                ctx: ctx
            )
            if pt == .void {
                throw LilaCompileError.voidVariable(param.name)
            }
            try LilaTypeChecker.forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: contextDesc)
            return pt
        }

        func resolveTypeParams(
            _ rawParams: [LilaTypeParam],
            enclosingTypeParamNames: Set<String> = [],
            assocNames: Set<String> = [],
            ctx: CheckContext
        ) throws -> [LilaTypeParam] {
            var seen = Set<String>()
            // Register every type parameter before resolving constraints so each
            // constraint may reference sibling parameters regardless of order.
            let allNames = Set(rawParams.map(\.name))
                .union(enclosingTypeParamNames)
                .union(ctx.callable.activeTypeParams.keys)
            return try rawParams.map { tp in
                guard seen.insert(tp.name).inserted else {
                    throw LilaCompileError.duplicateTypeParameter(tp.name)
                }
                switch tp.kind {
                case .type:
                    break
                case .comptimeValue(let declared):
                    let rt = try resolveType(declared, typeParamNames: allNames, assocNames: assocNames, ctx: ctx)
                    guard rt.isInteger || rt == .bool || rt == .string else {
                        throw LilaCompileError.invalidComptimeParameter(
                            name: tp.name,
                            reason: "compile-time value parameters must have an integer, Bool, or String type, found '\(rt.descriptionName)'"
                        )
                    }
                    return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
                case .comptimeFunction(let declared):
                    let rt = try resolveType(declared, typeParamNames: allNames, assocNames: assocNames, ctx: ctx)
                    return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
                }
                let resConstraint = try tp.constraint.map {
                    try resolveTypespecExpr($0, typeParamNames: allNames, allowBehavioral: false, assocNames: assocNames, ctx: ctx)
                }
                return LilaTypeParam(name: tp.name, constraint: resConstraint, allowsLocal: tp.allowsLocal)
            }
        }

        private func resolveRawAliasTargetSymbol(
            name: String,
            aliasTarget: String,
            allowUnappliedGeneric: Bool,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol {
            if let cached = resolvedAliases[name] {
                return cached
            }
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            let resolved = try resolveSymbolName(
                aliasTarget,
                originatingAlias: name,
                allowUnappliedGeneric: allowUnappliedGeneric,
                ctx: ctx
            )
            resolvedAliases[name] = resolved
            return resolved
        }

        private func resolveRawAliasTypeSymbol(
            name: String,
            rawAliasType: LilaType,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol {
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
                params: [],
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

        private func resolveRawNewtypeSymbol(
            name: String,
            rawNt: RawNewtypeDecl,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol {
            if resolvedNewtypes[name] != nil {
                return .type(.custom(name))
            }
            visiting.append((name, .newtype))
            defer { visiting.removeLast() }
            let resolvedUnderlying: LilaType
            do {
                resolvedUnderlying = try resolveType(rawNt.underlyingType, ctx: ctx)
            } catch let error as LilaCompileError {
                if case .unresolvedAliasTarget(_, let target) = error.kind {
                    throw LilaCompileError.undefinedType(target)
                }
                if case .invalidAliasTarget(_, let target, _) = error.kind {
                    throw LilaCompileError.undefinedType(target)
                }
                throw error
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

        private func resolveRawTypespecSymbol(
            name: String,
            rawSpec: RawTypespecDecl,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol {
            if resolvedTypespecs[name] != nil {
                return .typespec(name)
            }
            visiting.append((name, .typespec))
            defer { visiting.removeLast() }

            let resolvedParams = try resolveTypeParams(rawSpec.typeParams, ctx: ctx)
            let paramNames = Set(resolvedParams.map(\.name)).union(ctx.callable.activeTypeParams.keys)

            let resolvedPermitted: Set<String>? = try rawSpec.permittedTypes.map { permitted -> Set<String> in
                var set = Set<String>()
                for pName in permitted {
                    let resolvedPerm = try resolveType(LilaType(name: pName), allowUnappliedGeneric: true, ctx: ctx)
                    if let base = LilaTypeChecker.baseTypeName(of: resolvedPerm) {
                        set.insert(base)
                    } else {
                        set.insert(pName)
                    }
                }
                return set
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

        private func resolveCommittedScopeSymbol(
            name: String,
            originatingAlias: String?,
            allowUnappliedGeneric: Bool,
            ctx: CheckContext
        ) throws -> ResolvedScopeSymbol? {
            for scope in ctx.program.env.scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name, expected: ga.typeParams.count, actual: 0
                    )
                }
                if scope.variables[name] != nil {
                    throw valueReferenceAsTypeError(name: name, originatingAlias: originatingAlias)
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
                    try requireNoUnappliedGeneric(
                        st.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                    )
                    return .type(.custom(name))
                }
                if let obj = scope.objects[name] {
                    try requireNoUnappliedGeneric(
                        obj.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                    )
                    return .type(.custom(name))
                }
                if let u = scope.unions[name] {
                    try requireNoUnappliedGeneric(
                        u.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                    )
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
            if let st = ctx.program.env.instantiatedStructs[name], st.callableInfo != nil {
                return .type(.custom(name))
            }
            return nil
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
                return try resolveRawAliasTargetSymbol(
                    name: name,
                    aliasTarget: aliasTarget,
                    allowUnappliedGeneric: allowUnappliedGeneric,
                    ctx: ctx
                )
            }

            if let rawAliasType = raw.aliasTypes[name] {
                return try resolveRawAliasTypeSymbol(
                    name: name, rawAliasType: rawAliasType, ctx: ctx
                )
            }

            if let rawNt = raw.newtypes[name] {
                return try resolveRawNewtypeSymbol(name: name, rawNt: rawNt, ctx: ctx)
            }

            if let rawSpec = raw.typespecs[name] {
                return try resolveRawTypespecSymbol(name: name, rawSpec: rawSpec, ctx: ctx)
            }

            if let st = raw.structs[name] {
                try requireNoUnappliedGeneric(
                    st.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .type(.custom(name))
            }
            if let obj = raw.objects[name] {
                try requireNoUnappliedGeneric(
                    obj.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .type(.custom(name))
            }
            if let u = raw.unions[name] {
                try requireNoUnappliedGeneric(
                    u.typeParams, name: name, allowUnappliedGeneric: allowUnappliedGeneric
                )
                return .type(.custom(name))
            }

            if raw.funcs[name] != nil {
                return .localRawFunction(name: name)
            }

            if raw.varNames.contains(name) {
                throw valueReferenceAsTypeError(name: name, originatingAlias: originatingAlias)
            }

            if ctx.callable.activeTypeParams.keys.contains(name) {
                if LilaTypeChecker.comptimeParamType(name, ctx: ctx) != nil {
                    throw valueReferenceAsTypeError(name: name, originatingAlias: originatingAlias)
                }
                return .type(.custom(name))
            }

            if ctx.callable.associatedTypes[name] != nil {
                return .type(.associated(base: .selfType, member: name))
            }

            if let resolved = try resolveCommittedScopeSymbol(
                name: name,
                originatingAlias: originatingAlias,
                allowUnappliedGeneric: allowUnappliedGeneric,
                ctx: ctx
            ) {
                return resolved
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
