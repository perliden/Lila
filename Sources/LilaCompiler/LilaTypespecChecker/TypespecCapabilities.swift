// TypespecCapabilities.swift
//
// Type mangling, built-in operator signatures, semantic typespecs (`NoDeinit`,
// `Frozen`), compositional implication, satisfaction checks, and capability extraction.

import Foundation

extension LilaTypeChecker {

    struct TypeCapabilities {
        var isSignedInteger = false
        var isUnsignedInteger = false
        var isInteger = false
        var isFloat = false
        var isNumeric = false
        var isString = false
        var isBool = false
        var isNoDeinit = false
        var isFrozen = false
        var methods: [String: [LilaObjectMethod]] = [:]
        var fields: [String: (isMutable: Bool, type: LilaType)] = [:]
        var operators: [OperatorKey: [(params: [LilaType], returnType: LilaType, annotations: LilaAnnotations)]] = [:]
        var associatedTypes: [String: LilaTypespecExpr?] = [:]
    }

    struct FlattenedRequirements {
        var associatedTypes: [(name: String, constraint: LilaTypespecExpr?)] = []
        var methods: [(annotations: LilaAnnotations, isMutating: Bool, name: String, params: [LilaParam], returnType: LilaType)] = []
        var fields: [(isMutable: Bool, name: String, type: LilaType)] = []
        var operators: [(annotations: LilaAnnotations, op: LilaOperatorSymbol, params: [LilaParam], returnType: LilaType)] = []
        var unions: [LilaTypespecExpr] = []
    }

    // MARK: - Mangling & Built-in Operators

    static func mangleType(_ type: LilaType) -> String {
        switch type {
        case .int8: return "Int8"
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .uint8: return "UInt8"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .float32: return "Float32"
        case .float64: return "Float64"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        case .selfType: return "Self"
        case .custom(let name): return name
        case .generic(let name, let args):
            return "\(name)__mono<\(args.map(mangleType).joined(separator: ","))>"
        case .buffer(let elem):
            return "__Buffer$\(mangleType(elem))"
        case .pointer(let kind, let pointee):
            let kindTag: String
            switch kind {
            case .single(false): kindTag = "SingleConstPtr"
            case .single(true): kindTag = "SingleMutPtr"
            case .multiple(false): kindTag = "MultipleConstPtr"
            case .multiple(true): kindTag = "MultipleMutPtr"
            case .sync(false): kindTag = "SyncConstPtr"
            case .sync(true): kindTag = "SyncMutPtr"
            case .local(false): kindTag = "View"
            case .local(true): kindTag = "Mut"
            case .isolated: kindTag = "IsolatedPtr"
            }
            return "\(kindTag)<\(mangleType(pointee))>"
        case .constant(let value):
            switch value {
            case .int(let v): return String(v)
            case .bool(let b): return b ? "true" : "false"
            case .string(let s):
                let hex = s.utf8.map { byte in
                    let hi = (byte >> 4) & 0xF
                    let lo = byte & 0xF
                    let hexDigits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
                    return String([hexDigits[Int(hi)], hexDigits[Int(lo)]])
                }.joined()
                return "str:\(s.utf8.count):\(hex)"
            case .function(let name): return "fn:\(name)"
            }
        case .associated(let base, let member):
            return "\(mangleType(base)).\(member)"
        case .function(let params, let returnType, let effects, let isPure):
            let tag = isPure ? "@pure" : (effects == .none ? "" : "@\(effects.names.joined(separator: "+"))")
            return "Fn<(\(params.map(mangleType).joined(separator: ","))),\(mangleType(returnType))\(tag)>"
        case .invocation(let returnType, let effects, let isPure):
            let tag = isPure ? "@pure" : (effects == .none ? "" : "@\(effects.names.joined(separator: "+"))")
            return "Invocation<\(mangleType(returnType))\(tag)>"
        case .threadHandle(let returnType):
            return "LiThreadHandle<\(mangleType(returnType))>"
        case .reflectDescriptor(let r):
            return r.descriptionName
        case .localComposite(let inner):
            return "Local<\(mangleType(inner))>"
        case .inferred:
            return "<inferred>"
        }
    }

    static func builtInOperatorSignature(
        for type: LilaType,
        op: LilaOperatorSymbol,
        arity: Int,
        env: LilaTypeEnv
    ) -> (params: [LilaType], returnType: LilaType)? {
        if arity == 1 {
            switch op {
            case .subtract:
                if type.isSignedInteger || type.isFloat {
                    return ([type], type)
                }
                return nil
            case .not:
                if type == .bool {
                    return ([.bool], .bool)
                }
                return nil
            case .bitNot:
                if type.isInteger {
                    return ([type], type)
                }
                return nil
            default:
                return nil
            }
        }
        guard arity == 2 else { return nil }

        switch op {
        case .add, .subtract, .multiply:
            if type.isNumeric {
                return ([type, type], type)
            }
            return nil
        case .divide:
            if type.isFloat {
                return ([type, type], type)
            }
            return nil
        case .intDivide, .intModulo, .bitAnd, .bitOr, .bitXor, .shl, .shr:
            if type.isInteger {
                return ([type, type], type)
            }
            return nil
        case .concat:
            if type == .string {
                return ([.string, .string], .string)
            }
            return nil
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            if type.isNumeric {
                return ([type, type], .bool)
            }
            return nil
        case .equal, .notEqual:
            if type != .void && env.eraseToRuntimeType(type) != .void &&
               !LilaTypeChecker.containsFunctionType(type, env: env) &&
               !LilaTypeChecker.containsSynchronizedObject(type, env: env) {
                return ([type, type], .bool)
            }
            return nil
        case .not, .bitNot:
            return nil
        }
    }

    static func isConcreteType(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .selfType:
            return false
        case .custom(let name):
            return ctx.activeTypeParams[name] == nil
        case .generic(_, let args):
            return args.allSatisfy { isConcreteType($0, ctx: ctx) }
        case .buffer(let elem):
            return isConcreteType(elem, ctx: ctx)
        case .pointer(_, let pointee):
            return isConcreteType(pointee, ctx: ctx)
        case .associated(let base, _):
            return isConcreteType(base, ctx: ctx)
        case .function(let params, let returnType, _, _):
            return params.allSatisfy { isConcreteType($0, ctx: ctx) } && isConcreteType(returnType, ctx: ctx)
        case .invocation(let returnType, _, _):
            return isConcreteType(returnType, ctx: ctx)
        case .threadHandle(let returnType):
            return isConcreteType(returnType, ctx: ctx)
        case .localComposite(let inner):
            return isConcreteType(inner, ctx: ctx)
        default:
            return true
        }
    }

    static func baseTypeName(of type: LilaType) -> String? {
        switch type {
        case .int8: return "Int8"
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .uint8: return "UInt8"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .float32: return "Float32"
        case .float64: return "Float64"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        case .selfType: return "Self"
        case .custom(let name): return name
        case .generic(let name, _): return name
        case .buffer: return nil
        case .associated: return nil
        case .function: return nil
        case .constant: return nil
        case .reflectDescriptor: return nil
        case .inferred: return nil
        case .pointer: return nil
        case .invocation: return "Invocation"
        case .threadHandle: return "LiThreadHandle"
        case .localComposite(let inner): return baseTypeName(of: inner)
        }
    }

    // MARK: - Built-In Semantic Typespecs (`NoDeinit` & `Frozen`)

    static func satisfiesNoDeinit(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return satisfiesNoDeinit(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    static func satisfiesNoDeinit(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .constant, .reflectDescriptor, .function:
            return true
        case .invocation, .threadHandle, .inferred:
            return false
        case .pointer(let kind, let inner):
            switch kind {
            case .sync:
                return true
            case .single:
                return satisfiesNoDeinit(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .multiple(isMutable: false):
                if case .function = inner { return false }
                return satisfiesNoDeinit(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .local(isMutable: false):
                if case .function = inner { return true }
                return false
            case .multiple(isMutable: true), .local(isMutable: true), .isolated:
                return false
            }
        case .buffer(let elem), .localComposite(let elem):
            return satisfiesNoDeinit(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if let paramBoundOpt = activeTypeParams[name] {
                guard let paramBound = paramBoundOpt else { return false }
                return constraintImplies(paramBound, .named(name: "NoDeinit", typeArgs: []), env: env)
            }
            guard visited.insert(type).inserted else { return true }
            if let aliasT = env.lookupTypeAlias(name) {
                return satisfiesNoDeinit(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return satisfiesNoDeinit(nt.immediateUnderlying, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                if st.deinitBody != nil { return false }
                return st.fields.allSatisfy { satisfiesNoDeinit($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isSynchronized { return true }
                if obj.deinitDecl != nil { return false }
                return obj.fields.allSatisfy { satisfiesNoDeinit($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { satisfiesNoDeinit($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
                }
            }
            return true
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return true }
            let nonConstArgs = args.filter { if case .constant = $0 { return false }; return true }
            if baseName == LilaStdlibNames.array
                || baseName == LilaStdlibNames.fixedArray
                || baseName == "Optional"
                || baseName == "Result"
                || baseName == LilaStdlibNames.range
                || baseName == LilaStdlibNames.closedRange {
                return nonConstArgs.allSatisfy { satisfiesNoDeinit($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            let mangled = mangleType(type)
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                if st.deinitBody != nil { return false }
                let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                return st.fields.allSatisfy {
                    let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                    return satisfiesNoDeinit(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                if obj.isSynchronized { return true }
                if obj.deinitDecl != nil { return false }
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                return obj.fields.allSatisfy {
                    let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                    return satisfiesNoDeinit(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let u = env.instantiatedUnions[mangled] ?? env.lookupUnion(baseName) {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy {
                        let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                        return satisfiesNoDeinit(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                    }
                }
            }
            return nonConstArgs.allSatisfy { satisfiesNoDeinit($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
        case .associated, .selfType:
            return false
        }
    }

    static func isFrozenType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return isFrozenType(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    static func isFrozenType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .constant:
            return true
        case .void, .invocation, .threadHandle, .reflectDescriptor, .localComposite, .inferred:
            return false
        case .function(_, _, let effects, _):
            return effects.isEmpty
        case .pointer(let kind, let inner):
            switch kind {
            case .single(isMutable: false), .multiple(isMutable: false):
                if case .function = inner { return false }
                return isFrozenType(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            case .single(isMutable: true), .multiple(isMutable: true), .sync, .local, .isolated:
                return false
            }
        case .buffer(let elem):
            return isFrozenType(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if let paramBoundOpt = activeTypeParams[name] {
                guard let paramBound = paramBoundOpt else { return false }
                return constraintImplies(paramBound, .named(name: "Frozen", typeArgs: []), env: env)
            }
            guard visited.insert(type).inserted else { return true }
            if let aliasT = env.lookupTypeAlias(name) {
                return isFrozenType(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return isFrozenType(nt.immediateUnderlying, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                if st.isLocal || st.deinitBody != nil { return false }
                return st.fields.allSatisfy { isFrozenType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isLocal || obj.isSynchronized || obj.isIsolated || obj.deinitDecl != nil { return false }
                return obj.fields.allSatisfy { isFrozenType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy { isFrozenType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
                }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return true }
            let nonConstArgs = args.filter { if case .constant = $0 { return false }; return true }
            if baseName == LilaStdlibNames.array
                || baseName == LilaStdlibNames.fixedArray
                || baseName == "Optional"
                || baseName == "Result"
                || baseName == LilaStdlibNames.range
                || baseName == LilaStdlibNames.closedRange {
                return nonConstArgs.allSatisfy { isFrozenType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            let mangled = mangleType(type)
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                if st.isLocal || st.deinitBody != nil { return false }
                let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                return st.fields.allSatisfy {
                    let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                    return isFrozenType(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                if obj.isLocal || obj.isSynchronized || obj.isIsolated || obj.deinitDecl != nil { return false }
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                return obj.fields.allSatisfy {
                    let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                    return isFrozenType(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let u = env.instantiatedUnions[mangled] ?? env.lookupUnion(baseName) {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                return u.variants.allSatisfy { v in
                    v.fields.allSatisfy {
                        let subT = substituteTypeRaw($0.type, map: subMap, selfType: type)
                        return isFrozenType(subT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                    }
                }
            }
            return false
        case .associated, .selfType:
            return false
        }
    }

    // MARK: - Typespec Expression Structural Helpers

    static func containsBehavioral(_ expr: LilaTypespecExpr, env: LilaTypeEnv, visited: Set<String> = []) -> Bool {
        switch expr {
        case .behavioral:
            return true
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            return containsBehavioral(lhs, env: env, visited: visited) || containsBehavioral(rhs, env: env, visited: visited)
        case .named(let name, _):
            if visited.contains(name) { return false }
            guard let def = env.lookupTypespec(name) else { return true }
            if (def.isBuiltIn && def.isSealed) || def.body == nil {
                return false
            }
            var next = visited
            next.insert(name)
            return containsBehavioral(def.body!, env: env, visited: next)
        }
    }

    static func isPurelyCompositional(_ expr: LilaTypespecExpr) -> Bool {
        switch expr {
        case .behavioral:
            return false
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            return isPurelyCompositional(lhs) && isPurelyCompositional(rhs)
        case .named:
            return true
        }
    }

    /// Returns `true` if `have` implies `need` at the typespec level (transitive conformance & composition).
    static func constraintImplies(
        _ have: LilaTypespecExpr,
        _ need: LilaTypespecExpr,
        env: LilaTypeEnv,
        visited: Set<String> = []
    ) -> Bool {
        if have == need { return true }

        // If `have` is a union, every branch of `have` must imply `need`.
        if case .union(let l, let r) = have {
            return constraintImplies(l, need, env: env, visited: visited) &&
                   constraintImplies(r, need, env: env, visited: visited)
        }

        // If `need` is an intersection, `have` must imply both sides of `need`.
        if case .intersection(let l, let r) = need {
            return constraintImplies(have, l, env: env, visited: visited) &&
                   constraintImplies(have, r, env: env, visited: visited)
        }

        // If `have` is an intersection, either branch implying `need` suffices (with split handling for `need` unions already covered).
        if case .intersection(let l, let r) = have {
            if constraintImplies(l, need, env: env, visited: visited) ||
               constraintImplies(r, need, env: env, visited: visited) {
                return true
            }
        }

        // If `need` is a union, `have` implying at least one branch of `need` suffices.
        if case .union(let l, let r) = need {
            if constraintImplies(have, l, env: env, visited: visited) ||
               constraintImplies(have, r, env: env, visited: visited) {
                return true
            }
        }

        // Expand `have` if it is a named typespec with a body (e.g. `SignedInt` -> `Integer`, `Sequence` -> `Container & Iterable`).
        if case .named(let haveName, let haveArgs) = have, !visited.contains("H:\(haveName)") {
            var nextVisited = visited
            nextVisited.insert("H:\(haveName)")

            // Built-in numeric hierarchy: SignedInt / UnsignedInt -> Integer -> Number, FloatingPoint -> Number,
            // Number -> Equatable, Comparable, Hashable, Frozen; Frozen -> NoDeinit.
            if haveName == "SignedInt" || haveName == "UnsignedInt" {
                let integerExpr = LilaTypespecExpr.named(name: "Integer", typeArgs: [])
                if constraintImplies(integerExpr, need, env: env, visited: nextVisited) {
                    return true
                }
            } else if haveName == "Integer" || haveName == "FloatingPoint" {
                let numberExpr = LilaTypespecExpr.named(name: "Number", typeArgs: [])
                if constraintImplies(numberExpr, need, env: env, visited: nextVisited) {
                    return true
                }
            } else if haveName == "Number" {
                for builtinSpec in ["Equatable", "Comparable", "Hashable", "Frozen"] {
                    let specExpr = LilaTypespecExpr.named(name: builtinSpec, typeArgs: [])
                    if constraintImplies(specExpr, need, env: env, visited: nextVisited) {
                        return true
                    }
                }
            } else if haveName == "Frozen" {
                let noDeinitExpr = LilaTypespecExpr.named(name: "NoDeinit", typeArgs: [])
                if constraintImplies(noDeinitExpr, need, env: env, visited: nextVisited) {
                    return true
                }
            }

            if let def = env.lookupTypespec(haveName), let body = def.body {
                let subMap = typeParamSubstitutionMap(def.typeParams, args: haveArgs)
                let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: nil)
                if constraintImplies(subBody, need, env: env, visited: nextVisited) {
                    return true
                }
            }
        }

        // Expand `need` if it is a pure compositional named typespec (no behavioral clause in its own body).
        if case .named(let needName, let needArgs) = need,
           !visited.contains("N:\(needName)"),
           let def = env.lookupTypespec(needName),
           let body = def.body,
           !def.isSealed,
           isPurelyCompositional(body) {
            var nextVisited = visited
            nextVisited.insert("N:\(needName)")
            let subMap = typeParamSubstitutionMap(def.typeParams, args: needArgs)
            let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: nil)
            if constraintImplies(have, subBody, env: env, visited: nextVisited) {
                return true
            }
        }

        return false
    }

    // MARK: - Type Satisfaction Checking

    static func typeSatisfies(
        _ type: LilaType,
        _ constraint: LilaTypespecExpr,
        ctx: CheckContext
    ) -> Bool {
        // 1. Type parameter or associated type: check against its own bound.
        if case .custom(let name) = type, let paramBoundOpt = ctx.activeTypeParams[name] {
            guard let paramBound = paramBoundOpt else { return false }
            return constraintImplies(paramBound, constraint, env: ctx.env)
        }
        if case .associated = type {
            let assocCaps = capabilities(for: type, ctx: ctx)
            if assocCaps.isInteger && constraintImplies(.named(name: "Integer", typeArgs: []), constraint, env: ctx.env) {
                return true
            }
            if assocCaps.isNumeric && constraintImplies(.named(name: "Number", typeArgs: []), constraint, env: ctx.env) {
                return true
            }
            if case .associated(let base, let member) = type {
                let baseCaps = capabilities(for: base, ctx: ctx)
                if let boundOpt = baseCaps.associatedTypes[member], let bound = boundOpt {
                    return constraintImplies(bound, constraint, env: ctx.env)
                }
            }
            return false
        }

        // 2. Concrete / instantiated type: dispatch on constraint shape.
        switch constraint {
        case .behavioral:
            // Structural similarity alone never establishes conformance.
            return false
        case .intersection(let l, let r):
            return typeSatisfies(type, l, ctx: ctx) && typeSatisfies(type, r, ctx: ctx)
        case .union(let l, let r):
            return typeSatisfies(type, l, ctx: ctx) || typeSatisfies(type, r, ctx: ctx)
        case .named(let specName, let specArgs):
            if !findConformanceTypeArgs(of: type, to: specName, ctx: ctx).contains(where: { $0 == specArgs }) {
                // Allow satisfaction of non-sealed pure compositional typespecs (e.g. `Sequence = Container & Iterable` or `Integer = SignedInt | UnsignedInt`)
                // when components are satisfied.
                if let def = ctx.env.lookupTypespec(specName), let body = def.body,
                   isPurelyCompositional(body) && (def.isBuiltIn || !def.isSealed) {
                    let subMap = typeParamSubstitutionMap(def.typeParams, args: specArgs)
                    let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: type)
                    return typeSatisfies(type, subBody, ctx: ctx)
                }
                return false
            }
            return true
        }
    }

    /// Finds all type-argument tuples `[T1, ...]` with which `type` conforms to `typespecName`
    /// (directly, via built-in compiler-registered conformances, or transitively via `&` typespecs).
    static func findConformanceTypeArgs(
        of type: LilaType,
        to typespecName: String,
        ctx: CheckContext
    ) -> [[LilaType]] {
        var results: [[LilaType]] = []

        // Built-in numeric sealed category memberships and built-in value/capability conformances
        switch typespecName {
        case "SignedInt" where type.isSignedInteger:
            results.append([])
        case "UnsignedInt" where type.isUnsignedInteger:
            results.append([])
        case "Integer" where type.isInteger:
            results.append([])
        case "FloatingPoint" where type.isFloat:
            results.append([])
        case "Number" where type.isNumeric:
            results.append([])
        case "Equatable" where type.isBuiltInValueType,
             "Comparable" where type.isBuiltInValueType,
             "Hashable" where type.isBuiltInValueType:
            results.append([])
        case "NoDeinit" where satisfiesNoDeinit(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams):
            results.append([])
        case "Frozen" where isFrozenType(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams):
            results.append([])
        default:
            break
        }

        if case .pointer(.sync(isMutable: true), let inner) = type,
           !LilaType.builtInTypespecNames.contains(typespecName) {
            return findConformanceTypeArgs(of: inner, to: typespecName, ctx: ctx)
        }

        // Direct conformances declared on `type`
        var directConformances: [LilaTypespecRef] = []
        switch type {
        case .custom(let name):
            if let nt = ctx.env.lookupNewtype(name) {
                directConformances.append(contentsOf: nt.conformances)
            } else if let st = ctx.env.lookupStruct(name) {
                directConformances.append(contentsOf: st.conformances)
            } else if let obj = ctx.env.lookupObject(name) {
                directConformances.append(contentsOf: obj.conformances)
            } else if let u = ctx.env.lookupUnion(name) {
                directConformances.append(contentsOf: u.conformances)
            }
        case .generic(let name, let args):
            if let st = ctx.env.lookupStruct(name) {
                let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                for conf in st.conformances {
                    let subArgs = conf.typeArgs.map { substituteTypeRaw($0, map: subMap, selfType: type) }
                    directConformances.append(LilaTypespecRef(name: conf.name, typeArgs: subArgs))
                }
            } else if let obj = ctx.env.lookupObject(name) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                for conf in obj.conformances {
                    let subArgs = conf.typeArgs.map { substituteTypeRaw($0, map: subMap, selfType: type) }
                    directConformances.append(LilaTypespecRef(name: conf.name, typeArgs: subArgs))
                }
            } else if let u = ctx.env.lookupUnion(name) {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                for conf in u.conformances {
                    let subArgs = conf.typeArgs.map { substituteTypeRaw($0, map: subMap, selfType: type) }
                    directConformances.append(LilaTypespecRef(name: conf.name, typeArgs: subArgs))
                }
            }
        default:
            break
        }

        // Collect direct matches and transitive matches via `&` intersections
        var visited = Set<String>()
        func collectFromExpr(_ expr: LilaTypespecExpr) {
            switch expr {
            case .named(let name, let args):
                let key = "\(name)<\(args.map(mangleType).joined(separator: ","))>"
                if visited.contains(key) { return }
                visited.insert(key)
                if name == typespecName {
                    results.append(args)
                }
                if let def = ctx.env.lookupTypespec(name), let body = def.body {
                    let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
                    let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: type)
                    collectFromExpr(subBody)
                }
            case .intersection(let l, let r):
                collectFromExpr(l)
                collectFromExpr(r)
            case .union, .behavioral:
                break
            }
        }

        for conf in directConformances {
            collectFromExpr(.named(name: conf.name, typeArgs: conf.typeArgs))
        }

        return results
    }

    // MARK: - Capability Extraction (for Generic Bodies)

    static func rootTypeParamName(of type: LilaType) -> String? {
        switch type {
        case .custom(let n): return n
        case .associated(let base, _): return rootTypeParamName(of: base)
        default: return nil
        }
    }

    static func capabilities(for type: LilaType, ctx: CheckContext) -> TypeCapabilities {
        if let rootName = rootTypeParamName(of: type),
           ctx.activeTypeParams.keys.contains(rootName) {
            let rootBound = ctx.activeTypeParams[rootName] ?? nil
            let cacheKey = CapabilitiesCache.Key(type: type, bound: rootBound)
            if let cached = ctx.capabilitiesCache.get(cacheKey) {
                return cached
            }
            let result: TypeCapabilities
            switch type {
            case .custom:
                if let bound = rootBound {
                    result = capabilities(forConstraint: bound, selfType: type, ctx: ctx)
                } else {
                    result = TypeCapabilities()
                }
            case .associated(let base, let member):
                let baseCaps = capabilities(for: base, ctx: ctx)
                if let boundOpt = baseCaps.associatedTypes[member], let bound = boundOpt {
                    result = capabilities(forConstraint: bound, selfType: type, ctx: ctx)
                } else {
                    result = TypeCapabilities()
                }
            default:
                result = TypeCapabilities()
            }
            ctx.capabilitiesCache.set(result, for: cacheKey)
            return result
        }
        return TypeCapabilities()
    }

    static func capabilities(
        forConstraint expr: LilaTypespecExpr,
        selfType: LilaType,
        ctx: CheckContext,
        visited: Set<String> = []
    ) -> TypeCapabilities {
        switch expr {
        case .named(let name, let args):
            if name == "NoDeinit" {
                var caps = TypeCapabilities()
                caps.isNoDeinit = true
                return caps
            }
            if name == "Frozen" {
                var caps = TypeCapabilities()
                caps.isNoDeinit = true
                caps.isFrozen = true
                return caps
            }
            if name == "SignedInt" {
                return builtInNumericCapabilities(signedInt: true, unsignedInt: false, float: false, selfType: selfType)
            }
            if name == "UnsignedInt" {
                return builtInNumericCapabilities(signedInt: false, unsignedInt: true, float: false, selfType: selfType)
            }
            if name == "FloatingPoint" {
                return builtInNumericCapabilities(signedInt: false, unsignedInt: false, float: true, selfType: selfType)
            }
            let key = "\(name)<\(args.map(mangleType).joined(separator: ","))>"
            if visited.contains(key) { return TypeCapabilities() }
            guard let def = ctx.env.lookupTypespec(name), let body = def.body else {
                return TypeCapabilities()
            }
            var nextVisited = visited
            nextVisited.insert(key)
            let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
            let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: selfType)
            return capabilities(forConstraint: subBody, selfType: selfType, ctx: ctx, visited: nextVisited)

        case .behavioral(let members):
            var caps = TypeCapabilities()
            for member in members {
                switch member {
                case .associatedType(let name, let constraint):
                    caps.associatedTypes[name] = constraint
                case .field(let isMutable, let name, let type):
                    let subType = substituteTypeRaw(type, map: [:], selfType: selfType)
                    caps.fields[name] = (isMutable, subType)
                case .method(let annotations, let isMutating, let name, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: [:], selfType: selfType), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                    }
                    let subRet = substituteTypeRaw(ret, map: [:], selfType: selfType)
                    let method = LilaObjectMethod(
                        annotations: annotations,
                        visibility: .public,
                        isMutating: isMutating,
                        name: name,
                        params: subParams,
                        returnType: subRet,
                        body: []
                    )
                    caps.methods[name, default: []].append(method)
                case .operatorReq(let annotations, let op, let params, let ret):
                    let subParams = params.map {
                        substituteTypeRaw($0.type, map: [:], selfType: selfType)
                    }
                    let subRet = substituteTypeRaw(ret, map: [:], selfType: selfType)
                    let key = OperatorKey(op: op, arity: params.count)
                    caps.operators[key, default: []].append((subParams, subRet, annotations))
                }
            }
            return caps

        case .intersection(let lhs, let rhs):
            return joinCapabilities(
                capabilities(forConstraint: lhs, selfType: selfType, ctx: ctx, visited: visited),
                capabilities(forConstraint: rhs, selfType: selfType, ctx: ctx, visited: visited)
            )

        case .union(let lhs, let rhs):
            return meetCapabilities(
                capabilities(forConstraint: lhs, selfType: selfType, ctx: ctx, visited: visited),
                capabilities(forConstraint: rhs, selfType: selfType, ctx: ctx, visited: visited)
            )
        }
    }

    static func builtInNumericCapabilities(
        signedInt: Bool,
        unsignedInt: Bool,
        float: Bool,
        selfType: LilaType
    ) -> TypeCapabilities {
        var caps = TypeCapabilities()
        caps.isSignedInteger = signedInt
        caps.isUnsignedInteger = unsignedInt
        caps.isInteger = signedInt || unsignedInt
        caps.isFloat = float
        caps.isNumeric = caps.isInteger || float
        caps.isNoDeinit = true
        caps.isFrozen = true
        let pureAnn = LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: true)
        for op in [LilaOperatorSymbol.add, .subtract, .multiply] {
            caps.operators[OperatorKey(op: op, arity: 2)] = [([selfType, selfType], selfType, pureAnn)]
        }
        if float {
            caps.operators[OperatorKey(op: .divide, arity: 2)] = [([selfType, selfType], selfType, pureAnn)]
        }
        if caps.isInteger {
            for op in [LilaOperatorSymbol.intDivide, .intModulo, .bitAnd, .bitOr, .bitXor, .shl, .shr] {
                caps.operators[OperatorKey(op: op, arity: 2)] = [([selfType, selfType], selfType, pureAnn)]
            }
            caps.operators[OperatorKey(op: .bitNot, arity: 1)] = [([selfType], selfType, pureAnn)]
        }
        for op in [LilaOperatorSymbol.lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .equal, .notEqual] {
            caps.operators[OperatorKey(op: op, arity: 2)] = [([selfType, selfType], .bool, pureAnn)]
        }
        if signedInt || float {
            caps.operators[OperatorKey(op: .subtract, arity: 1)] = [([selfType], selfType, pureAnn)]
        }
        caps.methods["compare"] = [
            LilaObjectMethod(
                annotations: pureAnn,
                visibility: .public,
                isMutating: false,
                name: "compare",
                params: [LilaParam(name: "other", type: selfType)],
                returnType: .int64,
                body: []
            ),
        ]
        caps.methods["hash"] = [
            LilaObjectMethod(
                annotations: pureAnn,
                visibility: .public,
                isMutating: false,
                name: "hash",
                params: [],
                returnType: .uint64,
                body: []
            ),
        ]
        return caps
    }

    static func joinCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
        var res = a
        res.isSignedInteger = a.isSignedInteger || b.isSignedInteger
        res.isUnsignedInteger = a.isUnsignedInteger || b.isUnsignedInteger
        res.isInteger = a.isInteger || b.isInteger
        res.isFloat = a.isFloat || b.isFloat
        res.isNumeric = a.isNumeric || b.isNumeric
        res.isString = a.isString || b.isString
        res.isBool = a.isBool || b.isBool
        res.isNoDeinit = a.isNoDeinit || b.isNoDeinit
        res.isFrozen = a.isFrozen || b.isFrozen
        for (name, methods) in b.methods {
            res.methods[name, default: []].append(contentsOf: methods)
        }
        for (name, field) in b.fields {
            if let existing = res.fields[name] {
                if existing.type == field.type {
                    res.fields[name] = (existing.isMutable || field.isMutable, existing.type)
                }
            } else {
                res.fields[name] = field
            }
        }
        for (key, sigs) in b.operators {
            res.operators[key, default: []].append(contentsOf: sigs)
        }
        for (name, constraint) in b.associatedTypes {
            if let existingOpt = res.associatedTypes[name] {
                switch (existingOpt, constraint) {
                case (nil, let c?):
                    res.associatedTypes[name] = c
                case (let c1?, let c2?) where c1 != c2:
                    res.associatedTypes[name] = .intersection(c1, c2)
                default:
                    break
                }
            } else {
                res.associatedTypes[name] = constraint
            }
        }
        return res
    }

    static func meetCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
        var res = TypeCapabilities()
        res.isSignedInteger = a.isSignedInteger && b.isSignedInteger
        res.isUnsignedInteger = a.isUnsignedInteger && b.isUnsignedInteger
        res.isInteger = a.isInteger && b.isInteger
        res.isFloat = a.isFloat && b.isFloat
        res.isNumeric = a.isNumeric && b.isNumeric
        res.isString = a.isString && b.isString
        res.isBool = a.isBool && b.isBool
        res.isNoDeinit = a.isNoDeinit && b.isNoDeinit
        res.isFrozen = a.isFrozen && b.isFrozen

        for (name, aMethods) in a.methods {
            if let bMethods = b.methods[name] {
                var common: [LilaObjectMethod] = []
                for am in aMethods {
                    if let bm = bMethods.first(where: { bm in
                        am.isMutating == bm.isMutating &&
                        am.params.map(\.type) == bm.params.map(\.type) &&
                        am.returnType == bm.returnType
                    }) {
                        let mergedEffects = am.annotations.effectiveEffects(default: .none)
                            .union(bm.annotations.effectiveEffects(default: .none))
                        let mergedPure = am.annotations.isPure && bm.annotations.isPure
                        common.append(LilaObjectMethod(
                            annotations: LilaAnnotations(sideEffects: mergedEffects, isPure: mergedPure),
                            visibility: am.visibility,
                            isMutating: am.isMutating,
                            name: am.name,
                            params: am.params,
                            returnType: am.returnType,
                            body: am.body
                        ))
                    }
                }
                if !common.isEmpty {
                    res.methods[name] = common
                }
            }
        }
        for (name, aField) in a.fields {
            if let bField = b.fields[name], aField.type == bField.type {
                res.fields[name] = (aField.isMutable && bField.isMutable, aField.type)
            }
        }
        for (key, aSigs) in a.operators {
            if let bSigs = b.operators[key] {
                var common: [(params: [LilaType], returnType: LilaType, annotations: LilaAnnotations)] = []
                for aSig in aSigs {
                    if let bSig = bSigs.first(where: { $0.params == aSig.params && $0.returnType == aSig.returnType }) {
                        let mergedEffects = aSig.annotations.effectiveEffects(default: .none)
                            .union(bSig.annotations.effectiveEffects(default: .none))
                        let mergedPure = aSig.annotations.isPure && bSig.annotations.isPure
                        common.append((
                            params: aSig.params,
                            returnType: aSig.returnType,
                            annotations: LilaAnnotations(sideEffects: mergedEffects, isPure: mergedPure)
                        ))
                    }
                }
                if !common.isEmpty {
                    res.operators[key] = common
                }
            }
        }
        for (name, aBound) in a.associatedTypes {
            if let bBound = b.associatedTypes[name] {
                res.associatedTypes[name] = (aBound == bBound) ? aBound : nil
            }
        }
        return res
    }

}
