// LilaVMComptimeEvaluator.swift
//
// Pass 5 compile-time execution engine powered by LilaIRLowerer + LilaBytecodeCompiler + LilaVM (.comptime mode).
// Evaluates `comptime { ... }` blocks and folds `comptime <expr>` expressions into
// lowered constant AST nodes before runtime execution, enforcing step and recursion bounds.

import Foundation

public final class ComptimeVMHost: ComptimeVMHostProtocol, @unchecked Sendable {
    public let reflectMetadata: ReflectMetadataTable
    public var currentCallerEffects: LilaEffectSet = .none
    public var currentCallerIsPure: Bool = false

    public init(reflectMetadata: ReflectMetadataTable) {
        self.reflectMetadata = reflectMetadata
    }

    public func evaluateReflect(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule
    ) throws -> VMValue {
        func lookupObjectMeta(_ type: LilaType) -> ReflectObjectMeta? {
            switch type {
            case .custom(let n):
                return reflectMetadata.lookupObject(n)
            case .generic(let base, _):
                return reflectMetadata.lookupObject(LilaTypeChecker.mangleType(type)) ?? reflectMetadata.lookupObject(base)
            default:
                return nil
            }
        }

        func lookupStructMeta(_ type: LilaType) -> ReflectStructMeta? {
            switch type {
            case .custom(let n):
                return reflectMetadata.lookupStruct(n)
            case .generic(let base, _):
                return reflectMetadata.lookupStruct(LilaTypeChecker.mangleType(type)) ?? reflectMetadata.lookupStruct(base)
            default:
                return nil
            }
        }

        func lookupUnionMeta(_ type: LilaType) -> ReflectUnionMeta? {
            switch type {
            case .custom(let n):
                return reflectMetadata.lookupUnion(n)
            case .generic(let base, _):
                return reflectMetadata.lookupUnion(LilaTypeChecker.mangleType(type)) ?? reflectMetadata.lookupUnion(base)
            default:
                return nil
            }
        }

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

        func isArrayLikeType(_ type: LilaType) -> Bool {
            switch type {
            case .buffer: return true
            case .generic(let base, _): return base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray
            case .custom(let n): return n.hasPrefix("\(LilaStdlibNames.array)__mono<") || n.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<")
            default: return false
            }
        }

        func arrayElementType(_ type: LilaType) -> LilaType? {
            switch type {
            case .buffer(let elem):
                return elem
            case .generic(let base, let typeArgs) where (base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray) && !typeArgs.isEmpty:
                return typeArgs[0]
            case .custom(let n) where n.hasPrefix("\(LilaStdlibNames.array)__mono<") || n.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<"):
                if let obj = reflectMetadata.lookupObject(n),
                   let storageField = obj.fields.first(where: { $0.name == "storage" }),
                   case .buffer(let elem) = storageField.type {
                    return elem
                }
                return nil
            default:
                return nil
            }
        }

        func isConcreteReflectType(_ type: LilaType) -> Bool {
            switch type {
            case .selfType, .associated:
                return false
            case .custom(let n):
                return reflectMetadata.lookupStruct(n) != nil || reflectMetadata.lookupObject(n) != nil ||
                    reflectMetadata.lookupUnion(n) != nil || reflectMetadata.lookupNewtype(n) != nil
            case .generic(_, let args):
                return args.allSatisfy { arg in
                    if case .constant = arg { return true }
                    return isConcreteReflectType(arg)
                }
            default:
                return !type.anyChild { !isConcreteReflectType($0) }
            }
        }

        func makeParamInfo(name: String, type: LilaType, isTake: Bool) -> VMReflectParamInfo {
            let accessStr: String
            switch type.pointerKind {
            case .single?: accessStr = "single"
            case .multiple(isMutable: false)?: accessStr = "multiple"
            case .multiple(isMutable: true)?: accessStr = "isolated"
            case .sync?: accessStr = "sync"
            case .local?: accessStr = "local"
            case nil: accessStr = "value"
            }
            return VMReflectParamInfo(
                name: name,
                typeName: type.descriptionName,
                paramType: type,
                access: accessStr,
                isMutable: type.pointerKind?.isMutable ?? false,
                isTransferred: isTake
            )
        }

        func resolveCallableOrInvocationMetadata(_ val: VMValue) throws -> (params: [VMReflectParamInfo], returnType: LilaType, annotations: LilaAnnotations, effectiveEffects: LilaEffectSet, isPure: Bool) {
            switch val {
            case .closure(let fid, _):
                let fn = module.functions[fid]
                if let sig = reflectMetadata.lookupFunctionByCanonical(fn.name) {
                    return (sig.params.map { makeParamInfo(name: $0.name, type: $0.type, isTake: $0.isTake) }, sig.returnType, sig.annotations, sig.effectiveEffects, sig.annotations.isPure)
                }
                return (fn.params.map { makeParamInfo(name: $0.name, type: $0.lilaType, isTake: $0.isTake) }, fn.returnType, fn.annotations, fn.effects, fn.annotations.isPure)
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
                return (items, desc.returnType, desc.annotations, desc.effectiveEffects, desc.isPure)
            default:
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: val.typeName(in: module))
            }
        }

        func makeArrayVMValue(_ items: [VMValue], elemType: LilaType) -> VMValue {
            let typeName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [elemType]))
            guard let resolvedOID = module.objectIDByName[typeName] else {
                return .buffer(elements: items.map { Optional($0) }, capacity: items.count)
            }
            let objLayout = module.objects[resolvedOID]
            var fieldVals = Array<VMValue>(repeating: .void, count: objLayout.fields.count)
            let bufVal = VMValue.buffer(elements: items.map { Optional($0) }, capacity: items.count)
            if let sIdx = objLayout.fieldIndex(named: "storage") { fieldVals[sIdx] = bufVal }
            if let lIdx = objLayout.fieldIndex(named: "len") { fieldVals[lIdx] = .int64(Int64(items.count)) }
            if let cIdx = objLayout.fieldIndex(named: "cap") { fieldVals[cIdx] = .int64(Int64(items.count)) }
            return .objectVal(typeID: resolvedOID, fields: fieldVals)
        }

        func makeStringArray(_ items: [String]) -> VMValue {
            makeArrayVMValue(items.map { .string($0) }, elemType: .string)
        }

        func makeReflectSideEffectArray(_ eff: LilaEffectSet, isPure: Bool) throws -> VMValue {
            guard let rseID = module.unionIDByName["ReflectSideEffect"] else {
                throw LilaCompileError.comptimeError("internal error: missing ReflectSideEffect union in IR module")
            }
            let rseLayout = module.unions[rseID]
            let variantNames = eff.reflectSideEffectVariantNames(isPure: isPure)
            var values: [VMValue] = []
            values.reserveCapacity(variantNames.count)
            for vName in variantNames {
                guard let vIdx = rseLayout.variantIndex(named: vName) else {
                    throw LilaCompileError.comptimeError("internal error: missing ReflectSideEffect.\(vName) variant")
                }
                values.append(.unionVal(typeID: rseID, variantIndex: vIdx, fields: []))
            }
            return makeArrayVMValue(values, elemType: .custom("ReflectSideEffect"))
        }

        func decodeReflectSideEffect(_ val: VMValue) throws -> String {
            guard let rseID = module.unionIDByName["ReflectSideEffect"] else {
                throw LilaCompileError.comptimeError("internal error: missing ReflectSideEffect union in IR module")
            }
            guard case .unionVal(let typeID, let vIdx, _) = val, typeID == rseID else {
                throw LilaCompileError.typeMismatch(expected: "ReflectSideEffect", actual: val.typeName(in: module))
            }
            let variants = module.unions[rseID].variants
            guard vIdx >= 0 && vIdx < variants.count else {
                throw LilaCompileError.comptimeError("internal error: invalid ReflectSideEffect variant index \(vIdx)")
            }
            return variants[vIdx].name
        }

        switch method {
        case "typeOf":
            return .reflectType(try resolveReflectTypeValue())

        case "name":
            return .string(try resolveReflectTypeValue().descriptionName)

        case "kind":
            let rawT = try resolveReflectTypeValue()
            let t: LilaType = {
                if case .localComposite(let inner) = rawT { return inner }
                return rawT
            }()
            if case .custom(let n) = t {
                if reflectMetadata.lookupNewtype(n) != nil { return .string("newtype") }
                if reflectMetadata.lookupStruct(n) != nil { return .string("struct") }
                if reflectMetadata.lookupObject(n) != nil { return .string("object") }
                if reflectMetadata.lookupUnion(n) != nil { return .string("union") }
            }
            if case .generic(let base, _) = t {
                if reflectMetadata.lookupStruct(base) != nil { return .string("struct") }
                if reflectMetadata.lookupObject(base) != nil { return .string("object") }
                if reflectMetadata.lookupUnion(base) != nil { return .string("union") }
            }
            if case .function = t { return .string("function") }
            if case .pointer = t { return .string("pointer") }
            if case .invocation = t { return .string("invocation") }
            if case .threadHandle = t { return .string("threadHandle") }
            if case .void = t { return .string("void") }
            return .string("primitive")

        case "isStruct":
            return .bool(lookupStructMeta(try resolveReflectTypeValue()) != nil)
        case "isObject":
            return .bool(lookupObjectMeta(try resolveReflectTypeValue()) != nil)
        case "isSynchronized":
            return .bool(lookupObjectMeta(try resolveReflectTypeValue())?.isSynchronized == true)
        case "isIsolated":
            return .bool(lookupObjectMeta(try resolveReflectTypeValue())?.isIsolated == true)
        case "isLocal":
            return .bool(reflectMetadata.containsLocalType(try resolveReflectTypeValue()))
        case "hasDeinit":
            return .bool(!reflectMetadata.satisfiesNoDeinit(try resolveReflectTypeValue()))
        case "isNoDeinit":
            return .bool(reflectMetadata.satisfiesNoDeinit(try resolveReflectTypeValue()))
        case "isFrozen":
            return .bool(reflectMetadata.isFrozenType(try resolveReflectTypeValue()))
        case "isUnion":
            return .bool(lookupUnionMeta(try resolveReflectTypeValue()) != nil)
        case "isNewtype":
            let t = try resolveReflectTypeValue()
            guard case .custom(let n) = t else { return .bool(false) }
            return .bool(reflectMetadata.lookupNewtype(n) != nil)
        case "isFunction":
            if case .function = try resolveReflectTypeValue() { return .bool(true) }
            return .bool(false)
        case "isPointer":
            if case .pointer = try resolveReflectTypeValue() { return .bool(true) }
            return .bool(false)
        case "isArray":
            return .bool(isArrayLikeType(try resolveReflectTypeValue()))
        case "isInvocation":
            if case .invocation = try resolveReflectTypeValue() { return .bool(true) }
            return .bool(false)
        case "isThreadHandle":
            if case .threadHandle = try resolveReflectTypeValue() { return .bool(true) }
            return .bool(false)
        case "isVoid":
            return .bool(try resolveReflectTypeValue() == .void)
        case "isConcrete":
            return .bool(isConcreteReflectType(try resolveReflectTypeValue()))

        case "pointee":
            let t = try resolveReflectTypeValue()
            guard case .pointer(_, let pointee) = t else {
                throw LilaCompileError.comptimeError("reflect.pointee requires a pointer type, found '\(t.descriptionName)'")
            }
            return .reflectType(pointee)

        case "pointerAccess":
            let t = try resolveReflectTypeValue()
            let variantName: String
            if case .pointer(let kind, _) = t {
                switch kind {
                case .single: variantName = "Single"
                case .multiple(isMutable: false): variantName = "Multiple"
                case .multiple(isMutable: true): variantName = "Isolated"
                case .sync: variantName = "Sync"
                case .local: variantName = "Local"
                }
            } else {
                variantName = "NotAPointer"
            }
            guard let rpaID = module.unionIDByName["ReflectPointerAccess"],
                  let variantIdx = module.unions[rpaID].variantIndex(named: variantName) else {
                throw LilaCompileError.comptimeError("internal error: missing ReflectPointerAccess union in IR module")
            }
            return .unionVal(typeID: rpaID, variantIndex: variantIdx, fields: [])

        case "isPointerMutable":
            let t = try resolveReflectTypeValue()
            guard case .pointer(let kind, _) = t else {
                throw LilaCompileError.comptimeError("reflect.isPointerMutable requires a pointer type, found '\(t.descriptionName)'")
            }
            return .bool(kind.isMutable)

        case "elementType":
            let t = try resolveReflectTypeValue()
            guard let elem = arrayElementType(t) else {
                throw LilaCompileError.comptimeError("reflect.elementType requires an Array, FixedArray, or __Buffer type, found '\(t.descriptionName)'")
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
            func substitute(_ type: LilaType, map: [String: LilaType]?) -> LilaType {
                guard let map else { return type }
                return LilaTypeChecker.substituteTypeRaw(type, map: map, selfType: t)
            }
            func uninstantiatedMap(_ typeParamNames: [String], specializedExists: Bool) -> [String: LilaType]? {
                guard case .generic(_, let typeArgs) = t, !specializedExists else { return nil }
                return Dictionary(zip(typeParamNames, typeArgs), uniquingKeysWith: { first, _ in first })
            }
            var items: [VMReflectFieldInfo] = []
            if let st = lookupStructMeta(t) {
                let subMap = uninstantiatedMap(st.typeParams.map(\.name), specializedExists: reflectMetadata.lookupStruct(LilaTypeChecker.mangleType(t)) != nil)
                items = st.fields.map {
                    let ft = substitute($0.type, map: subMap)
                    return VMReflectFieldInfo(name: $0.name, typeName: ft.descriptionName, fieldType: ft, isMutable: true, isPublic: true, isIsolated: false)
                }
            } else if let obj = lookupObjectMeta(t) {
                let subMap = uninstantiatedMap(obj.typeParams.map(\.name), specializedExists: reflectMetadata.lookupObject(LilaTypeChecker.mangleType(t)) != nil)
                items = obj.fields.map {
                    let ft = substitute($0.type, map: subMap)
                    return VMReflectFieldInfo(name: $0.name, typeName: ft.descriptionName, fieldType: ft, isMutable: $0.isMutable, isPublic: $0.visibility == .public, isIsolated: $0.visibility == .isolated)
                }
            }
            return makeArrayVMValue(items.map { .reflectFieldInfo($0) }, elemType: .reflectDescriptor(.fieldInfo))

        case "variants":
            let t = try resolveReflectTypeValue()
            var items: [VMReflectVariantInfo] = []
            if let u = lookupUnionMeta(t) {
                let subMap: [String: LilaType]?
                let genericArgs: [LilaType]?
                if case .generic(_, let typeArgs) = t, reflectMetadata.lookupUnion(LilaTypeChecker.mangleType(t)) == nil {
                    subMap = Dictionary(zip(u.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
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
            return makeArrayVMValue(items.map { .reflectVariantInfo($0) }, elemType: .reflectDescriptor(.variantInfo))

        case "params", "args":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(first)
            return makeArrayVMValue(meta.params.map { .reflectParamInfo($0) }, elemType: .reflectDescriptor(.paramInfo))

        case "returnType":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.returnType requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(first)
            return .reflectType(meta.returnType)

        case "getFuncSideEffects":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.getFuncSideEffects requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(first)
            return try makeReflectSideEffectArray(meta.effectiveEffects, isPure: meta.isPure)

        case "getObjSideEffects":
            let t = try resolveReflectTypeValue()
            guard let obj = lookupObjectMeta(t) else {
                return try makeReflectSideEffectArray(.none, isPure: false)
            }
            let objDefault: LilaEffectSet = obj.isSynchronized ? .none : .outside
            return try makeReflectSideEffectArray(
                obj.annotations.effectiveEffects(default: objDefault),
                isPure: obj.annotations.isPure
            )

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let ann: LilaAnnotations
            let eff: LilaEffectSet
            let pure: Bool
            var extraArg: VMValue? = (method == "hasAnnotation" || method == "hasSideEffect") ? args.last : nil

            func metaForType(_ t: LilaType) -> (LilaAnnotations, LilaEffectSet, Bool) {
                if case .function(_, _, let fnEff, let fnPure) = t {
                    var names: [String] = []
                    if fnPure { names.append("pure") }
                    if !fnPure && fnEff != .outside { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: fnEff, isPure: fnPure, rawNames: names), fnEff, fnPure)
                } else if case .invocation(_, let invEff, let invPure) = t {
                    var names: [String] = []
                    if invPure { names.append("pure") }
                    if !invPure && invEff != .outside { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: invEff, isPure: invPure, rawNames: names), invEff, invPure)
                } else if let obj = lookupObjectMeta(t) {
                    let objDefault: LilaEffectSet = obj.isSynchronized ? .none : .outside
                    return (obj.annotations, obj.annotations.effectiveEffects(default: objDefault), obj.annotations.isPure)
                } else {
                    return (.empty, .outside, false)
                }
            }

            if let t = targetType {
                (ann, eff, pure) = metaForType(t)
                extraArg = args.first
            } else {
                guard let first = args.first else {
                    throw LilaCompileError.comptimeError("reflect.\(method) requires a target")
                }
                if case .reflectType(let t) = first {
                    (ann, eff, pure) = metaForType(t)
                } else {
                    let meta = try resolveCallableOrInvocationMetadata(first)
                    ann = meta.annotations
                    eff = meta.effectiveEffects
                    pure = meta.isPure
                }
                if args.count > 1 { extraArg = args[1] }
            }

            switch method {
            case "annotations":
                return makeStringArray(ann.rawNames)
            case "sideEffects":
                return try makeReflectSideEffectArray(eff, isPure: pure)
            case "isPure":
                return .bool(pure)
            case "hasAnnotation":
                guard let sVal = extraArg, case .string(let needle) = sVal else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: extraArg?.typeName(in: module) ?? "Void")
                }
                return .bool(ann.rawNames.contains(needle))
            case "hasSideEffect":
                guard let effVal = extraArg else {
                    throw LilaCompileError.comptimeError("reflect.hasSideEffect requires a ReflectSideEffect argument")
                }
                let variantName = try decodeReflectSideEffect(effVal)
                switch variantName {
                case "Pure":
                    return .bool(pure)
                case "NoneEffect":
                    return .bool(eff.isEmpty)
                default:
                    guard let requiredEff = LilaEffect(reflectVariantName: variantName) else {
                        return .bool(false)
                    }
                    return .bool(eff.permits(requiredEff))
                }
            default:
                return .void
            }

        case "callerSideEffects":
            return try makeReflectSideEffectArray(currentCallerEffects, isPure: currentCallerIsPure)

        case "callerPermitsSideEffect":
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.callerPermitsSideEffect requires a ReflectSideEffect argument")
            }
            let variantName = try decodeReflectSideEffect(first)
            switch variantName {
            case "Pure":
                return .bool(true)
            case "NoneEffect":
                return .bool(!currentCallerIsPure)
            default:
                guard let requiredEff = LilaEffect(reflectVariantName: variantName) else {
                    return .bool(false)
                }
                return .bool(!currentCallerIsPure && currentCallerEffects.permits(requiredEff))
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
        func evalIndex(_ count: Int) throws -> Int {
            guard args.count == 1, case .int64(let idx) = args[0] else {
                throw LilaCompileError.comptimeError("expected Int index argument for '.\(method)'")
            }
            guard idx >= 0 && Int(idx) < count else {
                throw LilaCompileError.comptimeError("reflection index \(idx) out of bounds (count: \(count))")
            }
            return Int(idx)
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
        case (.reflectParamInfo(let p), "access"): return .string(p.access)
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
        var lowererBox: LilaIRLowerer? = nil
        var bcModule = BytecodeModule()
        var vmBox: LilaVM? = nil
        var currentInvParams: [String: InvocationDescriptor] = [:]

        mutating func ensureVM() throws -> (LilaIRLowerer, LilaVM) {
            if let l = lowererBox, let v = vmBox {
                return (l, v)
            }
            let lowerer = LilaIRLowerer(
                specializedInvocationParams: typeEnv.specializedInvocationParams,
                comptimeInvocationLiterals: typeEnv.comptimeInvocationLiterals
            )
            let allDecls = Array(typeEnv.cachedMonoDecls.values) + typeEnv.cachedComptimeDecls + statements
            var comptimeDecls: [LilaStmt] = []
            for (canonical, sig) in typeEnv.comptimeFunctions {
                if let body = sig.comptimeBody {
                    comptimeDecls.append(.funcDecl(
                        visibility: .private,
                        annotations: sig.annotations,
                        isComptime: true,
                        name: canonical,
                        typeParams: [],
                        params: sig.params,
                        returnType: sig.returnType,
                        isSingleExprBody: sig.isSingleExprBody,
                        body: body,
                        whereDecls: []
                    ))
                }
            }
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
            try lowerer.registerComptimeEnvironment(
                declarations: loweredEnv.statements,
                exprTypes: loweredEnv.exprTypes,
                externalGlobals: externalGlobals
            )
            bcModule = LilaBytecodeCompiler.compile(lowerer.module)
            let vm = LilaVM(
                module: bcModule,
                mode: .comptime(host: host, maxSteps: maxSteps, maxCallDepth: maxCallDepth)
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
                startingExprID: lowerer.nextExprID
            )
            let thunkID = try lowerer.compileComptimeBlock(
                converted.statements,
                exprTypes: converted.exprTypes,
                invParams: currentInvParams
            )
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            _ = try vm.runSync(funcID: thunkID)
        }

        mutating func runExprValue(_ expr: LilaExpr) throws -> VMValue {
            let (lowerer, vm) = try ensureVM()
            let converted = try LoweredASTBuilder.lowerExpr(
                expr,
                typeEnv: typeEnv,
                existingModule: lowerer.module,
                allowComptimeNodes: true,
                startingExprID: lowerer.nextExprID
            )
            let thunkID = try lowerer.compileComptimeExpr(
                converted.expr,
                exprTypes: converted.exprTypes,
                invParams: currentInvParams
            )
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            return try vm.runSync(funcID: thunkID)
        }

        mutating func runExpr(_ expr: LilaExpr) throws -> LilaExpr {
            let val = try runExprValue(expr)
            return try vmValueToExpr(val, module: bcModule)
        }

        mutating func rewriteMethodsAndOps(
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            defaultEffects: LilaEffectSet,
            defaultIsPure: Bool
        ) throws -> ([LilaObjectMethod], [LilaOperatorDecl]) {
            var loweredMethods: [LilaObjectMethod] = []
            loweredMethods.reserveCapacity(methods.count)
            for m in methods {
                host.currentCallerIsPure = defaultIsPure || m.annotations.isPure
                host.currentCallerEffects = host.currentCallerIsPure ? .none : m.annotations.effectiveEffects(default: defaultEffects)
                loweredMethods.append(try rewriteObjectMethod(m))
            }
            var loweredOps: [LilaOperatorDecl] = []
            loweredOps.reserveCapacity(operators.count)
            for op in operators {
                host.currentCallerIsPure = defaultIsPure || op.annotations.isPure
                host.currentCallerEffects = host.currentCallerIsPure ? .none : op.annotations.effectiveEffects(default: defaultEffects)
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
                let savedPure = host.currentCallerIsPure
                let savedInv = currentInvParams
                host.currentCallerIsPure = typeEnv.specializedCallerIsPure[name] ?? ann.isPure
                host.currentCallerEffects = typeEnv.specializedCallerEffects[name]
                    ?? ann.effectiveEffects(default: name == "main" ? .all : .outside)
                currentInvParams = typeEnv.specializedInvocationParams[name] ?? [:]
                defer {
                    host.currentCallerEffects = savedEff
                    host.currentCallerIsPure = savedPure
                    currentInvParams = savedInv
                }
                return try stmt.mapChildren(&self)

            case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDef, let deinitDecl, let methods, let ops, let whereDecls):
                let hasComptimeOnlyMember = fields.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) }) ||
                    methods.contains(where: {
                        LilaTypeChecker.containsComptimeOnlyType($0.returnType) ||
                        $0.params.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) })
                    })
                if hasComptimeOnlyMember {
                    return nil
                }
                let objDefault = ann.effectiveEffects(default: isSync ? .none : .outside)
                let savedEff = host.currentCallerEffects
                let savedPure = host.currentCallerIsPure
                defer {
                    host.currentCallerEffects = savedEff
                    host.currentCallerIsPure = savedPure
                }

                var loweredFields: [LilaObjectField] = []
                loweredFields.reserveCapacity(fields.count)
                for f in fields {
                    host.currentCallerEffects = .none
                    host.currentCallerIsPure = false
                    loweredFields.append(try rewriteObjectField(f))
                }
                var loweredInit: LilaObjectInit? = nil
                if let id = initDef {
                    host.currentCallerIsPure = ann.isPure || id.annotations.isPure
                    host.currentCallerEffects = host.currentCallerIsPure ? .none : id.annotations.effectiveEffects(default: objDefault)
                    loweredInit = try rewriteObjectInit(id)
                }
                var loweredDeinit: LilaObjectDeinit? = nil
                if let dd = deinitDecl {
                    host.currentCallerIsPure = ann.isPure || dd.annotations.isPure
                    host.currentCallerEffects = host.currentCallerIsPure ? .none : dd.annotations.effectiveEffects(default: objDefault)
                    loweredDeinit = try rewriteObjectDeinit(dd)
                }
                let (loweredMethods, loweredOps) = try rewriteMethodsAndOps(
                    methods: methods,
                    operators: ops,
                    defaultEffects: objDefault,
                    defaultIsPure: ann.isPure
                )
                host.currentCallerEffects = objDefault
                host.currentCallerIsPure = ann.isPure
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

            case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                let hasComptimeOnlyMember = methods.contains(where: {
                    LilaTypeChecker.containsComptimeOnlyType($0.returnType) ||
                    $0.params.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) })
                })
                if hasComptimeOnlyMember {
                    return nil
                }
                let unionDefault = ann.effectiveEffects(default: .outside)
                let savedEff = host.currentCallerEffects
                let savedPure = host.currentCallerIsPure
                defer {
                    host.currentCallerEffects = savedEff
                    host.currentCallerIsPure = savedPure
                }
                let (loweredMethods, loweredOps) = try rewriteMethodsAndOps(
                    methods: methods,
                    operators: ops,
                    defaultEffects: unionDefault,
                    defaultIsPure: ann.isPure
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

            case .expr(.comptimeExpr(let inner)):
                let val = try runExprValue(inner)
                if case .void = val {
                    return nil
                }
                return .expr(try vmValueToExpr(val, module: bcModule))

            default:
                return try stmt.mapChildren(&self)
            }
        }

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            if case .comptimeExpr(let inner) = expr {
                return try runExpr(inner)
            }
            return try expr.mapChildren(&self)
        }
    }

    /// Evaluates all `comptime { ... }` blocks and `comptime <expr>` nodes in `statements`
    /// using the unified `LilaIR` -> `LilaBytecode` -> `LilaVM (.comptime)` pipeline.
    public static func evaluatePass(
        statements: [LilaStmt],
        typeEnv: LilaTypeEnv
    ) throws -> [LilaStmt] {
        let host = ComptimeVMHost(reflectMetadata: typeEnv.exportReflectMetadata())
        var rewriter = ComptimeRewriter(statements: statements, typeEnv: typeEnv, host: host)
        return try rewriter.rewriteStmts(statements)
    }

    private static func vmValueToExpr(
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

        case .closure(let fid, let caps):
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

        case .structVal(let tid, let fields):
            let st = module.structs[tid]
            let args = try zip(st.fields, fields).map { f, fVal in
                LilaCallArg(label: f.name, expr: try vmValueToExpr(fVal, module: module))
            }
            return .call(name: st.name, args: args)

        case .objectVal(let tid, let fields, _):
            let obj = module.objects[tid]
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

        case .buffer(let elements, let capacity):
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

        case .unionVal(let tid, let vIdx, let fieldValues):
            let u = module.unions[tid]
            let variant = u.variants[vIdx]
            let args = try fieldValues.map { fVal in
                LilaCallArg(label: nil, expr: try vmValueToExpr(fVal, module: module))
            }
            return .constructUnion(typeName: u.name, variant: variant.name, args: args)

        case .pointer, .invocation, .threadHandle, .syncObject, .ref, .captureCell:
            throw LilaCompileError.comptimeUnsupportedOperation("pointer, handle, or synchronized object value cannot escape compile time")
        }
    }
}
