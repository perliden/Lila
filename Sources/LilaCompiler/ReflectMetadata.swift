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

    public init(
        structs: [String: ReflectStructMeta] = [:],
        objects: [String: ReflectObjectMeta] = [:],
        unions: [String: ReflectUnionMeta] = [:],
        newtypes: [String: ReflectNewtypeMeta] = [:],
        typeAliases: [String: LilaType] = [:],
        functions: [String: ReflectFunctionMeta] = [:]
    ) {
        self.structs = structs
        self.objects = objects
        self.unions = unions
        self.newtypes = newtypes
        self.typeAliases = typeAliases
        self.functions = functions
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
        functions[name]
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
        default:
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

    func resolveNominalInfo(
        _ type: LilaType,
        includeFields: Bool = true
    ) -> LilaTypeChecker.ResolvedNominalInfo? {
        switch type {
        case .custom(let name):
            if let aliasT = typeAliases[name] {
                return .alias(aliasT)
            }
            if let nt = newtypes[name] {
                return .newtype(immediateUnderlying: nt.immediateUnderlying, baseRuntimeType: nt.baseRuntimeType)
            }
            if let obj = objects[name] {
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .object,
                        name: name,
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.hasDeinit
                    ),
                    fieldTypes: includeFields ? obj.fields.map(\.type) : []
                )
            }
            if let st = structs[name] {
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .struct,
                        name: name,
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.hasDeinit
                    ),
                    fieldTypes: includeFields ? st.fields.map(\.type) : []
                )
            }
            if let u = unions[name] {
                let fields: [LilaType] = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .union,
                        name: name,
                        isLocal: false,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: false
                    ),
                    fieldTypes: fields
                )
            }
            return nil

        case .generic(let baseName, let args):
            let mangled = LilaTypeChecker.mangleType(type)
            if let obj = objects[baseName] {
                let fields: [LilaType]
                if includeFields {
                    let subMap = LilaTypeChecker.typeParamSubstitutionMap(obj.typeParams, args: args)
                    fields = obj.fields.map { LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: type) }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .object,
                        name: baseName,
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.hasDeinit
                    ),
                    fieldTypes: fields
                )
            }
            if let st = structs[baseName] {
                let fields: [LilaType]
                if includeFields {
                    let subMap = LilaTypeChecker.typeParamSubstitutionMap(st.typeParams, args: args)
                    fields = st.fields.map { LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: type) }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .struct,
                        name: baseName,
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.hasDeinit
                    ),
                    fieldTypes: fields
                )
            }
            if let u = unions[baseName] {
                let fields: [LilaType]
                if includeFields {
                    let subMap = LilaTypeChecker.typeParamSubstitutionMap(u.typeParams, args: args)
                    fields = u.variants.flatMap { v in
                        v.fields.map { LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: type) }
                    }
                } else {
                    fields = []
                }
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .union,
                        name: baseName,
                        isLocal: false,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: false
                    ),
                    fieldTypes: fields
                )
            }
            if let obj = objects[mangled] {
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .object,
                        name: baseName,
                        isLocal: obj.isLocal,
                        isIsolated: obj.isIsolated,
                        isSynchronized: obj.isSynchronized,
                        hasDeinit: obj.hasDeinit
                    ),
                    fieldTypes: includeFields ? obj.fields.map(\.type) : []
                )
            }
            if let st = structs[mangled] {
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .struct,
                        name: baseName,
                        isLocal: st.isLocal,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: st.hasDeinit
                    ),
                    fieldTypes: includeFields ? st.fields.map(\.type) : []
                )
            }
            if let u = unions[mangled] {
                let fields: [LilaType] = includeFields ? u.variants.flatMap { $0.fields.map(\.type) } : []
                return .nominal(
                    flags: LilaTypeChecker.NominalTypeFlags(
                        kind: .union,
                        name: baseName,
                        isLocal: false,
                        isIsolated: false,
                        isSynchronized: false,
                        hasDeinit: false
                    ),
                    fieldTypes: fields
                )
            }
            return nil

        default:
            return nil
        }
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

        func clearDeclarationNamed(_ name: String) {
            structs.removeValue(forKey: name)
            objects.removeValue(forKey: name)
            unions.removeValue(forKey: name)
            newtypes.removeValue(forKey: name)
            typeAliases.removeValue(forKey: name)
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
            for name in declaredNames {
                clearDeclarationNamed(name)
            }

            for (name, s) in scope.structs { structs[name] = makeStructMeta(s) }
            for (name, o) in scope.objects { objects[name] = makeObjectMeta(o) }
            for (name, u) in scope.unions { unions[name] = makeUnionMeta(u) }
            for (name, n) in scope.newtypes { newtypes[name] = makeNewtypeMeta(n) }
            for (name, t) in scope.typeAliases { typeAliases[name] = t }

            for (name, f) in scope.functions {
                let meta = makeFuncMeta(f)
                functionsByKey[name] = meta
                functionsByCanonical[f.canonicalName] = meta
            }
            for (name, f) in scope.functionAliases {
                functionsByKey[name] = makeFuncMeta(f)
            }
        }

        for (name, n) in persistedNewtypes { newtypes[name] = makeNewtypeMeta(n) }
        for (name, s) in instantiatedStructs { structs[name] = makeStructMeta(s) }
        for (name, o) in instantiatedObjects { objects[name] = makeObjectMeta(o) }
        for (name, u) in instantiatedUnions { unions[name] = makeUnionMeta(u) }

        var functions = functionsByCanonical
        for (name, meta) in functionsByKey {
            functions[name] = meta
        }
        for (name, f) in comptimeFunctions {
            functions[name] = makeFuncMeta(f)
        }
        for (name, f) in instantiatedFunctions {
            functions[name] = makeFuncMeta(f)
        }

        return ReflectMetadataTable(
            structs: structs,
            objects: objects,
            unions: unions,
            newtypes: newtypes,
            typeAliases: typeAliases,
            functions: functions
        )
    }
}
