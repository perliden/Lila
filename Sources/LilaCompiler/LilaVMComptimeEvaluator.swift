// LilaVMComptimeEvaluator.swift
//
// Pass 5 compile-time execution engine powered by LilaIRLowerer + LilaBytecodeCompiler + LilaVM (.comptime mode).
// Evaluates `comptime { ... }` blocks and folds `comptime <expr>` expressions into
// lowered constant AST nodes before runtime execution, enforcing step and recursion bounds.

import Foundation

// @unchecked Sendable: `reflectMetadata` is immutable after init and the mutable
// caller-context/sensitivity fields are lock-protected and module-internal.
public final class ComptimeVMHost: ComptimeVMHostProtocol, VMTypeMetadataAwareComptimeHost, ComptimeHostSensitivityObserving, @unchecked Sendable {
    private struct ReflectCallableInfo {
        let params: [VMReflectParamInfo]
        let returnType: LilaType
        let annotations: LilaAnnotations
        let effectiveEffects: LilaEffectSet
    }

    private struct ReflectEffectsInfo {
        let annotations: LilaAnnotations
        let effects: LilaEffectSet
    }

    private static let reflectSideEffectUnionName = BuiltinReflectUnionKind.sideEffect.name
    private static let reflectPointerAccessUnionName = BuiltinReflectUnionKind.pointerAccess.name

    public let reflectMetadata: ReflectMetadataTable
    private let callerContextLock = NSLock()
    private var storedCallerEffects: LilaEffectSet = .contained
    private var storedObservedHostSensitiveState = false

    var currentCallerEffects: LilaEffectSet {
        get {
            callerContextLock.lock()
            defer { callerContextLock.unlock() }
            return storedCallerEffects
        }
        set {
            callerContextLock.lock()
            defer { callerContextLock.unlock() }
            storedCallerEffects = newValue
        }
    }

    /// True once compile-time execution has run an intrinsic that can observe
    /// runtime host state or nondeterminism (host IO/env/time/random/fs/threads).
    var observedHostSensitiveState: Bool {
        callerContextLock.lock()
        defer { callerContextLock.unlock() }
        return storedObservedHostSensitiveState
    }

    func recordHostSensitiveStateObservation() {
        callerContextLock.lock()
        defer { callerContextLock.unlock() }
        storedObservedHostSensitiveState = true
    }

    public init(reflectMetadata: ReflectMetadataTable) {
        self.reflectMetadata = reflectMetadata
    }

    private func lookupMetadata<T>(_ type: LilaType, _ lookup: (String) -> T?) -> T? {
        if case .custom(let n) = type { return lookup(n) }
        if case .generic(let base, _) = type {
            return lookup(LilaTypeChecker.mangleType(type)) ?? lookup(base)
        }
        return nil
    }

    private func lookupObjectMeta(_ type: LilaType) -> ReflectObjectMeta? {
        lookupMetadata(type) { reflectMetadata.lookupObject($0) }
    }

    private func lookupStructMeta(_ type: LilaType) -> ReflectStructMeta? {
        lookupMetadata(type) { reflectMetadata.lookupStruct($0) }
    }

    private func lookupUnionMeta(_ type: LilaType) -> ReflectUnionMeta? {
        lookupMetadata(type) { reflectMetadata.lookupUnion($0) }
    }

    private func isArrayLikeType(_ type: LilaType, metadata: VMTypeMetadata) -> Bool {
        if case .buffer = type { return true }
        if case .moveRoot = type { return true }
        if case .generic(let base, _) = type {
            return base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray
        }
        if case .custom(let n) = type {
            return metadata.arrayElementTypeByLayoutName[n] != nil
        }
        return false
    }

    private func arrayElementType(_ type: LilaType, metadata: VMTypeMetadata) -> LilaType? {
        if case .buffer(let elem) = type { return elem }
        if case .moveRoot(let elem) = type { return elem }
        if case .generic(let base, let typeArgs) = type,
           base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray || base == LilaStdlibNames.moveSlice {
            return typeArgs.first
        }
        if case .custom(let n) = type {
            if let elem = metadata.arrayElementTypeByLayoutName[n] {
                return elem
            }
            if IRLayoutSpecialClassifier.matchesGenericName(n, base: LilaStdlibNames.moveSlice),
               let obj = lookupObjectMeta(type) {
                for field in obj.fields {
                    if case .moveRoot(let elem) = field.type {
                        return elem
                    }
                }
            }
        }
        return nil
    }

    private func makeParamInfo(name: String, type: LilaType, isMutable: Bool, isTake: Bool, isGenericTake: Bool = false) -> VMReflectParamInfo {
        let accessStr: String
        let pointerKind = type.pointerKind
        let isSinglePointer: Bool
        if case .single? = pointerKind { isSinglePointer = true } else { isSinglePointer = false }
        if isTake && (pointerKind == nil || isGenericTake) {
            accessStr = "take"
        } else if isSinglePointer {
            accessStr = isTake ? "single" : "value"
        } else {
            switch pointerKind {
            case .single?: accessStr = "single"
            case .multiple(isMutable: false)?: accessStr = "multiple"
            case .multiple(isMutable: true)?: accessStr = "isolated"
            case .sync?: accessStr = "sync"
            case .local?: accessStr = "local"
            case nil: accessStr = "value"
            }
        }
        let paramIsMutable: Bool
        if isSinglePointer {
            paramIsMutable = isTake && !isGenericTake && (pointerKind?.isMutable ?? false)
        } else {
            paramIsMutable = (pointerKind?.isMutable ?? false) || isMutable
        }
        return VMReflectParamInfo(
            name: name,
            typeName: type.descriptionName,
            paramType: type,
            access: accessStr,
            isMutable: paramIsMutable,
            isTransferred: isTake
        )
    }

    private func resolveCallableOrInvocationMetadata(
        _ val: VMValue,
        module: BytecodeModule
    ) throws -> ReflectCallableInfo {
        switch val {
        case .function(let fid), .closure(let fid, _):
            guard module.functions.indices.contains(fid) else {
                throw LilaCompileError.comptimeError("internal error: invalid closure function id \(fid) in reflection metadata")
            }
            let fn = module.functions[fid]
            if let sig = reflectMetadata.lookupFunctionByCanonical(fn.name) {
                return ReflectCallableInfo(
                    params: sig.params.map { makeParamInfo(name: $0.name, type: $0.type, isMutable: $0.isMutable, isTake: $0.isTake, isGenericTake: $0.isGenericTake) },
                    returnType: sig.returnType,
                    annotations: sig.annotations,
                    effectiveEffects: sig.effectiveEffects
                )
            }
            return ReflectCallableInfo(
                params: fn.params.map { makeParamInfo(name: $0.name, type: $0.type.toLilaType(), isMutable: $0.passMode == .borrowMutable, isTake: $0.isTake) },
                returnType: fn.returnType.toLilaType(),
                annotations: fn.annotations.lilaAnnotations,
                effectiveEffects: fn.effects.lilaEffectSet
            )
        case .methodReference(let key):
            guard let sig = reflectMetadata.lookupFunctionByCanonical(key) else {
                throw LilaCompileError.comptimeError("internal error: unknown method reference '\(key)'")
            }
            return ReflectCallableInfo(
                params: sig.params.map { makeParamInfo(name: $0.name, type: $0.type, isMutable: $0.isMutable, isTake: $0.isTake, isGenericTake: $0.isGenericTake) },
                returnType: sig.returnType,
                annotations: sig.annotations,
                effectiveEffects: sig.effectiveEffects
            )
        case .invocationInfo(let desc):
            let items = desc.args.map {
                VMReflectParamInfo(
                    name: $0.name,
                    typeName: $0.type.descriptionName,
                    paramType: $0.type,
                    access: $0.access,
                    isMutable: $0.isMutable,
                    isTransferred: $0.isTransferred
                )
            }
            return ReflectCallableInfo(
                params: items,
                returnType: desc.returnType,
                annotations: desc.annotations,
                effectiveEffects: desc.effectiveEffects
            )
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool,
             .void, .uninitialized, .structVal, .objectVal,
             .syncObject, .unionVal, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .invocation, .threadHandle, .ref, .captureCell,
             .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType:
            throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: val.typeName(in: module))
        }
    }

    private func makeArrayVMValue(
        _ items: [VMValue],
        elemType: LilaType,
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        guard let arrayMeta = metadata.arrayObjectByElementType[elemType],
              let objectInfo = metadata.objectInfo(for: arrayMeta.objectID) else {
            return .buffer(elements: items.map { Optional($0) }, capacity: items.count)
        }
        guard let lengthField = arrayMeta.lengthField, let capacityField = arrayMeta.capacityField else {
            throw LilaCompileError.comptimeError(
                "internal error: malformed Array<\(elemType.descriptionName)> layout '\(objectInfo.name)'"
            )
        }
        var fieldVals = Array<VMValue>(repeating: .void, count: objectInfo.fieldNames.count)
        guard arrayMeta.storageField >= 0 && arrayMeta.storageField < fieldVals.count,
              lengthField >= 0 && lengthField < fieldVals.count,
              capacityField >= 0 && capacityField < fieldVals.count else {
            throw LilaCompileError.comptimeError(
                "internal error: Array<\(elemType.descriptionName)> layout field index out of bounds"
            )
        }
        let bufVal = VMValue.buffer(elements: items.map { Optional($0) }, capacity: items.count)
        fieldVals[arrayMeta.storageField] = bufVal
        fieldVals[lengthField] = .int64(Int64(items.count))
        fieldVals[capacityField] = .int64(Int64(items.count))
        return .objectVal(typeID: arrayMeta.objectID, fields: fieldVals)
    }

    private func makeStringArray(
        _ items: [String],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        try makeArrayVMValue(
            items.map { .string($0) },
            elemType: .string,
            module: module,
            metadata: metadata
        )
    }

    private func makeReflectSideEffectArray(
        _ eff: LilaEffectSet,
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        let unionName = Self.reflectSideEffectUnionName
        guard let sideEffectMeta = metadata.reflectSideEffect else {
            throw LilaCompileError.comptimeError("internal error: missing \(unionName) union in IR module")
        }
        var variantIndices: [Int] = []
        if eff.isPure {
            guard let pure = sideEffectMeta.pureVariant else {
                throw LilaCompileError.comptimeError("internal error: missing \(unionName).Pure variant")
            }
            variantIndices.append(pure)
        } else if eff.isContained {
            guard let contained = sideEffectMeta.containedVariant else {
                throw LilaCompileError.comptimeError("internal error: missing \(unionName).Contained variant")
            }
            variantIndices.append(contained)
        } else {
            for effect in eff.canonicalEffects {
                guard let idx = sideEffectMeta.variantIndicesByEffect[effect] else {
                    throw LilaCompileError.comptimeError(
                        "internal error: missing \(unionName).\(effect.reflectVariantName) variant"
                    )
                }
                variantIndices.append(idx)
            }
        }
        let values = variantIndices.map { idx in
            VMValue.unionVal(typeID: sideEffectMeta.unionID, variantIndex: idx, fields: [])
        }
        return try makeArrayVMValue(
            values,
            elemType: .custom(unionName),
            module: module,
            metadata: metadata
        )
    }

    private func decodeReflectSideEffect(
        _ val: VMValue,
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMReflectSideEffectVariant {
        let unionName = Self.reflectSideEffectUnionName
        guard let sideEffectMeta = metadata.reflectSideEffect else {
            throw LilaCompileError.comptimeError("internal error: missing \(unionName) union in IR module")
        }
        guard case .unionVal(let typeID, let vIdx, _) = val, typeID == sideEffectMeta.unionID else {
            throw LilaCompileError.typeMismatch(expected: unionName, actual: val.typeName(in: module))
        }
        guard vIdx >= 0 && vIdx < sideEffectMeta.variantsByIndex.count else {
            throw LilaCompileError.comptimeError("internal error: invalid \(unionName) variant index \(vIdx)")
        }
        return sideEffectMeta.variantsByIndex[vIdx]
    }

    private func uninstantiatedTypeArgMap(
        for type: LilaType,
        typeParamNames: [String],
        specializedExists: Bool
    ) -> [String: LilaType]? {
        guard !specializedExists, case .generic(_, let typeArgs) = type else { return nil }
        return Dictionary(zip(typeParamNames, typeArgs), uniquingKeysWith: { first, _ in first })
    }

    private func makeFieldDescriptors(
        for t: LilaType,
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        func substitute(_ type: LilaType, map: [String: LilaType]?) -> LilaType {
            guard let map else { return type }
            return LilaTypeChecker.substituteTypeRaw(type, map: map, selfType: t)
        }
        var items: [VMReflectFieldInfo] = []
        if let st = lookupStructMeta(t) {
            let subMap = uninstantiatedTypeArgMap(
                for: t,
                typeParamNames: st.typeParams.map(\.name),
                specializedExists: reflectMetadata.lookupStruct(LilaTypeChecker.mangleType(t)) != nil
            )
            items = st.fields.enumerated().map { idx, field in
                let ft = substitute(field.type, map: subMap)
                if let ci = st.callableInfo {
                    let isMut = idx < ci.captureFieldMutabilities.count ? ci.captureFieldMutabilities[idx] : false
                    return VMReflectFieldInfo(name: field.name, typeName: ft.descriptionName, fieldType: ft, isMutable: isMut, isPublic: false, isIsolated: false)
                }
                return VMReflectFieldInfo(name: field.name, typeName: ft.descriptionName, fieldType: ft, isMutable: true, isPublic: true, isIsolated: false)
            }
        } else if let obj = lookupObjectMeta(t) {
            let subMap = uninstantiatedTypeArgMap(
                for: t,
                typeParamNames: obj.typeParams.map(\.name),
                specializedExists: reflectMetadata.lookupObject(LilaTypeChecker.mangleType(t)) != nil
            )
            items = obj.fields.map {
                let ft = substitute($0.type, map: subMap)
                return VMReflectFieldInfo(name: $0.name, typeName: ft.descriptionName, fieldType: ft, isMutable: $0.isMutable, isPublic: $0.visibility == .public, isIsolated: $0.visibility == .isolated)
            }
        }
        return try makeArrayVMValue(
            items.map { .reflectFieldInfo($0) },
            elemType: .reflectDescriptor(.fieldInfo),
            module: module,
            metadata: metadata
        )
    }

    private func makeVariantDescriptors(
        for t: LilaType,
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        var items: [VMReflectVariantInfo] = []
        if let u = lookupUnionMeta(t) {
            let subMap: [String: LilaType]?
            let genericArgs: [LilaType]?
            if case .generic(_, let typeArgs) = t, reflectMetadata.lookupUnion(LilaTypeChecker.mangleType(t)) == nil {
                subMap = uninstantiatedTypeArgMap(
                    for: t,
                    typeParamNames: u.typeParams.map(\.name),
                    specializedExists: false
                )
                genericArgs = typeArgs
            } else {
                subMap = nil
                genericArgs = nil
            }
            items = u.variants.map { v in
                if let typeArgs = genericArgs, u.name == "Result", v.name == "Ok", typeArgs.count >= 1,
                   typeArgs[0] == .void || reflectMetadata.eraseToRuntimeType(typeArgs[0]) == .void {
                    return VMReflectVariantInfo(name: v.name, fields: [])
                }
                return VMReflectVariantInfo(
                    name: v.name,
                    fields: v.fields.map { field in
                        let ft = subMap.map { LilaTypeChecker.substituteTypeRaw(field.type, map: $0, selfType: t) } ?? field.type
                        return (field.name, ft.descriptionName, ft)
                    }
                )
            }
        }
        return try makeArrayVMValue(
            items.map { .reflectVariantInfo($0) },
            elemType: .reflectDescriptor(.variantInfo),
            module: module,
            metadata: metadata
        )
    }

    private func makeEffectAnnotations(effects: LilaEffectSet) -> LilaAnnotations {
        var names: [String] = []
        if effects != .unannotatedDefault { names.append("effects") }
        return LilaAnnotations(sideEffects: effects, rawNames: names)
    }

    private func effectsInfo(for type: LilaType) -> ReflectEffectsInfo {
        var unwrapped = type
        while case .pointer(_, let inner) = unwrapped {
            unwrapped = inner
        }
        if let sig = unwrapped.functionSignature {
            return ReflectEffectsInfo(
                annotations: makeEffectAnnotations(effects: sig.effects),
                effects: sig.effects
            )
        }
        if case .invocation(_, let effects) = unwrapped {
            return ReflectEffectsInfo(
                annotations: makeEffectAnnotations(effects: effects),
                effects: effects
            )
        }
        if case .localComposite(let inner) = unwrapped {
            unwrapped = inner
        }
        if let st = lookupStructMeta(unwrapped), let info = st.callableInfo {
            return ReflectEffectsInfo(
                annotations: info.annotations.hasExplicitEffectAnnotation ? info.annotations : makeEffectAnnotations(effects: info.effects),
                effects: info.effects
            )
        }
        if let obj = lookupObjectMeta(unwrapped) {
            let objDefault: LilaEffectSet = obj.isSynchronized ? .contained : .unannotatedDefault
            return ReflectEffectsInfo(
                annotations: obj.annotations,
                effects: obj.annotations.effectiveEffects(default: objDefault)
            )
        }
        if let u = lookupUnionMeta(unwrapped) {
            return ReflectEffectsInfo(
                annotations: u.annotations,
                effects: u.annotations.effectiveEffects(default: .unannotatedDefault)
            )
        }
        return ReflectEffectsInfo(annotations: .empty, effects: .unannotatedDefault)
    }

    private func evaluateAnnotationQuery(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        let ann: LilaAnnotations
        let eff: LilaEffectSet
        var extraArg: VMValue? = (method == "hasAnnotation" || method == "hasSideEffect") ? args.last : nil

        if let t = targetType {
            let info = effectsInfo(for: t)
            ann = info.annotations
            eff = info.effects
            extraArg = args.first
        } else {
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a target")
            }
            if case .reflectType(let t) = first {
                let info = effectsInfo(for: t)
                ann = info.annotations
                eff = info.effects
            } else {
                let meta = try resolveCallableOrInvocationMetadata(first, module: module)
                ann = meta.annotations
                eff = meta.effectiveEffects
            }
            if args.count > 1 { extraArg = args[1] }
        }

        switch method {
        case "annotations":
            return try makeStringArray(ann.rawNames, module: module, metadata: metadata)
        case "sideEffects":
            return try makeReflectSideEffectArray(eff, module: module, metadata: metadata)
        case "isPure":
            return .bool(eff.isPure)
        case "hasAnnotation":
            guard let sVal = extraArg, case .string(let needle) = sVal else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: extraArg?.typeName(in: module) ?? "Void")
            }
            return .bool(ann.rawNames.contains(needle))
        case "hasSideEffect":
            guard let effVal = extraArg else {
                throw LilaCompileError.comptimeError("reflect.hasSideEffect requires a ReflectSideEffect argument")
            }
            let variant = try decodeReflectSideEffect(effVal, module: module, metadata: metadata)
            switch variant {
            case .pure:
                return .bool(eff.isPure)
            case .contained:
                return .bool(!eff.hasAmbientEffects)
            case .effect(let requiredEff):
                return .bool(eff.permits(requiredEff))
            case .unknown:
                return .bool(false)
            }
        default:
            throw LilaCompileError.comptimeError("internal error: unexpected reflect query '\(method)'")
        }
    }

    private func deinitEffects(for type: LilaType, visited initialVisited: Set<LilaType>) -> LilaEffectSet {
        var visited = initialVisited
        guard visited.insert(type).inserted else { return .pure }
        switch type {
        case .custom(let name):
            if let st = reflectMetadata.lookupStruct(name) { return st.deinitEffects }
            if let obj = reflectMetadata.lookupObject(name) { return obj.deinitEffects }
            if let alias = reflectMetadata.lookupTypeAlias(name) {
                return deinitEffects(for: alias, visited: visited)
            }
            return .pure
        case .generic:
            if let st = lookupStructMeta(type) { return st.deinitEffects }
            if let obj = lookupObjectMeta(type) { return obj.deinitEffects }
            return .pure
        case .invocation(_, let effects):
            return effects.isSubset(of: .contained) ? .contained : effects
        case .pointer(.single(isMutable: false), .invocation(_, let effects)):
            return effects.isSubset(of: .contained) ? .contained : effects
        case .erasedClosure(_, _, let effects):
            return effects.isSubset(of: .contained) ? .contained : effects
        case .pointer(.single(isMutable: false), .erasedClosure(_, _, let effects)):
            return effects.isSubset(of: .contained) ? .contained : effects
        case .pointer(.single, let inner):
            return deinitEffects(for: inner, visited: visited)
        default:
            return .pure
        }
    }

    public func evaluateReflect(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule
    ) throws -> VMValue {
        try evaluateReflect(
            method: method,
            targetType: targetType,
            args: args,
            module: module,
            metadata: VMTypeMetadata(module: module)
        )
    }

    func evaluateReflect(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        func resolveReflectTypeValue() throws -> LilaType {
            if let t = targetType { return t }
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a type argument")
            }
            guard case .reflectType(let t) = first else {
                throw LilaCompileError.typeMismatch(expected: "ReflectType", actual: first.typeName(in: module))
            }
            return t
        }

        if LilaReflectTypeQuery.handlesTargeted(method) {
            return try LilaReflectTypeQuery.evaluateTargetedThrowing(
                method: method,
                type: try resolveReflectTypeValue(),
                source: .metadata(reflectMetadata)
            )
        }

        switch method {
        case "tupleElement":
            var t = try resolveReflectTypeValue()
            if case .localComposite(let inner) = t { t = inner }
            guard case .tuple(let elements) = t else {
                throw LilaCompileError.comptimeError("reflect.tupleElement requires a tuple type, found '\(t.descriptionName)'")
            }
            let indexValue: VMValue
            if targetType != nil {
                guard args.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
                }
                indexValue = args[0]
            } else {
                guard args.count == 2 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
                }
                indexValue = args[1]
            }
            guard case .int64(let rawIndex) = indexValue else {
                throw LilaCompileError.typeMismatch(expected: "Int", actual: indexValue.typeName(in: module))
            }
            guard rawIndex >= 0, rawIndex < Int64(elements.count) else {
                throw LilaCompileError.comptimeError(
                    "reflect.tupleElement index \(rawIndex) is out of bounds for tuple type '\(t.descriptionName)' (arity \(elements.count))"
                )
            }
            return .reflectType(elements[Int(rawIndex)])

        case "deinitSideEffects":
            let effects = deinitEffects(for: try resolveReflectTypeValue(), visited: [])
            return try makeReflectSideEffectArray(effects, module: module, metadata: metadata)
        case "isArray":
            return .bool(isArrayLikeType(try resolveReflectTypeValue(), metadata: metadata))

        case "pointerAccess":
            let t = try resolveReflectTypeValue()
            let unionName = Self.reflectPointerAccessUnionName
            guard let pointerAccess = metadata.reflectPointerAccess else {
                throw LilaCompileError.comptimeError("internal error: missing \(unionName) union in IR module")
            }
            let variantIdx: Int?
            switch LilaReflectPointerAccessVariant.classify(t) {
            case .single: variantIdx = pointerAccess.singleVariant
            case .multiple: variantIdx = pointerAccess.multipleVariant
            case .isolated: variantIdx = pointerAccess.isolatedVariant
            case .sync: variantIdx = pointerAccess.syncVariant
            case .local: variantIdx = pointerAccess.localVariant
            case .notAPointer: variantIdx = pointerAccess.notAPointerVariant
            }
            guard let variantIdx else {
                throw LilaCompileError.comptimeError("internal error: missing \(unionName) union variant in IR module")
            }
            return .unionVal(typeID: pointerAccess.unionID, variantIndex: variantIdx, fields: [])

        case "elementType":
            let t = try resolveReflectTypeValue()
            guard let elem = arrayElementType(t, metadata: metadata) else {
                throw LilaCompileError.comptimeError("reflect.elementType requires an Array or FixedArray type, found '\(t.descriptionName)'")
            }
            return .reflectType(elem)

        case "underlyingType":
            let t = try resolveReflectTypeValue()
            guard case .custom(let n) = t, let nt = reflectMetadata.lookupNewtype(n) else {
                throw LilaCompileError.comptimeError("reflect.underlyingType requires a newtype, found '\(t.descriptionName)'")
            }
            return .reflectType(nt.immediateUnderlying)

        case "fields":
            let t = try resolveReflectTypeValue()
            return try makeFieldDescriptors(for: t, module: module, metadata: metadata)

        case "variants":
            let t = try resolveReflectTypeValue()
            return try makeVariantDescriptors(for: t, module: module, metadata: metadata)

        case "params", "args", "returnType", "getFuncSideEffects":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(first, module: module)
            if method == "returnType" {
                return .reflectType(meta.returnType)
            }
            if method == "getFuncSideEffects" {
                return try makeReflectSideEffectArray(meta.effectiveEffects, module: module, metadata: metadata)
            }
            return try makeArrayVMValue(
                meta.params.map { .reflectParamInfo($0) },
                elemType: .reflectDescriptor(.paramInfo),
                module: module,
                metadata: metadata
            )

        case "getObjSideEffects":
            let t = try resolveReflectTypeValue()
            guard let obj = lookupObjectMeta(t) else {
                return try makeReflectSideEffectArray(.contained, module: module, metadata: metadata)
            }
            let objDefault: LilaEffectSet = obj.isSynchronized ? .contained : .unannotatedDefault
            return try makeReflectSideEffectArray(
                obj.annotations.effectiveEffects(default: objDefault),
                module: module,
                metadata: metadata
            )

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            return try evaluateAnnotationQuery(
                method: method,
                targetType: targetType,
                args: args,
                module: module,
                metadata: metadata
            )

        case "callerSideEffects":
            return try makeReflectSideEffectArray(
                currentCallerEffects,
                module: module,
                metadata: metadata
            )

        case "callerPermitsSideEffect":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.callerPermitsSideEffect requires a ReflectSideEffect argument")
            }
            let variant = try decodeReflectSideEffect(first, module: module, metadata: metadata)
            switch variant {
            case .pure:
                return .bool(true)
            case .contained:
                return .bool(!currentCallerEffects.isPure)
            case .effect(let requiredEff):
                return .bool(currentCallerEffects.permits(requiredEff))
            case .unknown:
                return .bool(false)
            }

        default:
            throw LilaCompileError.undefinedMember(type: "reflect", member: method)
        }
    }

    public func evaluateReflectMethod(
        target: VMValue,
        method: String,
        args: [VMValue],
        module: BytecodeModule
    ) throws -> VMValue {
        try evaluateReflectMethod(
            target: target,
            method: method,
            args: args,
            module: module,
            metadata: VMTypeMetadata(module: module)
        )
    }

    func evaluateReflectMethod(
        target: VMValue,
        method: String,
        args: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue {
        _ = metadata
        func evalIndex(_ count: Int) throws -> Int {
            guard args.count == 1, case .int64(let idx) = args[0] else {
                throw LilaCompileError.comptimeError("expected Int index argument for '.\(method)'")
            }
            guard let index = Int(exactly: idx), index >= 0, index < count else {
                throw LilaCompileError.comptimeError("reflection index \(idx) out of bounds (count: \(count))")
            }
            return index
        }

        switch (target, method) {
        case (.reflectType(let t), "name"): return .string(t.descriptionName)

        case (.reflectFieldInfo(let f), "name"): return .string(f.name)
        case (.reflectFieldInfo(let f), "typeName"): return .string(f.typeName)
        case (.reflectFieldInfo(let f), "type"): return .reflectType(f.fieldType)
        case (.reflectFieldInfo(let f), "isMutable"): return .bool(f.isMutable)
        case (.reflectFieldInfo(let f), "isPublic"): return .bool(f.isPublic)
        case (.reflectFieldInfo(let f), "isIsolated"): return .bool(f.isIsolated)

        case (.reflectVariantInfo(let v), "name"): return .string(v.name)
        case (.reflectVariantInfo(let v), "fieldCount"): return .int64(Int64(v.fields.count))
        case (.reflectVariantInfo(let v), "fieldName"): return .string(v.fields[try evalIndex(v.fields.count)].name)
        case (.reflectVariantInfo(let v), "fieldType"): return .string(v.fields[try evalIndex(v.fields.count)].typeName)
        case (.reflectVariantInfo(let v), "fieldTypeHandle"): return .reflectType(v.fields[try evalIndex(v.fields.count)].type)

        case (.reflectParamInfo(let p), "name"): return .string(p.name)
        case (.reflectParamInfo(let p), "typeName"): return .string(p.typeName)
        case (.reflectParamInfo(let p), "type"): return .reflectType(p.paramType)
        case (.reflectParamInfo(let p), "access"):
            guard let meta = metadata.reflectParamAccess,
                  let variantIndex = meta.variantIndex(for: p.access) else {
                throw LilaCompileError.comptimeError("internal error: missing ReflectParamAccess variant for '\(p.access)'")
            }
            return .unionVal(typeID: meta.unionID, variantIndex: variantIndex, fields: [])
        case (.reflectParamInfo(let p), "isMutable"): return .bool(p.isMutable)
        case (.reflectParamInfo(let p), "isTransferred"): return .bool(p.isTransferred)

        default:
            throw LilaCompileError.undefinedMember(type: target.typeName(in: module), member: method)
        }
    }
}

public enum LilaVMComptimeEvaluator {
    private static let maxSteps = 100_000
    private static let maxCallDepth = 128

    private struct ComptimeRewriter: LilaASTRewriter {
        let statements: [LilaStmt]
        let typeEnv: LilaTypeEnv
        let host: ComptimeVMHost
        let runtimeHost: LilaRuntimeHost?
        var lowererBox: LilaIRLowerer? = nil
        var bcModule = BytecodeModule()
        var vmBox: LilaVM? = nil
        var currentInvParams: [String: InvocationDescriptor] = [:]
        var currentSyntaxNodes: [SyntaxSpanNode]? = nil
        var currentFallbackSpan: SourceSpan? = nil
        var comptimeOnlyTypeCache: [LilaType: Bool] = [:]
        var observedExternalSideEffect: Bool { vmBox?.comptimeObservedExternalSideEffect ?? false }

        mutating func ensureVM() throws -> (LilaIRLowerer, LilaVM) {
            if let l = lowererBox, let v = vmBox {
                return (l, v)
            }
            let lowerer = LilaIRLowerer(
                specializedInvocationParams: [:],
                comptimeInvocationLiterals: typeEnv.comptimeInvocationLiterals.dictionary
            )
            // Sort dictionary-backed declarations by key so lowering and emitted IR stay deterministic.
            let monoDecls = typeEnv.cachedMonoDecls
                .sorted(by: { $0.key < $1.key })
                .map(\.value)
            let allDecls = monoDecls + typeEnv.cachedComptimeDecls + statements
            let comptimeDecls = LilaIRLowerer.comptimeFunctionDecls(from: typeEnv.comptimeFunctions.dictionary)
            let externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = (typeEnv.scopes.first?.variables ?? [:])
                .sorted(by: { $0.key < $1.key })
                .map { (name: $0.key, type: $0.value.type, isMutable: $0.value.isMutable) }
            let loweredEnv = try LoweredASTBuilder.lowerStatements(
                allDecls + comptimeDecls,
                typeEnv: typeEnv,
                existingModule: lowerer.module,
                allowComptimeNodes: true,
                startingExprID: lowerer.nextExprID
            )
            let callableTargets = LoweredASTBuilder.extractCallableStructTargets(from: typeEnv)
            try lowerer.registerComptimeEnvironment(
                declarations: loweredEnv.statements,
                exprTypes: loweredEnv.exprTypes,
                exprSpans: loweredEnv.exprSpans,
                externalGlobals: externalGlobals,
                callableStructTargets: callableTargets
            )
            bcModule = LilaBytecodeCompiler.compile(lowerer.module)
            let vm = LilaVM(
                module: bcModule,
                mode: .comptime(host: host, maxSteps: maxSteps, maxCallDepth: maxCallDepth),
                runtimeHost: runtimeHost
            )
            lowererBox = lowerer
            vmBox = vm
            return (lowerer, vm)
        }

        mutating func runBlock(_ body: [LilaStmt]) throws {
            let (lowerer, vm) = try ensureVM()
            let converted = try LoweredASTBuilder.lowerStatements(
                body,
                typeEnv: typeEnv,
                existingModule: lowerer.module,
                allowComptimeNodes: true,
                startingExprID: lowerer.nextExprID,
                explicitSyntaxNodes: currentSyntaxNodes
            )
            let thunkID = try lowerer.compileComptimeBlock(
                converted.statements,
                exprTypes: converted.exprTypes,
                exprSpans: converted.exprSpans,
                invParams: currentInvParams
            )
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            do {
                _ = try vm.runSync(funcID: thunkID)
            } catch let error as LilaCompileError {
                if error.span == nil, let fallback = currentFallbackSpan {
                    throw error.withSpan(fallback)
                }
                throw error
            }
        }

        mutating func runExprValue(_ expr: LilaExpr) throws -> VMValue {
            let (lowerer, vm) = try ensureVM()
            let converted = try LoweredASTBuilder.lowerExpr(
                expr,
                typeEnv: typeEnv,
                existingModule: lowerer.module,
                allowComptimeNodes: true,
                startingExprID: lowerer.nextExprID,
                explicitSyntaxNodes: currentSyntaxNodes
            )
            let thunkID = try lowerer.compileComptimeExpr(
                converted.expr,
                exprTypes: converted.exprTypes,
                exprSpans: converted.exprSpans,
                invParams: currentInvParams
            )
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            do {
                return try vm.runSync(funcID: thunkID)
            } catch let error as LilaCompileError {
                if error.span == nil, let fallback = currentFallbackSpan {
                    throw error.withSpan(fallback)
                }
                throw error
            }
        }

        mutating func runExpr(_ expr: LilaExpr) throws -> LilaExpr {
            let val = try runExprValue(expr)
            return try vmValueToExpr(val, module: bcModule)
        }

        private static func applyCallerContext(
            to host: ComptimeVMHost,
            annotations: LilaAnnotations,
            defaultEffects: LilaEffectSet
        ) {
            host.currentCallerEffects = defaultEffects.isPure ? .pure : annotations.effectiveEffects(default: defaultEffects)
        }

        mutating func rewriteMethodsAndOps(
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            defaultEffects: LilaEffectSet
        ) throws -> ([LilaObjectMethod], [LilaOperatorDecl]) {
            let savedEff = host.currentCallerEffects
            defer {
                host.currentCallerEffects = savedEff
            }

            var loweredMethods: [LilaObjectMethod] = []
            loweredMethods.reserveCapacity(methods.count)
            for m in methods {
                Self.applyCallerContext(
                    to: host,
                    annotations: m.annotations,
                    defaultEffects: defaultEffects
                )
                loweredMethods.append(try rewriteObjectMethod(m))
            }
            var loweredOps: [LilaOperatorDecl] = []
            loweredOps.reserveCapacity(operators.count)
            for op in operators {
                Self.applyCallerContext(
                    to: host,
                    annotations: op.annotations,
                    defaultEffects: defaultEffects
                )
                loweredOps.append(try rewriteOperatorDecl(op))
            }
            return (loweredMethods, loweredOps)
        }

        mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            switch stmt {
            case .comptimeBlock(let body):
                try runBlock(body)
                return nil

            case .funcDecl(_, let ann, let isCt, let name, _, _, _, _, _, _):
                if isCt { return nil }
                let savedEff = host.currentCallerEffects
                let savedInv = currentInvParams
                host.currentCallerEffects = typeEnv.specializedCallerEffects[name]
                    ?? ann.effectiveEffects(default: name == "main" ? .all : .unannotatedDefault)
                currentInvParams = typeEnv.specializedInvocationParams[name] ?? [:]
                defer {
                    host.currentCallerEffects = savedEff
                    currentInvParams = savedInv
                }
                return try stmt.mapChildren(&self)

            case .objectDecl:
                return try rewriteObjectDecl(stmt)

            case .unionDecl:
                return try rewriteUnionDecl(stmt)

            case .expr(let expr):
                if case .comptimeExpr(let inner) = expr {
                    let val = try runExprValue(inner)
                    if case .void = val {
                        return nil
                    }
                    return .expr(try vmValueToExpr(val, module: bcModule))
                }
                return try stmt.mapChildren(&self)

            case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
                 .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
                 .returnStmt, .block, .structDecl, .matchStmt, .newtypeDecl,
                 .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
                 .closureDecl:
                return try stmt.mapChildren(&self)
            case .documented, .allowWarnings, .stmtWithWhere:
                return try stmt.mapChildrenRemovable(&self)
            case .comptimeIf, .comptimeMatch:
                throw LilaCompileError.comptimeError("internal error: unelaborated 'comptime if'/'comptime match' reached comptime evaluation pass")
            }
        }

        private func typeContainsComptimeOnly(_ type: LilaType, visited: inout Set<String>) -> Bool {
            if LilaTypeChecker.containsComptimeOnlyType(type) { return true }
            var childFound = false
            type.forEachChild { child in
                if typeContainsComptimeOnly(child, visited: &visited) {
                    childFound = true
                }
            }
            if childFound { return true }
            var candidateNames: [String] = []
            switch type {
            case .custom(let name):
                candidateNames = [name]
            case .generic(let base, _):
                candidateNames = [LilaTypeChecker.mangleType(type), base]
            case .localComposite(let inner):
                return typeContainsComptimeOnly(inner, visited: &visited)
            default:
                candidateNames = []
            }
            for name in candidateNames where visited.insert(name).inserted {
                if let obj = typeEnv.instantiatedObjects[name] ?? typeEnv.lookupObject(name) {
                    for field in obj.fields where typeContainsComptimeOnly(field.type, visited: &visited) {
                        return true
                    }
                    for method in obj.methods.values {
                        if typeContainsComptimeOnly(method.returnType, visited: &visited) { return true }
                        for param in method.params where typeContainsComptimeOnly(param.type, visited: &visited) {
                            return true
                        }
                    }
                }
                if let st = typeEnv.instantiatedStructs[name] ?? typeEnv.lookupStruct(name) {
                    for field in st.fields where typeContainsComptimeOnly(field.type, visited: &visited) {
                        return true
                    }
                }
                if let un = typeEnv.instantiatedUnions[name] ?? typeEnv.lookupUnion(name) {
                    for variant in un.variants {
                        for field in variant.fields where typeContainsComptimeOnly(field.type, visited: &visited) {
                            return true
                        }
                    }
                    for method in un.methods.values {
                        if typeContainsComptimeOnly(method.returnType, visited: &visited) { return true }
                        for param in method.params where typeContainsComptimeOnly(param.type, visited: &visited) {
                            return true
                        }
                    }
                }
            }
            return false
        }

        private mutating func containsComptimeOnlyTypeTransitive(_ type: LilaType) -> Bool {
            if let cached = comptimeOnlyTypeCache[type] { return cached }
            var visited = Set<String>()
            let result = typeContainsComptimeOnly(type, visited: &visited)
            comptimeOnlyTypeCache[type] = result
            return result
        }

        /// True when an object/union declaration is guaranteed to be returned
        /// unchanged by its rewriter. Rewriting methods/bodies and scanning
        /// transitive member types for every stdlib declaration is otherwise a
        /// major per-compile cost.
        mutating func canSkipObjectOrUnionRewrite(_ stmt: LilaStmt) -> Bool {
            switch stmt {
            case .objectDecl(
                _, _, _, _, _, _, _, _, _, let fields, _, _, let methods, _, _
            ):
                if NestedComptimeConstructScanner.contains(stmt) { return false }
                if fields.contains(where: { containsComptimeOnlyTypeTransitive($0.type) }) {
                    return false
                }
                return !methods.contains(where: {
                    containsComptimeOnlyTypeTransitive($0.returnType)
                        || $0.params.contains(where: { containsComptimeOnlyTypeTransitive($0.type) })
                })
            case .unionDecl(_, _, _, _, _, _, _, let methods, _):
                if NestedComptimeConstructScanner.contains(stmt) { return false }
                return !methods.contains(where: {
                    containsComptimeOnlyTypeTransitive($0.returnType)
                        || $0.params.contains(where: { containsComptimeOnlyTypeTransitive($0.type) })
                })
            default:
                return false
            }
        }

        private mutating func rewriteObjectDecl(_ stmt: LilaStmt) throws -> LilaStmt? {
            guard case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDef, let deinitDecl, let methods, let ops, let whereDecls) = stmt else {
                throw LilaCompileError.comptimeError("internal error: rewriteObjectDecl called with a non-object statement")
            }
            let hasComptimeOnlyMember = fields.contains(where: { containsComptimeOnlyTypeTransitive($0.type) }) ||
                methods.contains(where: {
                    containsComptimeOnlyTypeTransitive($0.returnType) ||
                    $0.params.contains(where: { containsComptimeOnlyTypeTransitive($0.type) })
                })
            if hasComptimeOnlyMember {
                return nil
            }
            let objDefault = ann.effectiveEffects(default: isSync ? .contained : .unannotatedDefault)
            let savedEff = host.currentCallerEffects
            defer {
                host.currentCallerEffects = savedEff
            }

            var loweredFields: [LilaObjectField] = []
            loweredFields.reserveCapacity(fields.count)
            for f in fields {
                host.currentCallerEffects = isSync ? .contained : .pure
                loweredFields.append(try rewriteObjectField(f))
            }
            var loweredInit: LilaObjectInit? = nil
            if let id = initDef {
                host.currentCallerEffects = ann.isPure ? .pure : id.annotations.effectiveEffects(default: objDefault)
                loweredInit = try rewriteObjectInit(id)
            }
            var loweredDeinit: LilaObjectDeinit? = nil
            if let dd = deinitDecl {
                host.currentCallerEffects = ann.isPure ? .pure : dd.annotations.effectiveEffects(default: objDefault)
                loweredDeinit = try rewriteObjectDeinit(dd)
            }
            let (loweredMethods, loweredOps) = try rewriteMethodsAndOps(
                methods: methods,
                operators: ops,
                defaultEffects: objDefault
            )
            host.currentCallerEffects = objDefault
            let loweredWhere = try rewriteStmts(whereDecls)
            return .objectDecl(
                visibility: vis,
                annotations: ann,
                isSynchronized: isSync,
                isIsolated: isIso,
                isLocal: isLocal,
                name: name,
                typeParams: tp,
                conformances: conf,
                associatedTypes: assoc,
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods,
                operators: loweredOps,
                whereDecls: loweredWhere
            )
        }

        private mutating func rewriteUnionDecl(_ stmt: LilaStmt) throws -> LilaStmt? {
            guard case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops) = stmt else {
                throw LilaCompileError.comptimeError("internal error: rewriteUnionDecl called with a non-union statement")
            }
            let hasComptimeOnlyMember = methods.contains(where: {
                containsComptimeOnlyTypeTransitive($0.returnType) ||
                $0.params.contains(where: { containsComptimeOnlyTypeTransitive($0.type) })
            })
            if hasComptimeOnlyMember {
                return nil
            }
            let unionDefault = ann.effectiveEffects(default: .unannotatedDefault)
            let (loweredMethods, loweredOps) = try rewriteMethodsAndOps(
                methods: methods,
                operators: ops,
                defaultEffects: unionDefault
            )
            return .unionDecl(
                visibility: vis,
                annotations: ann,
                name: name,
                typeParams: tp,
                conformances: conf,
                variants: variants,
                associatedTypes: assoc,
                methods: loweredMethods,
                operators: loweredOps
            )
        }

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            if case .comptimeExpr(let inner) = expr {
                return try runExpr(inner)
            }
            return try expr.mapChildren(&self)
        }
    }

    /// Result of evaluating a comptime pass, including whether compilation observed
    /// host-sensitive/nondeterministic state.
    public struct EvaluationResult: Sendable {
        public let statements: [LilaStmt]
        public let observedHostSensitiveState: Bool

        init(statements: [LilaStmt], observedHostSensitiveState: Bool) {
            self.statements = statements
            self.observedHostSensitiveState = observedHostSensitiveState
        }
    }

    /// True when a top-level statement may be modified (or removed) by the
    /// comptime rewriter: explicit comptime blocks/expressions, comptime
    /// function declarations, and object/union declarations (rewritten to
    /// filter comptime-only members).
    private struct ComptimeRewriteRequiredScanner: LilaASTVisitor {
        var required = false

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            if required { return false }
            switch stmt {
            case .comptimeBlock:
                required = true
                return false
            case .objectDecl, .unionDecl:
                required = true
                return false
            case .funcDecl(_, _, let isComptime, _, _, _, _, _, _, _):
                if isComptime {
                    required = true
                    return false
                }
                return true
            default:
                return true
            }
        }

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            if required { return false }
            if case .comptimeExpr = expr {
                required = true
                return false
            }
            return true
        }

        static func requiresRewrite(_ stmt: LilaStmt) -> Bool {
            var scanner = ComptimeRewriteRequiredScanner()
            // Invariant: the scanner never throws.
            try! scanner.walk(stmt)
            return scanner.required
        }
    }

    /// Detects nested comptime constructs inside an object/union declaration.
    /// The declaration statement itself is intentionally not treated as a hit
    /// so its children (methods, initializers, fields) are inspected.
    private struct NestedComptimeConstructScanner: LilaASTVisitor {
        var found = false

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            if found { return false }
            if case .comptimeBlock = stmt {
                found = true
                return false
            }
            if case .funcDecl(_, _, let isComptime, _, _, _, _, _, _, _) = stmt, isComptime {
                found = true
                return false
            }
            return true
        }

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            if found { return false }
            if case .comptimeExpr = expr {
                found = true
                return false
            }
            return true
        }

        static func contains(_ stmt: LilaStmt) -> Bool {
            var scanner = NestedComptimeConstructScanner()
            // Invariant: the scanner never throws.
            try! scanner.walk(stmt)
            return scanner.found
        }
    }

    /// Evaluates all `comptime { ... }` blocks and `comptime <expr>` nodes in `statements`
    /// using the unified `LilaIR` -> `LilaBytecode` -> `LilaVM (.comptime)` pipeline.
    public static func evaluatePass(
        statements: [LilaStmt],
        typeEnv: LilaTypeEnv,
        runtimeHost: LilaRuntimeHost? = nil,
        cacheIdentity: String? = nil,
        configurationIdentity: String? = nil
    ) throws -> EvaluationResult {
        // The overwhelmingly common case is a program with no comptime blocks or
        // `comptime` expressions. Avoid building reflect metadata and deep-copying
        // the whole AST through the rewriter when there is nothing to evaluate.
        guard LilaComptimeEvaluationScanner.containsEvaluation(in: statements) else {
            return EvaluationResult(statements: statements, observedHostSensitiveState: false)
        }
        return try LilaPerformanceProfiler.shared.measure(.comptimePass) {
            let cacheKey: String? = {
                guard let cacheIdentity, !cacheIdentity.isEmpty else { return nil }
                return LilaComptimeMemoKeys.passKey(identity: cacheIdentity)
            }()
            if let cacheKey, let cached = LilaCompilationCache.shared.lookupComptimePass(key: cacheKey) {
                return EvaluationResult(statements: cached, observedHostSensitiveState: false)
            }
            let host = ComptimeVMHost(reflectMetadata: typeEnv.exportReflectMetadata())
            var rewriter = ComptimeRewriter(statements: statements, typeEnv: typeEnv, host: host, runtimeHost: runtimeHost)
            let declIsolation = LilaComptimeStdlibDeclarationIsolation(typeEnv: typeEnv)
            let canCacheDecls = configurationIdentity.map { !$0.isEmpty } == true
            var result: [LilaStmt] = []
            result.reserveCapacity(statements.count)
            for stmt in statements {
                // Most declarations in a lowered program (especially cached
                // stdlib declarations) contain no comptime construct. Copying
                // them through the rewriter is pure overhead; only object/union
                // declarations are conditionally rewritten to filter
                // comptime-only members.
                guard ComptimeRewriteRequiredScanner.requiresRewrite(stmt),
                      !rewriter.canSkipObjectOrUnionRewrite(stmt) else {
                    result.append(stmt)
                    continue
                }
                let declCacheKey: String? = canCacheDecls
                    ? LilaComptimeMemoKeys.declarationKey(
                        stmt: stmt,
                        typeEnv: typeEnv,
                        configurationIdentity: configurationIdentity ?? "",
                        isolation: declIsolation
                    )
                    : nil
                if let declCacheKey,
                   let cached = LilaCompilationCache.shared.lookupComptimeDecl(key: declCacheKey) {
                    if let rewritten = cached.rewrittenStmt {
                        result.append(rewritten)
                    }
                    continue
                }
                if let name = syntaxDeclarationName(in: stmt) {
                    rewriter.currentSyntaxNodes = syntaxNodes(forDeclarationName: name, in: typeEnv.moduleTree)
                    rewriter.currentFallbackSpan = typeEnv.monomorphizedCallSpans[name]
                        ?? typeEnv.monomorphizedTypeSpans[name]
                } else {
                    rewriter.currentSyntaxNodes = syntaxNodes(forStatement: stmt, in: typeEnv.moduleTree)
                    rewriter.currentFallbackSpan = nil
                }
                let rewritten = try rewriter.rewriteStmt(stmt)
                if let declCacheKey,
                   !rewriter.observedExternalSideEffect,
                   !host.observedHostSensitiveState {
                    LilaCompilationCache.shared.storeComptimeDecl(
                        key: declCacheKey,
                        entry: LilaCachedComptimeDeclEntry(rewrittenStmt: rewritten)
                    )
                }
                if let rewritten {
                    result.append(rewritten)
                }
            }
            if let cacheKey,
               !rewriter.observedExternalSideEffect,
               !host.observedHostSensitiveState {
                LilaCompilationCache.shared.storeComptimePass(key: cacheKey, statements: result)
            }
            return EvaluationResult(
                statements: result,
                observedHostSensitiveState: host.observedHostSensitiveState
            )
        }
    }

    /// Identifies stdlib declarations whose comptime rewrite depends only on
    /// the frozen stdlib snapshot and configuration (no user top-level symbols).
    struct LilaComptimeStdlibDeclarationIsolation {
        let typeEnv: LilaTypeEnv
        let userTopLevelNames: Set<String>

        init(typeEnv: LilaTypeEnv) {
            self.typeEnv = typeEnv
            var names = Set<String>()
            if let tree = typeEnv.moduleTree {
                for (canonical, info) in tree.declVisibilityMap {
                    guard tree.nodes.indices.contains(info.ownerModule),
                          !tree.nodes[info.ownerModule].isStdlib else { continue }
                    names.insert(canonical)
                    names.insert(info.sourceName)
                }
            }
            self.userTopLevelNames = names
        }

        private func isStdlibOrBuiltinName(_ name: String) -> Bool {
            var base = name
            if let range = base.range(of: "__mono<") {
                base = String(base[..<range.lowerBound])
            }
            if let range = base.range(of: ".where.") {
                base = String(base[..<range.lowerBound])
            }
            if LilaType.builtInTypeNames.contains(name)
                || LilaType.builtInTypeNames.contains(base)
                || LilaType.builtInTypespecNames.contains(name)
                || LilaType.builtInTypespecNames.contains(base) {
                return true
            }
            if typeEnv.stdlibCanonicalNames.contains(name)
                || typeEnv.stdlibCanonicalNames.contains(base) {
                return true
            }
            if let tree = typeEnv.moduleTree {
                for candidate in [name, base] {
                    if let info = tree.declVisibilityMap[candidate],
                       tree.nodes.indices.contains(info.ownerModule),
                       tree.nodes[info.ownerModule].isStdlib {
                        return true
                    }
                }
            }
            return false
        }

        private func isStdlibIsolatedNominal(_ name: String, visiting: inout Set<String>) -> Bool {
            if userTopLevelNames.contains(name) {
                return false
            }
            if !visiting.insert(name).inserted {
                return true
            }
            if let st = typeEnv.instantiatedStructs[name] ?? typeEnv.lookupStruct(name) {
                if st.callableInfo != nil || !isStdlibOrBuiltinName(name) {
                    return false
                }
                for field in st.fields {
                    if !isStdlibIsolatedType(field.type, visiting: &visiting) {
                        return false
                    }
                }
                return true
            }
            if let obj = typeEnv.instantiatedObjects[name] ?? typeEnv.lookupObject(name) {
                if !isStdlibOrBuiltinName(name) {
                    return false
                }
                for field in obj.fields {
                    if !isStdlibIsolatedType(field.type, visiting: &visiting) {
                        return false
                    }
                }
                return true
            }
            if let un = typeEnv.instantiatedUnions[name] ?? typeEnv.lookupUnion(name) {
                if !isStdlibOrBuiltinName(name) {
                    return false
                }
                for variant in un.variants {
                    for field in variant.fields {
                        if !isStdlibIsolatedType(field.type, visiting: &visiting) {
                            return false
                        }
                    }
                }
                return true
            }
            if let nt = typeEnv.lookupNewtype(name) {
                if !isStdlibOrBuiltinName(name) {
                    return false
                }
                return isStdlibIsolatedType(nt.immediateUnderlying, visiting: &visiting)
            }
            return isStdlibOrBuiltinName(name)
        }

        private func isStdlibIsolatedType(_ type: LilaType, visiting: inout Set<String>) -> Bool {
            switch type {
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .pipeControlHandle, .pendingHandle,
                 .reflectDescriptor, .inferred:
                return true
            case .custom(let name):
                return isStdlibIsolatedNominal(name, visiting: &visiting)
            case .generic(let name, let args):
                guard isStdlibOrBuiltinName(name) else { return false }
                for arg in args {
                    if !isStdlibIsolatedType(arg, visiting: &visiting) {
                        return false
                    }
                }
                let mangled = type.mangledName
                if typeEnv.instantiatedStructs[mangled] != nil
                    || typeEnv.instantiatedObjects[mangled] != nil
                    || typeEnv.instantiatedUnions[mangled] != nil {
                    return isStdlibIsolatedNominal(mangled, visiting: &visiting)
                }
                return true
            case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem), .localComposite(let elem),
                 .invocation(let elem, _), .threadHandle(let elem):
                return isStdlibIsolatedType(elem, visiting: &visiting)
            case .associated(let base, _):
                return isStdlibIsolatedType(base, visiting: &visiting)
            case .tuple(let elements):
                for element in elements {
                    if !isStdlibIsolatedType(element, visiting: &visiting) {
                        return false
                    }
                }
                return true
            case .function(let params, let returnType, _),
                 .erasedClosure(let params, let returnType, _):
                for param in params {
                    if !isStdlibIsolatedType(param.type, visiting: &visiting) {
                        return false
                    }
                }
                return isStdlibIsolatedType(returnType, visiting: &visiting)
            case .constant(let value):
                switch value {
                case .int, .bool, .string:
                    return true
                case .function(let fnName):
                    return isStdlibOrBuiltinName(fnName)
                }
            }
        }

        func isStdlibIsolated(_ stmt: LilaStmt) -> Bool {
            guard let name = syntaxDeclarationName(in: stmt) else { return false }
            guard isStdlibOrBuiltinName(name) else { return false }
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: stmt, into: &refs)
            guard refs.isDisjoint(with: userTopLevelNames) else { return false }
            var visiting = Set<String>()
            for ref in refs {
                if typeEnv.instantiatedStructs[ref] != nil
                    || typeEnv.instantiatedObjects[ref] != nil
                    || typeEnv.instantiatedUnions[ref] != nil
                    || typeEnv.lookupStruct(ref) != nil
                    || typeEnv.lookupObject(ref) != nil
                    || typeEnv.lookupUnion(ref) != nil
                    || typeEnv.lookupNewtype(ref) != nil {
                    if !isStdlibIsolatedNominal(ref, visiting: &visiting) {
                        return false
                    }
                }
                if typeEnv.instantiatedFunctions[ref] != nil && !isStdlibOrBuiltinName(ref) {
                    return false
                }
            }
            if let instSig = typeEnv.instantiatedFunctions[name] {
                for param in instSig.params {
                    if !isStdlibIsolatedType(param.type, visiting: &visiting) {
                        return false
                    }
                }
                if !isStdlibIsolatedType(instSig.returnType, visiting: &visiting) {
                    return false
                }
            }
            return true
        }
    }

    static func vmValueToExpr(
        _ value: VMValue,
        module: BytecodeModule
    ) throws -> LilaExpr {
        switch value {
        case .int8(let v): return .int8(v)
        case .int16(let v): return .int16(v)
        case .int32(let v): return .int32(v)
        case .int64(let v): return .int64(v)
        case .uint8(let v): return .uint8(v)
        case .uint16(let v): return .uint16(v)
        case .uint32(let v): return .uint32(v)
        case .uint64(let v): return .uint64(v)
        case .float32(let v): return .float32(v)
        case .float64(let v): return .float64(v)
        case .string(let s): return .string(s)
        case .bool(let b): return .boolean(b)
        case .void, .uninitialized:
            throw LilaCompileError.comptimeUnsupportedOperation("compile-time expression cannot produce a 'Void' value")

        case .function(let fid):
            guard module.functions.indices.contains(fid) else {
                throw LilaCompileError.comptimeError("internal error: invalid function id \(fid)")
            }
            let fn = module.functions[fid]
            if fn.isComptimeOnly || fn.name.contains(".__nested_") || fn.name.contains(".__closure_") {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "compile-time function '\(fn.name)' cannot escape to runtime"
                )
            }
            return .functionRef(fn.name)
        case .closure(let fid, let caps):
            guard module.functions.indices.contains(fid) else {
                throw LilaCompileError.comptimeError("internal error: invalid closure function id \(fid)")
            }
            let fn = module.functions[fid]
            if fn.isComptimeOnly || !caps.isEmpty || fn.name.contains(".__nested_") || fn.name.contains(".__closure_") {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "compile-time function '\(fn.name)' cannot escape to runtime"
                )
            }
            return .functionRef(fn.name)

        case .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo, .reflectType, .invocationInfo:
            throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                "compile-time reflection descriptor '\(value.typeName(in: module))' cannot escape 'comptime' expression"
            )
        case .methodReference(let key):
            return .methodReference(key)

        case .structVal(let tid, let fields):
            return try structValueToExpr(typeID: tid, fields: fields, module: module)

        case .objectVal(let tid, let fields, _):
            return try objectValueToExpr(typeID: tid, fields: fields, module: module)

        case .buffer(let elements, let capacity, _):
            return try bufferValueToExpr(elements: elements, capacity: capacity, module: module)

        case .moveRoot:
            throw LilaCompileError.comptimeUnsupportedOperation("move-root handle cannot escape compile time")

        case .unionVal(let tid, let vIdx, let fieldValues):
            return try unionValueToExpr(typeID: tid, variantIndex: vIdx, fields: fieldValues, module: module)

        case .pointer, .invocation, .threadHandle, .syncObject, .channelHandle, .pipeControlHandle, .pendingHandle, .ref, .captureCell:
            throw LilaCompileError.comptimeUnsupportedOperation("pointer, handle, or synchronized object value cannot escape compile time")
        }
    }

    private static func structValueToExpr(
        typeID: IRTypeID,
        fields: [VMValue],
        module: BytecodeModule
    ) throws -> LilaExpr {
        guard module.structs.indices.contains(typeID) else {
            throw LilaCompileError.comptimeError("internal error: invalid struct type id \(typeID)")
        }
        let st = module.structs[typeID]
        guard st.fields.count == fields.count else {
            throw LilaCompileError.comptimeError(
                "internal error: struct '\(st.name)' field count mismatch (\(fields.count) values for \(st.fields.count) fields)"
            )
        }
        if st.isTuple {
            let elements = try fields.map { try vmValueToExpr($0, module: module) }
            return .tupleLiteral(elements)
        }
        let args = try zip(st.fields, fields).map { f, fVal in
            LilaCallArg(label: f.name, expr: try vmValueToExpr(fVal, module: module))
        }
        return .call(name: st.name, args: args)
    }

    private static func objectValueToExpr(
        typeID: IRTypeID,
        fields: [VMValue],
        module: BytecodeModule
    ) throws -> LilaExpr {
        guard module.objects.indices.contains(typeID) else {
            throw LilaCompileError.comptimeError("internal error: invalid object type id \(typeID)")
        }
        let obj = module.objects[typeID]
        guard obj.fields.count == fields.count else {
            throw LilaCompileError.comptimeError(
                "internal error: object '\(obj.name)' field count mismatch (\(fields.count) values for \(obj.fields.count) fields)"
            )
        }
        if obj.initFunc == nil {
            let args = try zip(obj.fields, fields).map { f, fVal in
                LilaCallArg(label: f.name, expr: try vmValueToExpr(fVal, module: module))
            }
            return .call(name: obj.name, args: args)
        }
        let fieldInits = try zip(obj.fields, fields).map { f, fVal in
            LilaFieldInit(name: f.name, expr: try vmValueToExpr(fVal, module: module))
        }
        return .constructObjectDirect(typeName: obj.name, fields: fieldInits)
    }

    private static func bufferValueToExpr(
        elements: [VMValue?],
        capacity: Int,
        module: BytecodeModule
    ) throws -> LilaExpr {
        var elemExprs: [LilaExpr] = []
        var sawNil = false
        for elem in elements {
            if let e = elem {
                if sawNil {
                    throw LilaCompileError.comptimeError("cannot lower sparse buffer to runtime")
                }
                elemExprs.append(try vmValueToExpr(e, module: module))
            } else {
                sawNil = true
            }
        }
        return .constructBuffer(elements: elemExprs, capacity: capacity)
    }

    private static func unionValueToExpr(
        typeID: IRTypeID,
        variantIndex: Int,
        fields: [VMValue],
        module: BytecodeModule
    ) throws -> LilaExpr {
        guard module.unions.indices.contains(typeID) else {
            throw LilaCompileError.comptimeError("internal error: invalid union type id \(typeID)")
        }
        let u = module.unions[typeID]
        guard u.variants.indices.contains(variantIndex) else {
            throw LilaCompileError.comptimeError("internal error: invalid variant index \(variantIndex) for union '\(u.name)'")
        }
        let variant = u.variants[variantIndex]
        guard variant.fields.count == fields.count else {
            throw LilaCompileError.comptimeError(
                "internal error: union '\(u.name)' variant '\(variant.name)' field count mismatch (\(fields.count) values for \(variant.fields.count) fields)"
            )
        }
        let args = try fields.map { fVal in
            LilaCallArg(label: nil, expr: try vmValueToExpr(fVal, module: module))
        }
        return .constructUnion(typeName: u.name, variant: variant.name, args: args)
    }
}
