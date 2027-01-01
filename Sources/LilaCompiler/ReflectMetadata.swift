// ReflectMetadata.swift
//
// Immutable compile-time reflection metadata snapshot exported from `LilaTypeEnv`.
// Decouples `ComptimeVMHost` from live type-checker environments.

import Foundation

public struct ReflectUnboxedCallableMeta: Equatable, Sendable {
    public let kind: UnboxedCallableKind
    public let tier: CallableTier
    public let effects: LilaEffectSet
    public let annotations: LilaAnnotations
    public let captureFieldMutabilities: [Bool]

    public init(
        kind: UnboxedCallableKind,
        tier: CallableTier = .call,
        effects: LilaEffectSet,
        annotations: LilaAnnotations = .empty,
        captureFieldMutabilities: [Bool] = []
    ) {
        self.kind = kind
        self.tier = tier
        self.effects = effects
        self.annotations = annotations
        self.captureFieldMutabilities = captureFieldMutabilities
    }
}

public struct ReflectStructMeta: Equatable, Sendable {
    public let name: String
    public let isLocal: Bool
    public let typeParams: [LilaTypeParam]
    public let fields: [LilaStructField]
    public let hasDeinit: Bool
    public let deinitEffects: LilaEffectSet
    public let callableInfo: ReflectUnboxedCallableMeta?

    public init(
        name: String,
        isLocal: Bool = false,
        typeParams: [LilaTypeParam] = [],
        fields: [LilaStructField],
        hasDeinit: Bool = false,
        deinitEffects: LilaEffectSet = .pure,
        callableInfo: ReflectUnboxedCallableMeta? = nil
    ) {
        self.name = name
        self.isLocal = isLocal
        self.typeParams = typeParams
        self.fields = fields
        self.hasDeinit = hasDeinit
        self.deinitEffects = deinitEffects
        self.callableInfo = callableInfo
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
    public let deinitEffects: LilaEffectSet
    public let annotations: LilaAnnotations

    public init(
        name: String,
        isLocal: Bool = false,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        typeParams: [LilaTypeParam] = [],
        fields: [ReflectObjectFieldMeta],
        hasDeinit: Bool = false,
        deinitEffects: LilaEffectSet = .pure,
        annotations: LilaAnnotations = .empty
    ) {
        self.name = name
        self.isLocal = isLocal
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.typeParams = typeParams
        self.fields = fields
        self.hasDeinit = hasDeinit
        self.deinitEffects = deinitEffects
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
    public let annotations: LilaAnnotations

    public init(
        name: String,
        typeParams: [LilaTypeParam] = [],
        variants: [ReflectUnionVariantMeta],
        annotations: LilaAnnotations = .empty
    ) {
        self.name = name
        self.typeParams = typeParams
        self.variants = variants
        self.annotations = annotations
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
        effectiveEffects: LilaEffectSet = .pure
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
        LilaTypeChecker.eraseToRuntimeType(type) { newtypes[$0]?.baseRuntimeType }
    }

    public func satisfiesEscapable(_ type: LilaType) -> Bool {
        LilaTypeChecker.satisfiesEscapable(type, source: .reflect(self))
    }

    public func satisfiesCopyable(_ type: LilaType) -> Bool {
        LilaTypeChecker.satisfiesCopyable(type, source: .reflect(self))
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

    /// Resolves nominal info through the shared live/reflect resolver against this snapshot.
    func resolveNominalInfo(
        _ type: LilaType,
        includeFields: Bool = true
    ) -> LilaTypeChecker.ResolvedNominalInfo? {
        LilaTypeChecker.resolveNominalInfo(
            type,
            source: .reflect(self),
            includeFields: includeFields
        )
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
                hasDeinit: s.deinitBody != nil,
                deinitEffects: s.deinitEffects,
                callableInfo: s.callableInfo.map {
                    ReflectUnboxedCallableMeta(
                        kind: $0.kind,
                        tier: $0.tier,
                        effects: $0.effects,
                        annotations: $0.annotations,
                        captureFieldMutabilities: $0.captureFieldMutabilities
                    )
                }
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
                deinitEffects: o.deinitDecl.map {
                    LilaTypeChecker.effectiveMemberEffects($0.annotations, on: o)
                } ?? .pure,
                annotations: o.annotations
            )
        }

        func makeUnionMeta(_ u: CheckedUnionDef) -> ReflectUnionMeta {
            ReflectUnionMeta(
                name: u.name,
                typeParams: u.typeParams,
                variants: u.variants.map {
                    ReflectUnionVariantMeta(name: $0.name, fields: $0.fields)
                },
                annotations: u.annotations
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
        for name in methodReferenceSignatures.keys.sorted() {
            guard let f = methodReferenceSignatures[name] else { continue }
            let meta = makeFuncMeta(f)
            functionsByCanonical[name] = meta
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
