// ReflectMetadata.swift
//
// Immutable compile-time reflection metadata snapshot exported from `LilaTypeEnv`.
// Decouples `ComptimeVMHost` from live type-checker environments.

import Foundation

public struct ReflectStructMeta: Equatable, Sendable {
    public let name: String
    public let isLocal: Bool
    public let typeParams: [LilaTypeParam]
    public let fields: [LilaStructField]
    public let hasDeinit: Bool

    public init(
        name: String,
        isLocal: Bool = false,
        typeParams: [LilaTypeParam] = [],
        fields: [LilaStructField],
        hasDeinit: Bool = false
    ) {
        self.name = name
        self.isLocal = isLocal
        self.typeParams = typeParams
        self.fields = fields
        self.hasDeinit = hasDeinit
    }
}

public struct ReflectObjectFieldMeta: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let isMutable: Bool
    public let visibility: LilaVisibility

    public init(
        name: String,
        type: LilaType,
        isMutable: Bool,
        visibility: LilaVisibility
    ) {
        self.name = name
        self.type = type
        self.isMutable = isMutable
        self.visibility = visibility
    }
}

public struct ReflectObjectMeta: Equatable, Sendable {
    public let name: String
    public let isLocal: Bool
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public let typeParams: [LilaTypeParam]
    public let fields: [ReflectObjectFieldMeta]
    public let hasDeinit: Bool
    public let annotations: LilaAnnotations

    public init(
        name: String,
        isLocal: Bool = false,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        typeParams: [LilaTypeParam] = [],
        fields: [ReflectObjectFieldMeta],
        hasDeinit: Bool = false,
        annotations: LilaAnnotations = .empty
    ) {
        self.name = name
        self.isLocal = isLocal
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.typeParams = typeParams
        self.fields = fields
        self.hasDeinit = hasDeinit
        self.annotations = annotations
    }
}

public struct ReflectUnionVariantMeta: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]

    public init(name: String, fields: [LilaStructField] = []) {
        self.name = name
        self.fields = fields
    }
}

public struct ReflectUnionMeta: Equatable, Sendable {
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let variants: [ReflectUnionVariantMeta]

    public init(
        name: String,
        typeParams: [LilaTypeParam] = [],
        variants: [ReflectUnionVariantMeta]
    ) {
        self.name = name
        self.typeParams = typeParams
        self.variants = variants
    }
}

public struct ReflectNewtypeMeta: Equatable, Sendable {
    public let name: String
    public let immediateUnderlying: LilaType
    public let baseRuntimeType: LilaType

    public init(
        name: String,
        immediateUnderlying: LilaType,
        baseRuntimeType: LilaType
    ) {
        self.name = name
        self.immediateUnderlying = immediateUnderlying
        self.baseRuntimeType = baseRuntimeType
    }
}

public struct ReflectFunctionMeta: Equatable, Sendable {
    public let canonicalName: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let annotations: LilaAnnotations
    public let effectiveEffects: LilaEffectSet

    public init(
        canonicalName: String,
        params: [LilaParam],
        returnType: LilaType,
        annotations: LilaAnnotations = .empty,
        effectiveEffects: LilaEffectSet = .none
    ) {
        self.canonicalName = canonicalName
        self.params = params
        self.returnType = returnType
        self.annotations = annotations
        self.effectiveEffects = effectiveEffects
    }
}

public struct ReflectMetadataTable: Equatable, Sendable {
    public let structs: [String: ReflectStructMeta]
    public let objects: [String: ReflectObjectMeta]
    public let unions: [String: ReflectUnionMeta]
    public let newtypes: [String: ReflectNewtypeMeta]
    public let typeAliases: [String: LilaType]
    public let functions: [String: ReflectFunctionMeta]
    private let functionsByCanonical: [String: ReflectFunctionMeta]

    public init(
        structs: [String: ReflectStructMeta] = [:],
        objects: [String: ReflectObjectMeta] = [:],
        unions: [String: ReflectUnionMeta] = [:],
        newtypes: [String: ReflectNewtypeMeta] = [:],
        typeAliases: [String: LilaType] = [:],
        functions: [String: ReflectFunctionMeta] = [:],
        functionsByCanonical: [String: ReflectFunctionMeta]? = nil
    ) {
        self.structs = structs
        self.objects = objects
        self.unions = unions
        self.newtypes = newtypes
        self.typeAliases = typeAliases
        self.functions = functions
        if let functionsByCanonical {
            self.functionsByCanonical = functionsByCanonical
        } else {
            var canonicalLookup: [String: ReflectFunctionMeta] = [:]
            for key in functions.keys.sorted() {
                guard let meta = functions[key] else { continue }
                canonicalLookup[key] = meta
                canonicalLookup[meta.canonicalName] = meta
            }
            self.functionsByCanonical = canonicalLookup
        }
    }

    public func lookupStruct(_ name: String) -> ReflectStructMeta? {
        structs[name]
    }

    public func lookupObject(_ name: String) -> ReflectObjectMeta? {
        objects[name]
    }

    public func lookupUnion(_ name: String) -> ReflectUnionMeta? {
        unions[name]
    }

    public func lookupNewtype(_ name: String) -> ReflectNewtypeMeta? {
        newtypes[name]
    }

    public func lookupTypeAlias(_ name: String) -> LilaType? {
        typeAliases[name]
    }

    public func lookupFunctionByCanonical(_ name: String) -> ReflectFunctionMeta? {
        functionsByCanonical[name]
    }

    public func eraseToRuntimeType(_ type: LilaType) -> LilaType {
        switch type {
        case .custom(let name):
            if let nt = newtypes[name] {
                return eraseToRuntimeType(nt.baseRuntimeType)
            }
            return type
        case .generic:
            return .custom(LilaTypeChecker.mangleType(type))
        case .buffer(let elem):
            return .buffer(eraseToRuntimeType(elem))
        case .pointer(let kind, let pointee):
            return .pointer(kind, eraseToRuntimeType(pointee))
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: eraseToRuntimeType(returnType),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: eraseToRuntimeType(returnType))
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .function, .constant,
             .reflectDescriptor, .localComposite, .inferred:
            return type
        }
    }

    public func containsLocalType(_ type: LilaType) -> Bool {
        LilaTypeChecker.containsLocalType(type, source: .reflect(self))
    }

    public func satisfiesNoDeinit(_ type: LilaType) -> Bool {
        LilaTypeChecker.satisfiesNoDeinit(type, source: .reflect(self))
    }

    public func isFrozenType(_ type: LilaType) -> Bool {
        LilaTypeChecker.isFrozenType(type, source: .reflect(self))
    }

    /// Mirrors `LilaTypeChecker.resolveNominalInfo` against this snapshot only
    /// (no live environment or active type parameters).
    func resolveNominalInfo(
        _ type: LilaType,
        includeFields: Bool = true
    ) -> LilaTypeChecker.ResolvedNominalInfo? {
        switch type {
        case .custom(let name):
            return resolveCustomNominalInfo(name, includeFields: includeFields)
        case .generic(let baseName, let args):
            return resolveGenericNominalInfo(
                type,
                baseName: baseName,
                args: args,
                includeFields: includeFields
            )
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .pointer, .associated, .function,
             .invocation, .threadHandle, .constant, .reflectDescriptor,
             .localComposite, .inferred:
            return nil
        }
    }
}

private extension ReflectMetadataTable {
    func resolveCustomNominalInfo(
        _ name: String,
        includeFields: Bool
    ) -> LilaTypeChecker.ResolvedNominalInfo? {
        if let aliasT = typeAliases[name] {
            return .alias(aliasT)
        }
        if let nt = newtypes[name] {
            return .newtype(immediateUnderlying: nt.immediateUnderlying, baseRuntimeType: nt.baseRuntimeType)
        }
        if let obj = objects[name] {
            return makeNominalInfo(
                kind: .object,
                name: name,
                isLocal: obj.isLocal,
                isIsolated: obj.isIsolated,
                isSynchronized: obj.isSynchronized,
                hasDeinit: obj.hasDeinit,
                fieldTypes: includeFields ? obj.fields.map(\.type) : []
            )
        }
        if let st = structs[name] {
            return makeNominalInfo(
                kind: .struct,
                name: name,
                isLocal: st.isLocal,
                isIsolated: false,
                isSynchronized: false,
                hasDeinit: st.hasDeinit,
                fieldTypes: includeFields ? st.fields.map(\.type) : []
            )
        }
        if let u = unions[name] {
            return makeUnionNominalInfo(
                u,
                name: name,
                fieldTypes: includeFields ? unionFieldTypes(u) : []
            )
        }
        return nil
    }

    func resolveGenericNominalInfo(
        _ type: LilaType,
        baseName: String,
        args: [LilaType],
        includeFields: Bool
    ) -> LilaTypeChecker.ResolvedNominalInfo? {
        // Prefer the generic declaration by base name and substitute its type
        // parameters; fall back to pre-instantiated entries keyed by mangled name,
        // whose fields are already concrete.
        if let obj = objects[baseName] {
            return makeNominalInfo(
                kind: .object,
                name: baseName,
                isLocal: obj.isLocal,
                isIsolated: obj.isIsolated,
                isSynchronized: obj.isSynchronized,
                hasDeinit: obj.hasDeinit,
                fieldTypes: substitutedFields(
                    obj.typeParams,
                    fields: obj.fields.map(\.type),
                    args: args,
                    selfType: type,
                    includeFields: includeFields
                )
            )
        }
        if let st = structs[baseName] {
            return makeNominalInfo(
                kind: .struct,
                name: baseName,
                isLocal: st.isLocal,
                isIsolated: false,
                isSynchronized: false,
                hasDeinit: st.hasDeinit,
                fieldTypes: substitutedFields(
                    st.typeParams,
                    fields: st.fields.map(\.type),
                    args: args,
                    selfType: type,
                    includeFields: includeFields
                )
            )
        }
        if let u = unions[baseName] {
            return makeUnionNominalInfo(
                u,
                name: baseName,
                fieldTypes: substitutedFields(
                    u.typeParams,
                    fields: unionFieldTypes(u),
                    args: args,
                    selfType: type,
                    includeFields: includeFields
                )
            )
        }

        let mangled = LilaTypeChecker.mangleType(type)
        if let obj = objects[mangled] {
            return makeNominalInfo(
                kind: .object,
                name: baseName,
                isLocal: obj.isLocal,
                isIsolated: obj.isIsolated,
                isSynchronized: obj.isSynchronized,
                hasDeinit: obj.hasDeinit,
                fieldTypes: includeFields ? obj.fields.map(\.type) : []
            )
        }
        if let st = structs[mangled] {
            return makeNominalInfo(
                kind: .struct,
                name: baseName,
                isLocal: st.isLocal,
                isIsolated: false,
                isSynchronized: false,
                hasDeinit: st.hasDeinit,
                fieldTypes: includeFields ? st.fields.map(\.type) : []
            )
        }
        if let u = unions[mangled] {
            return makeUnionNominalInfo(
                u,
                name: baseName,
                fieldTypes: includeFields ? unionFieldTypes(u) : []
            )
        }
        return nil
    }

    func makeNominalInfo(
        kind: LilaTypeChecker.NominalKind,
        name: String,
        isLocal: Bool,
        isIsolated: Bool,
        isSynchronized: Bool,
        hasDeinit: Bool,
        fieldTypes: [LilaType]
    ) -> LilaTypeChecker.ResolvedNominalInfo {
        .nominal(
            flags: LilaTypeChecker.NominalTypeFlags(
                kind: kind,
                name: name,
                isLocal: isLocal,
                isIsolated: isIsolated,
                isSynchronized: isSynchronized,
                hasDeinit: hasDeinit
            ),
            fieldTypes: fieldTypes
        )
    }

    func makeUnionNominalInfo(
        _ meta: ReflectUnionMeta,
        name: String,
        fieldTypes: [LilaType]
    ) -> LilaTypeChecker.ResolvedNominalInfo {
        makeNominalInfo(
            kind: .union,
            name: name,
            isLocal: false,
            isIsolated: false,
            isSynchronized: false,
            hasDeinit: false,
            fieldTypes: fieldTypes
        )
    }

    func unionFieldTypes(_ meta: ReflectUnionMeta) -> [LilaType] {
        meta.variants.flatMap { $0.fields.map(\.type) }
    }

    func substitutedFields(
        _ typeParams: [LilaTypeParam],
        fields: [LilaType],
        args: [LilaType],
        selfType: LilaType,
        includeFields: Bool
    ) -> [LilaType] {
        guard includeFields else { return [] }
        let subMap = LilaTypeChecker.typeParamSubstitutionMap(typeParams, args: args)
        return fields.map { LilaTypeChecker.substituteTypeRaw($0, map: subMap, selfType: selfType) }
    }
}

extension LilaTypeEnv {
    public func exportReflectMetadata() -> ReflectMetadataTable {
        var structs: [String: ReflectStructMeta] = [:]
        var objects: [String: ReflectObjectMeta] = [:]
        var unions: [String: ReflectUnionMeta] = [:]
        var newtypes: [String: ReflectNewtypeMeta] = [:]
        var typeAliases: [String: LilaType] = [:]
        var functionsByCanonical: [String: ReflectFunctionMeta] = [:]
        var functionsByKey: [String: ReflectFunctionMeta] = [:]
        var canonicalByFunctionKey: [String: String] = [:]

        func removeFunctionKey(_ name: String) {
            guard let canonical = canonicalByFunctionKey.removeValue(forKey: name) else {
                return
            }
            functionsByKey.removeValue(forKey: name)
            if !canonicalByFunctionKey.values.contains(canonical) {
                functionsByCanonical.removeValue(forKey: canonical)
            }
        }

        func setFunction(_ name: String, _ meta: ReflectFunctionMeta) {
            if canonicalByFunctionKey[name] != nil {
                removeFunctionKey(name)
            }
            functionsByKey[name] = meta
            canonicalByFunctionKey[name] = meta.canonicalName
            functionsByCanonical[meta.canonicalName] = meta
        }

        func clearDeclarationNamed(_ name: String) {
            structs.removeValue(forKey: name)
            objects.removeValue(forKey: name)
            unions.removeValue(forKey: name)
            newtypes.removeValue(forKey: name)
            typeAliases.removeValue(forKey: name)
            removeFunctionKey(name)
        }

        func makeStructMeta(_ s: CheckedStructDef) -> ReflectStructMeta {
            ReflectStructMeta(
                name: s.name,
                isLocal: s.isLocal,
                typeParams: s.typeParams,
                fields: s.fields,
                hasDeinit: s.deinitBody != nil
            )
        }

        func makeObjectMeta(_ o: CheckedObjectDef) -> ReflectObjectMeta {
            ReflectObjectMeta(
                name: o.name,
                isLocal: o.isLocal,
                isSynchronized: o.isSynchronized,
                isIsolated: o.isIsolated,
                typeParams: o.typeParams,
                fields: o.fields.map {
                    ReflectObjectFieldMeta(
                        name: $0.name,
                        type: $0.type,
                        isMutable: $0.isMutable,
                        visibility: $0.visibility
                    )
                },
                hasDeinit: o.deinitDecl != nil,
                annotations: o.annotations
            )
        }

        func makeUnionMeta(_ u: CheckedUnionDef) -> ReflectUnionMeta {
            ReflectUnionMeta(
                name: u.name,
                typeParams: u.typeParams,
                variants: u.variants.map {
                    ReflectUnionVariantMeta(name: $0.name, fields: $0.fields)
                }
            )
        }

        func makeNewtypeMeta(_ n: CheckedNewtypeDef) -> ReflectNewtypeMeta {
            ReflectNewtypeMeta(
                name: n.name,
                immediateUnderlying: n.immediateUnderlying,
                baseRuntimeType: n.baseRuntimeType
            )
        }

        func makeFuncMeta(_ f: CheckedFunctionSig) -> ReflectFunctionMeta {
            ReflectFunctionMeta(
                canonicalName: f.canonicalName,
                params: f.params,
                returnType: f.returnType,
                annotations: f.annotations,
                effectiveEffects: LilaTypeChecker.effectiveEffects(for: f)
            )
        }

        // Later scopes shadow earlier declarations in the nominal/alias tables.
        for scope in scopes {
            var declaredNames = Set<String>()
            declaredNames.formUnion(scope.functions.keys)
            declaredNames.formUnion(scope.functionAliases.keys)
            declaredNames.formUnion(scope.structs.keys)
            declaredNames.formUnion(scope.unions.keys)
            declaredNames.formUnion(scope.objects.keys)
            declaredNames.formUnion(scope.newtypes.keys)
            declaredNames.formUnion(scope.typeAliases.keys)
            declaredNames.formUnion(scope.typespecs.keys)
            declaredNames.formUnion(scope.typespecAliases.keys)
            declaredNames.formUnion(scope.genericAliases.keys)
            declaredNames.formUnion(scope.genericFunctionAliases.keys)
            for name in declaredNames.sorted() {
                clearDeclarationNamed(name)
            }

            for (name, s) in scope.structs { structs[name] = makeStructMeta(s) }
            for (name, o) in scope.objects { objects[name] = makeObjectMeta(o) }
            for (name, u) in scope.unions { unions[name] = makeUnionMeta(u) }
            for (name, n) in scope.newtypes { newtypes[name] = makeNewtypeMeta(n) }
            for (name, t) in scope.typeAliases { typeAliases[name] = t }

            for name in scope.functions.keys.sorted() {
                guard let f = scope.functions[name] else { continue }
                let meta = makeFuncMeta(f)
                setFunction(name, meta)
            }
            for name in scope.functionAliases.keys.sorted() {
                guard let f = scope.functionAliases[name] else { continue }
                // The alias metadata carries the target function's canonical name,
                // so canonical lookup resolves the underlying function explicitly.
                setFunction(name, makeFuncMeta(f))
            }
        }

        for (name, n) in persistedNewtypes { newtypes[name] = makeNewtypeMeta(n) }
        for (name, s) in instantiatedStructs { structs[name] = makeStructMeta(s) }
        for (name, o) in instantiatedObjects { objects[name] = makeObjectMeta(o) }
        for (name, u) in instantiatedUnions { unions[name] = makeUnionMeta(u) }

        // Comptime and instantiated signatures take precedence over declared
        // and canonical entries, while canonical lookup remains its own table.
        for name in comptimeFunctions.keys.sorted() {
            guard let f = comptimeFunctions[name] else { continue }
            let meta = makeFuncMeta(f)
            functionsByCanonical[name] = meta
            if f.canonicalName != name {
                functionsByCanonical[f.canonicalName] = meta
            }
        }
        for name in instantiatedFunctions.keys.sorted() {
            guard let f = instantiatedFunctions[name] else { continue }
            let meta = makeFuncMeta(f)
            functionsByCanonical[name] = meta
            if f.canonicalName != name {
                functionsByCanonical[f.canonicalName] = meta
            }
        }

        return ReflectMetadataTable(
            structs: structs,
            objects: objects,
            unions: unions,
            newtypes: newtypes,
            typeAliases: typeAliases,
            functions: functionsByKey,
            functionsByCanonical: functionsByCanonical
        )
    }
}
