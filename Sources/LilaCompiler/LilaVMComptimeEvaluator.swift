// LilaVMComptimeEvaluator.swift
//
// Pass 5 compile-time execution engine powered by LilaIRLowerer + LilaBytecodeCompiler + LilaVM (.comptime mode).
// Evaluates `comptime { ... }` blocks and folds `comptime <expr>` expressions into
// lowered constant AST nodes before runtime execution, enforcing step and recursion bounds.

import Foundation

public final class ComptimeVMHost: ComptimeVMHostProtocol, @unchecked Sendable {
    public let typeEnv: LilaTypeEnv
    public var currentCallerEffects: LilaEffectSet = .none
    weak var lowerer: LilaIRLowerer?
    weak var vm: LilaVM?

    public init(typeEnv: LilaTypeEnv) {
        self.typeEnv = typeEnv
    }

    public func evaluateReflect(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule
    ) throws -> VMValue {
        func lookupObjectMeta(_ type: LilaType) -> CheckedObjectDef? {
            switch type {
            case .custom(let n):
                return typeEnv.lookupObject(n)
            case .generic(let base, _):
                return typeEnv.lookupObject(LilaTypeChecker.mangleType(type)) ?? typeEnv.lookupObject(base)
            default:
                return nil
            }
        }

        func lookupStructMeta(_ type: LilaType) -> CheckedStructDef? {
            switch type {
            case .custom(let n):
                return typeEnv.lookupStruct(n)
            case .generic(let base, _):
                return typeEnv.lookupStruct(LilaTypeChecker.mangleType(type)) ?? typeEnv.lookupStruct(base)
            default:
                return nil
            }
        }

        func lookupUnionMeta(_ type: LilaType) -> CheckedUnionDef? {
            switch type {
            case .custom(let n):
                return typeEnv.lookupUnion(n)
            case .generic(let base, _):
                return typeEnv.lookupUnion(LilaTypeChecker.mangleType(type)) ?? typeEnv.lookupUnion(base)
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
                if let obj = typeEnv.lookupObject(n),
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
                return typeEnv.lookupStruct(n) != nil || typeEnv.lookupObject(n) != nil ||
                    typeEnv.lookupUnion(n) != nil || typeEnv.lookupNewtype(n) != nil
            case .generic(_, let args):
                return args.allSatisfy { arg in
                    if case .constant = arg { return true }
                    return isConcreteReflectType(arg)
                }
            case .buffer(let elem):
                return isConcreteReflectType(elem)
            case .pointer(_, let pointee):
                return isConcreteReflectType(pointee)
            case .function(let params, let ret, _, _):
                return params.allSatisfy(isConcreteReflectType) && isConcreteReflectType(ret)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return isConcreteReflectType(ret)
            case .localComposite(let inner):
                return isConcreteReflectType(inner)
            default:
                return true
            }
        }

        func makeParamInfo(from p: LilaParam) -> VMReflectParamInfo {
            let accessStr: String
            switch p.type.pointerKind {
            case .single?: accessStr = "single"
            case .multiple?: accessStr = "multiple"
            case .sync?: accessStr = "sync"
            case .local?: accessStr = "local"
            case .isolated?: accessStr = "isolated"
            case nil: accessStr = "value"
            }
            return VMReflectParamInfo(
                name: p.name,
                typeName: p.type.descriptionName,
                paramType: p.type,
                access: accessStr,
                isMutable: p.type.pointerKind?.isMutable ?? false,
                isTransferred: p.isTake
            )
        }

        func makeParamInfo(from p: IRParam) -> VMReflectParamInfo {
            let accessStr: String
            switch p.lilaType.pointerKind {
            case .single?: accessStr = "single"
            case .multiple?: accessStr = "multiple"
            case .sync?: accessStr = "sync"
            case .local?: accessStr = "local"
            case .isolated?: accessStr = "isolated"
            case nil: accessStr = "value"
            }
            return VMReflectParamInfo(
                name: p.name,
                typeName: p.lilaType.descriptionName,
                paramType: p.lilaType,
                access: accessStr,
                isMutable: p.lilaType.pointerKind?.isMutable ?? false,
                isTransferred: p.isTake
            )
        }

        func resolveCallableOrInvocationMetadata(_ val: VMValue) throws -> (params: [VMReflectParamInfo], returnType: LilaType, annotations: LilaAnnotations, effectiveEffects: LilaEffectSet) {
            switch val {
            case .closure(let fid, _):
                let fn = module.functions[fid]
                if let sig = typeEnv.lookupFunctionByCanonical(fn.name) {
                    return (sig.params.map(makeParamInfo), sig.returnType, sig.annotations, LilaTypeChecker.effectiveEffects(for: sig))
                }
                return (fn.params.map(makeParamInfo), fn.returnType, fn.annotations, fn.effects)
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
                return (items, desc.returnType, desc.annotations, desc.effectiveEffects)
            default:
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: val.typeName(in: module))
            }
        }

        func makeArrayVMValue(_ items: [VMValue], elemType: LilaType) -> VMValue {
            let typeName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [elemType]))
            var oid = module.objectIDByName[typeName]
            var activeModule = module
            if oid == nil, let lowerer {
                let newID = lowerer.module.objects.count
                let fields = [
                    IRObjectFieldLayout(name: "storage", type: .buffer(elemType), irType: .buffer(.any), isMutable: true, visibility: .private),
                    IRObjectFieldLayout(name: "len", type: .int64, irType: .int64, isMutable: true, visibility: .private),
                    IRObjectFieldLayout(name: "cap", type: .int64, irType: .int64, isMutable: true, visibility: .private),
                ]
                lowerer.module.objects.append(IRObjectLayout(id: newID, name: typeName, isSynchronized: false, fields: fields))
                lowerer.module.objectIDByName[typeName] = newID
                var synced = activeModule
                LilaBytecodeCompiler.sync(from: lowerer.module, into: &synced)
                vm?.updateModule(synced)
                activeModule = synced
                oid = newID
            }
            guard let resolvedOID = oid else {
                return .buffer(elements: items.map { Optional($0) }, capacity: items.count)
            }
            let objLayout = activeModule.objects[resolvedOID]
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
                if typeEnv.lookupNewtype(n) != nil { return .string("newtype") }
                if typeEnv.lookupStruct(n) != nil { return .string("struct") }
                if typeEnv.lookupObject(n) != nil { return .string("object") }
                if typeEnv.lookupUnion(n) != nil { return .string("union") }
            }
            if case .generic(let base, _) = t {
                if typeEnv.lookupStruct(base) != nil { return .string("struct") }
                if typeEnv.lookupObject(base) != nil { return .string("object") }
                if typeEnv.lookupUnion(base) != nil { return .string("union") }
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
            return .bool(LilaTypeChecker.containsLocalType(try resolveReflectTypeValue(), env: typeEnv))
        case "hasDeinit":
            return .bool(!LilaTypeChecker.satisfiesNoDeinit(try resolveReflectTypeValue(), env: typeEnv))
        case "isFrozen":
            return .bool(LilaTypeChecker.isFrozenType(try resolveReflectTypeValue(), env: typeEnv))
        case "isUnion":
            return .bool(lookupUnionMeta(try resolveReflectTypeValue()) != nil)
        case "isNewtype":
            let t = try resolveReflectTypeValue()
            guard case .custom(let n) = t else { return .bool(false) }
            return .bool(typeEnv.lookupNewtype(n) != nil)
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
            let variantIdx: Int
            if case .pointer(let kind, _) = t {
                switch kind {
                case .single: variantIdx = 0
                case .multiple: variantIdx = 1
                case .sync: variantIdx = 2
                case .local: variantIdx = 3
                case .isolated: variantIdx = 5
                }
            } else {
                variantIdx = 4
            }
            guard let rpaID = module.unionIDByName["ReflectPointerAccess"] else {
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
            guard case .custom(let n) = t, let nt = typeEnv.lookupNewtype(n) else {
                throw LilaCompileError.comptimeError("reflect.underlyingType requires a newtype, found '\(t.descriptionName)'")
            }
            return .reflectType(nt.immediateUnderlying)

        case "fields":
            let t = try resolveReflectTypeValue()
            var items: [VMReflectFieldInfo] = []
            if let st = lookupStructMeta(t) {
                let rawFields = st.fields
                if case .generic(_, let typeArgs) = t, typeEnv.lookupStruct(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(st.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = rawFields.map {
                        let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                        return VMReflectFieldInfo(name: $0.name, typeName: ft.descriptionName, fieldType: ft, isMutable: true, isPublic: true, isIsolated: false)
                    }
                } else {
                    items = rawFields.map {
                        VMReflectFieldInfo(name: $0.name, typeName: $0.type.descriptionName, fieldType: $0.type, isMutable: true, isPublic: true, isIsolated: false)
                    }
                }
            } else if let obj = lookupObjectMeta(t) {
                if case .generic(_, let typeArgs) = t, typeEnv.lookupObject(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(obj.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = obj.fields.map {
                        let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                        return VMReflectFieldInfo(name: $0.name, typeName: ft.descriptionName, fieldType: ft, isMutable: $0.isMutable, isPublic: $0.visibility == .public, isIsolated: $0.visibility == .isolated)
                    }
                } else {
                    items = obj.fields.map {
                        VMReflectFieldInfo(name: $0.name, typeName: $0.type.descriptionName, fieldType: $0.type, isMutable: $0.isMutable, isPublic: $0.visibility == .public, isIsolated: $0.visibility == .isolated)
                    }
                }
            }
            return makeArrayVMValue(items.map { .reflectFieldInfo($0) }, elemType: .reflectDescriptor(.fieldInfo))

        case "variants":
            let t = try resolveReflectTypeValue()
            var items: [VMReflectVariantInfo] = []
            if let u = lookupUnionMeta(t) {
                if case .generic(_, let typeArgs) = t, typeEnv.lookupUnion(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(u.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = u.variants.map { v in
                        if u.name == "Result", v.name == "Ok", typeArgs.count >= 1,
                           typeArgs[0] == .void || typeEnv.eraseToRuntimeType(typeArgs[0]) == .void {
                            return VMReflectVariantInfo(name: v.name, fields: [])
                        }
                        return VMReflectVariantInfo(
                            name: v.name,
                            fields: v.fields.map {
                                let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                                return ($0.name, ft.descriptionName, ft)
                            }
                        )
                    }
                } else {
                    items = u.variants.map { v in
                        VMReflectVariantInfo(name: v.name, fields: v.fields.map { ($0.name, $0.type.descriptionName, $0.type) })
                    }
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
            return makeStringArray(meta.effectiveEffects.names)

        case "getObjSideEffects":
            let t = try resolveReflectTypeValue()
            guard let obj = lookupObjectMeta(t) else {
                return makeStringArray([])
            }
            return makeStringArray(obj.annotations.effectiveEffects(default: .none).names)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let ann: LilaAnnotations
            let eff: LilaEffectSet
            let pure: Bool
            var extraArg: VMValue? = (method == "hasAnnotation" || method == "hasSideEffect") ? args.last : nil

            func metaForType(_ t: LilaType) -> (LilaAnnotations, LilaEffectSet, Bool) {
                if case .function(_, _, let fnEff, let fnPure) = t {
                    var names: [String] = []
                    if fnPure { names.append("pure") }
                    if fnEff != .none { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: fnEff, isPure: fnPure, rawNames: names), fnEff, fnPure)
                } else if case .invocation(_, let invEff, let invPure) = t {
                    var names: [String] = []
                    if invPure { names.append("pure") }
                    if invEff != .none { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: invEff, isPure: invPure, rawNames: names), invEff, invPure)
                } else if let obj = lookupObjectMeta(t) {
                    return (obj.annotations, obj.annotations.effectiveEffects(default: .none), obj.annotations.isPure)
                } else {
                    return (.empty, .none, false)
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
                    pure = meta.annotations.isPure
                }
                if args.count > 1 { extraArg = args[1] }
            }

            switch method {
            case "annotations":
                return makeStringArray(ann.rawNames)
            case "sideEffects":
                return makeStringArray(eff.names)
            case "isPure":
                return .bool(pure)
            case "hasAnnotation":
                guard let sVal = extraArg, case .string(let needle) = sVal else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: extraArg?.typeName(in: module) ?? "Void")
                }
                return .bool(ann.rawNames.contains(needle))
            case "hasSideEffect":
                guard let sVal = extraArg, case .string(let needle) = sVal else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: extraArg?.typeName(in: module) ?? "Void")
                }
                if let requiredEff = LilaEffect(sourceName: needle) {
                    return .bool(eff.permits(requiredEff))
                }
                return .bool(false)
            default:
                return .void
            }

        case "callerSideEffects":
            return makeStringArray(currentCallerEffects.names)

        case "callerPermitsSideEffect":
            guard let first = args.first, case .string(let needle) = first else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: args.first?.typeName(in: module) ?? "Void")
            }
            if let requiredEff = LilaEffect(sourceName: needle) {
                return .bool(currentCallerEffects.permits(requiredEff))
            }
            return .bool(false)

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

    /// Evaluates all `comptime { ... }` blocks and `comptime <expr>` nodes in `statements`
    /// using the unified `LilaIR` -> `LilaBytecode` -> `LilaVM (.comptime)` pipeline.
    public static func evaluatePass(
        statements: [LilaStmt],
        typeEnv: LilaTypeEnv
    ) throws -> [LilaStmt] {
        let host = ComptimeVMHost(typeEnv: typeEnv)
        var lowererBox: LilaIRLowerer? = nil
        var bcModule = BytecodeModule()
        var vmBox: LilaVM? = nil

        func ensureVM() throws -> (LilaIRLowerer, LilaVM) {
            if let l = lowererBox, let v = vmBox {
                return (l, v)
            }
            let lowerer = LilaIRLowerer(
                specializedInvocationParams: typeEnv.specializedInvocationParams,
                comptimeInvocationLiterals: typeEnv.comptimeInvocationLiterals
            )
            let allDecls = Array(typeEnv.cachedMonoDecls.values) + typeEnv.cachedComptimeDecls + statements
            let externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = (typeEnv.scopes.first?.variables ?? [:])
                .sorted(by: { $0.key < $1.key })
                .map { (name: $0.key, type: $0.value.type, isMutable: $0.value.isMutable) }
            try lowerer.registerComptimeEnvironment(
                declarations: allDecls,
                comptimeFunctions: typeEnv.comptimeFunctions,
                externalGlobals: externalGlobals
            )
            bcModule = LilaBytecodeCompiler.compile(lowerer.module)
            let vm = LilaVM(
                module: bcModule,
                mode: .comptime(host: host, maxSteps: maxSteps, maxCallDepth: maxCallDepth)
            )
            host.lowerer = lowerer
            host.vm = vm
            lowererBox = lowerer
            vmBox = vm
            return (lowerer, vm)
        }

        var currentInvParams: [String: InvocationDescriptor] = [:]

        func runBlock(_ body: [LilaStmt]) throws {
            let (lowerer, vm) = try ensureVM()
            let thunkID = try lowerer.compileComptimeBlock(body, invParams: currentInvParams)
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            _ = try vm.runSync(funcID: thunkID)
            bcModule = vm.module
        }

        func runExpr(_ expr: LilaExpr) throws -> LilaExpr {
            let (lowerer, vm) = try ensureVM()
            let thunkID = try lowerer.compileComptimeExpr(expr, invParams: currentInvParams)
            LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
            vm.updateModule(bcModule)
            let val = try vm.runSync(funcID: thunkID)
            bcModule = vm.module
            return try vmValueToExpr(val, module: bcModule, typeEnv: typeEnv)
        }

        func lowerStmts(_ stmts: [LilaStmt]) throws -> [LilaStmt] {
            var out: [LilaStmt] = []
            for stmt in stmts {
                if let lowered = try lowerStmt(stmt) {
                    out.append(lowered)
                }
            }
            return out
        }

        func lowerStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            switch stmt {
            case .comptimeBlock(let body):
                try runBlock(body)
                return nil

            case .block(let body):
                return .block(try lowerStmts(body))

            case .letDecl(let vis, let name, let type, let value):
                let loweredVal = try lowerExpr(value)
                // If an immutable global's initializer contained comptimeExpr, keep IR global init in sync?
                //Note: immutable globals evaluated lazily read their original expression, which if it had
                //nested comptimeExprs already executes them via comptimeExpr lowering in LilaIRLowerer!
                return .letDecl(visibility: vis, name: name, type: type, value: loweredVal)

            case .varDecl(let name, let type, let value):
                return .varDecl(name: name, type: type, value: try lowerExpr(value))

            case .assignment(let name, let value):
                return .assignment(name: name, value: try lowerExpr(value))

            case .memberAssignment(let target, let member, let value):
                return .memberAssignment(
                    target: try lowerExpr(target),
                    member: member,
                    value: try lowerExpr(value)
                )

            case .ifElse(let cond, let thenBranch, let elseBranch):
                return .ifElse(
                    cond: try lowerExpr(cond),
                    thenBranch: try lowerStmts(thenBranch),
                    elseBranch: try elseBranch.map { try lowerStmts($0) }
                )

            case .whileLoop(let cond, let body):
                return .whileLoop(cond: try lowerExpr(cond), body: try lowerStmts(body))

            case .forLoop(let varName, let start, let end, let body):
                return .forLoop(
                    varName: varName,
                    start: try lowerExpr(start),
                    end: try lowerExpr(end),
                    body: try lowerStmts(body)
                )

            case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
                return .forRangeLoop(
                    varName: varName,
                    start: try lowerExpr(start),
                    end: try lowerExpr(end),
                    isInclusive: isInclusive,
                    body: try lowerStmts(body)
                )

            case .returnStmt(let expr):
                return .returnStmt(try expr.map { try lowerExpr($0) })

            case .matchStmt(let subject, let arms):
                let loweredSub = try lowerExpr(subject)
                let loweredArms = try arms.map { arm in
                    LilaMatchArm(
                        pattern: arm.pattern,
                        guardExpr: try arm.guardExpr.map { try lowerExpr($0) },
                        body: try lowerStmts(arm.body),
                        visibleModuleNames: arm.visibleModuleNames,
                        borrowedBindings: arm.borrowedBindings
                    )
                }
                return .matchStmt(subject: loweredSub, arms: loweredArms)

            case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                if isCt { return nil }
                let savedEff = host.currentCallerEffects
                let savedInv = currentInvParams
                host.currentCallerEffects = typeEnv.specializedCallerEffects[name]
                    ?? ann.effectiveEffects(default: name == "main" ? .all : .none)
                currentInvParams = typeEnv.specializedInvocationParams[name] ?? [:]
                defer {
                    host.currentCallerEffects = savedEff
                    currentInvParams = savedInv
                }
                let loweredBody = try lowerStmts(body)
                let loweredWhere = try lowerStmts(whereDecls)
                return .funcDecl(
                    visibility: vis,
                    annotations: ann,
                    isComptime: false,
                    name: name,
                    typeParams: tp,
                    params: params,
                    returnType: ret,
                    body: loweredBody,
                    whereDecls: loweredWhere
                )

            case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDef, let deinitDecl, let methods, let ops, let whereDecls):
                let hasComptimeOnlyMember = fields.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) }) ||
                    methods.contains(where: {
                        LilaTypeChecker.containsComptimeOnlyType($0.returnType) ||
                        $0.params.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) })
                    })
                if hasComptimeOnlyMember {
                    return nil
                }
                let objDefault = ann.effectiveEffects(default: .none)
                let savedEff = host.currentCallerEffects
                defer { host.currentCallerEffects = savedEff }
                let loweredFields = try fields.map { f in
                    host.currentCallerEffects = .none
                    return LilaObjectField(
                        visibility: f.visibility,
                        isMutable: f.isMutable,
                        name: f.name,
                        type: f.type,
                        defaultValue: try f.defaultValue.map { try lowerExpr($0) }
                    )
                }
                let loweredInit = try initDef.map { id in
                    host.currentCallerEffects = id.annotations.effectiveEffects(default: objDefault)
                    return LilaObjectInit(
                        annotations: id.annotations,
                        visibility: id.visibility,
                        params: id.params,
                        body: try lowerStmts(id.body)
                    )
                }
                let loweredDeinit = try deinitDecl.map { dd in
                    host.currentCallerEffects = dd.annotations.effectiveEffects(default: objDefault)
                    return LilaObjectDeinit(
                        annotations: dd.annotations,
                        body: try lowerStmts(dd.body)
                    )
                }
                let loweredMethods = try methods.map { m in
                    host.currentCallerEffects = m.annotations.effectiveEffects(default: objDefault)
                    return LilaObjectMethod(
                        annotations: m.annotations,
                        visibility: m.visibility,
                        isMutating: m.isMutating,
                        name: m.name,
                        params: m.params,
                        returnType: m.returnType,
                        body: try lowerStmts(m.body)
                    )
                }
                let loweredOps = try ops.map { op in
                    host.currentCallerEffects = op.annotations.effectiveEffects(default: objDefault)
                    return LilaOperatorDecl(
                        annotations: op.annotations,
                        visibility: op.visibility,
                        op: op.op,
                        params: op.params,
                        returnType: op.returnType,
                        body: try lowerStmts(op.body)
                    )
                }
                let loweredWhere = try lowerStmts(whereDecls)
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
                let unionDefault = ann.effectiveEffects(default: .none)
                let savedEff = host.currentCallerEffects
                defer { host.currentCallerEffects = savedEff }
                let loweredMethods = try methods.map { m in
                    host.currentCallerEffects = m.annotations.effectiveEffects(default: unionDefault)
                    return LilaObjectMethod(
                        annotations: m.annotations,
                        visibility: m.visibility,
                        isMutating: m.isMutating,
                        name: m.name,
                        params: m.params,
                        returnType: m.returnType,
                        body: try lowerStmts(m.body)
                    )
                }
                let loweredOps = try ops.map { op in
                    host.currentCallerEffects = op.annotations.effectiveEffects(default: unionDefault)
                    return LilaOperatorDecl(
                        annotations: op.annotations,
                        visibility: op.visibility,
                        op: op.op,
                        params: op.params,
                        returnType: op.returnType,
                        body: try lowerStmts(op.body)
                    )
                }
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

            case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                let loweredDeinit = try deinitBody.map { try lowerStmts($0) }
                return .structDecl(visibility: vis, isLocal: isLocal, name: name, typeParams: tp, conformances: conf, fields: fields, deinitBody: loweredDeinit)

            case .expr(let expr):
                if case .comptimeExpr(let inner) = expr {
                    let (lowerer, vm) = try ensureVM()
                    let thunkID = try lowerer.compileComptimeExpr(inner, invParams: currentInvParams)
                    LilaBytecodeCompiler.sync(from: lowerer.module, into: &bcModule)
                    vm.updateModule(bcModule)
                    let val = try vm.runSync(funcID: thunkID)
                    bcModule = vm.module
                    if case .void = val {
                        return nil
                    }
                    return .expr(try vmValueToExpr(val, module: bcModule, typeEnv: typeEnv))
                }
                return .expr(try lowerExpr(expr))

            case .breakStmt, .continueStmt,
                 .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
                 .moduleHeader, .moduleDecl, .openDecl, .subscriptAssignment, .forEachLoop,
                 .strictnessDirective, .documented, .closureDecl, .stmtWithWhere:
                return stmt
            }
        }

        func lowerExpr(_ expr: LilaExpr) throws -> LilaExpr {
            switch expr {
            case .comptimeExpr(let inner):
                return try runExpr(inner)

            case .numericConvert(let target, let inner):
                return .numericConvert(target: target, expr: try lowerExpr(inner))

            case .unary(let op, let inner):
                return .unary(op: op, expr: try lowerExpr(inner))

            case .binary(let op, let lhs, let rhs):
                return .binary(op: op, lhs: try lowerExpr(lhs), rhs: try lowerExpr(rhs))

            case .call(let name, let args):
                return .call(
                    name: name,
                    args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .genericCall(let name, let ta, let args):
                return .genericCall(
                    name: name,
                    typeArgs: ta,
                    args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .callValue(let callee, let args):
                return .callValue(
                    callee: try lowerExpr(callee),
                    args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .memberAccess(let target, let member):
                return .memberAccess(target: try lowerExpr(target), member: member)

            case .methodCall(let target, let method, let args):
                return .methodCall(
                    target: try lowerExpr(target),
                    method: method,
                    args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .qualifiedVariant(let tn, let ta, let v, let args):
                return .qualifiedVariant(
                    typeName: tn,
                    typeArgs: ta,
                    variant: v,
                    args: try args?.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .constructUnion(let tn, let v, let args):
                return .constructUnion(
                    typeName: tn,
                    variant: v,
                    args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr)) }
                )

            case .arrayLiteral(let elems):
                return .arrayLiteral(try elems.map { try lowerExpr($0) })

            case .unopenedArrayLiteral(let elems):
                return .unopenedArrayLiteral(try elems.map { try lowerExpr($0) })

            case .subscriptAccess(let target, let index):
                return .subscriptAccess(target: try lowerExpr(target), index: try lowerExpr(index))

            case .rangeExpr(let start, let end, let isInclusive):
                return .rangeExpr(start: try lowerExpr(start), end: try lowerExpr(end), isInclusive: isInclusive)

            case .rangeSlice(let target, let start, let end, let isInclusive):
                return .rangeSlice(
                    target: try lowerExpr(target),
                    start: try start.map { try lowerExpr($0) },
                    end: try end.map { try lowerExpr($0) },
                    isInclusive: isInclusive
                )

            case .intrinsicCall(let name, let ta, let args):
                return .intrinsicCall(name: name, typeArgs: ta, args: try args.map { try lowerExpr($0) })

            case .constructBuffer(let elems, let cap):
                return .constructBuffer(elements: try elems.map { try lowerExpr($0) }, capacity: cap)

            case .constructObjectDirect(let tn, let fields):
                return .constructObjectDirect(
                    typeName: tn,
                    fields: try fields.map { LilaFieldInit(name: $0.name, expr: try lowerExpr($0.expr)) }
                )

            case .compileError(let msgExpr):
                return .compileError(try lowerExpr(msgExpr))

            case .reflectCall(let method, let targetType, let args):
                return .reflectCall(method: method, targetType: targetType, args: try args.map { try lowerExpr($0) })

            case .take(let inner):
                return .take(try lowerExpr(inner))

            case .mutBorrow(let inner):
                return .mutBorrow(try lowerExpr(inner))

            case .allocPointer(let kind, let value):
                return .allocPointer(kind: kind, value: try lowerExpr(value))

            case .optionalTake(let target, let unionType):
                return .optionalTake(target: try lowerExpr(target), unionType: unionType)

            case .convertPointer(let kind, let value):
                return .convertPointer(kind: kind, expr: try lowerExpr(value))

            case .invocation(let inner):
                return .invocation(try lowerExpr(inner))

            case .createInvocation(let fnName, let args, let movedVars):
                return .createInvocation(functionName: fnName, args: try args.map { try lowerExpr($0) }, movedVars: movedVars)

            case .tryExpr(let inner, let targetResultType):
                return .tryExpr(try lowerExpr(inner), targetResultType: targetResultType)

            case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
                let loweredCaps = try captures.map {
                    LilaLoweredCapture(
                        name: $0.name,
                        type: $0.type,
                        initExpr: try lowerExpr($0.initExpr),
                        isOwnedMove: $0.isOwnedMove
                    )
                }
                let loweredBody = try lowerStmts(body)
                return .loweredClosure(
                    name: name,
                    annotations: ann,
                    captures: loweredCaps,
                    params: params,
                    returnType: ret,
                    body: loweredBody
                )

            case .matchExpr(let subject, let arms):
                let loweredSub = try lowerExpr(subject)
                let loweredArms = try arms.map { arm in
                    LilaMatchExprArm(
                        pattern: arm.pattern,
                        guardExpr: try arm.guardExpr.map { try lowerExpr($0) },
                        statements: try lowerStmts(arm.statements),
                        valueExpr: try arm.valueExpr.map { try lowerExpr($0) },
                        visibleModuleNames: arm.visibleModuleNames,
                        borrowedBindings: arm.borrowedBindings
                    )
                }
                return .matchExpr(subject: loweredSub, arms: loweredArms)

            default:
                return expr
            }
        }

        return try lowerStmts(statements)
    }

    private static func vmValueToExpr(
        _ value: VMValue,
        module: BytecodeModule,
        typeEnv: LilaTypeEnv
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
                LilaCallArg(label: f.name, expr: try vmValueToExpr(fVal, module: module, typeEnv: typeEnv))
            }
            return .call(name: st.name, args: args)

        case .objectVal(let tid, let fields):
            let obj = module.objects[tid]
            if obj.initFunc == nil {
                let args = try zip(obj.fields, fields).map { f, fVal in
                    LilaCallArg(label: f.name, expr: try vmValueToExpr(fVal, module: module, typeEnv: typeEnv))
                }
                return .call(name: obj.name, args: args)
            }
            let fieldInits = try zip(obj.fields, fields).map { f, fVal in
                LilaFieldInit(name: f.name, expr: try vmValueToExpr(fVal, module: module, typeEnv: typeEnv))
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
                    elemExprs.append(try vmValueToExpr(e, module: module, typeEnv: typeEnv))
                } else {
                    sawNil = true
                }
            }
            return .constructBuffer(elements: elemExprs, capacity: capacity)

        case .unionVal(let tid, let vIdx, let fieldValues):
            let u = module.unions[tid]
            let variant = u.variants[vIdx]
            let args = try fieldValues.map { fVal in
                LilaCallArg(label: nil, expr: try vmValueToExpr(fVal, module: module, typeEnv: typeEnv))
            }
            return .constructUnion(typeName: u.name, variant: variant.name, args: args)

        case .pointer, .invocation, .threadHandle, .syncObject, .isolatedObject, .ref, .captureCell:
            throw LilaCompileError.comptimeUnsupportedOperation("pointer, handle, or synchronized object value cannot escape compile time")
        }
    }
}
