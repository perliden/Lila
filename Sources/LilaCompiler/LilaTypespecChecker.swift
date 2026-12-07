// LilaTypespecChecker.swift
//
// Typespec resolution, compositional implication, explicit/external conformance
// verification, capability extraction, and type substitution/unification for LILA.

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

    private static func satisfiesNoDeinit(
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
                || baseName == "std.ranges.Range"
                || baseName == "std.ranges.ClosedRange" {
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

    private static func isFrozenType(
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
                || baseName == "std.ranges.Range"
                || baseName == "std.ranges.ClosedRange" {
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

    private static func rootTypeParamName(of type: LilaType) -> String? {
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

    private static func builtInNumericCapabilities(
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

    private static func joinCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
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

    private static func meetCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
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

    // MARK: - Conformance Validation & Verification

    static func verifyAllConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        // 1. Validate & verify inline conformances on newtypes, structs, unions, and objects.
        for ntName in newtypeNames {
            guard let nt = ctx.env.scopes[scopeIdx].newtypes[ntName] else { continue }
            try validateAndVerifyTypeConformances(
                type: .custom(ntName),
                typeParams: [],
                conformances: nt.conformances,
                ctx: ctx
            )
        }
        for stName in structNames {
            guard let st = ctx.env.scopes[scopeIdx].structs[stName] else { continue }
            let targetType: LilaType = st.typeParams.isEmpty
                ? .custom(stName)
                : .generic(name: stName, args: st.typeParams.map { .custom($0.name) })
            var innerCtx = ctx
            for tp in st.typeParams { innerCtx.activeTypeParams[tp.name] = tp.activeEntry }
            innerCtx.currentSelfType = targetType
            try validateAndVerifyTypeConformances(
                type: targetType,
                typeParams: st.typeParams,
                conformances: st.conformances,
                ctx: innerCtx
            )
        }
        for uName in unionNames {
            guard let u = ctx.env.scopes[scopeIdx].unions[uName] else { continue }
            let targetType: LilaType = u.typeParams.isEmpty
                ? .custom(uName)
                : .generic(name: uName, args: u.typeParams.map { .custom($0.name) })
            var innerCtx = ctx
            for tp in u.typeParams { innerCtx.activeTypeParams[tp.name] = tp.activeEntry }
            innerCtx.currentSelfType = targetType
            try validateAndVerifyTypeConformances(
                type: targetType,
                typeParams: u.typeParams,
                conformances: u.conformances,
                ctx: innerCtx
            )
        }
        for objName in objectNames {
            guard let obj = ctx.env.scopes[scopeIdx].objects[objName] else { continue }
            let targetType: LilaType = obj.typeParams.isEmpty
                ? .custom(objName)
                : .generic(name: objName, args: obj.typeParams.map { .custom($0.name) })
            var innerCtx = ctx
            for tp in obj.typeParams { innerCtx.activeTypeParams[tp.name] = tp.activeEntry }
            innerCtx.currentSelfType = targetType
            innerCtx.currentAssociatedTypes = obj.associatedTypes
            try validateAndVerifyTypeConformances(
                type: targetType,
                typeParams: obj.typeParams,
                conformances: obj.conformances,
                ctx: innerCtx
            )
        }

        // 2. Check duplicate & transitive-duplicate conformances within each declaration's `implements` list.
        try checkDuplicateConformances(
            newtypeNames: newtypeNames,
            structNames: structNames,
            unionNames: unionNames,
            objectNames: objectNames,
            scopeIdx: scopeIdx,
            ctx: ctx
        )
    }

    private static func validateAndVerifyTypeConformances(
        type: LilaType,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        ctx: CheckContext
    ) throws {
        let typeDisplay = type.descriptionName
        let baseName = baseTypeName(of: type) ?? typeDisplay

        for ref in conformances {
            guard let specDef = ctx.env.lookupTypespec(ref.name) else {
                if ctx.env.lookupStruct(ref.name) != nil ||
                   ctx.env.lookupUnion(ref.name) != nil ||
                   ctx.env.lookupObject(ref.name) != nil ||
                   ctx.env.lookupNewtype(ref.name) != nil ||
                   LilaType.builtInTypeNames.contains(ref.name) {
                    throw LilaCompileError.expectedTypespec(ref.name)
                }
                throw LilaCompileError.undefinedTypespec(ref.name)
            }

            // Sealed typespec enforcement
            if specDef.isSealed {
                if specDef.isBuiltIn {
                    throw LilaCompileError.cannotImplementSealedTypespec(typespec: ref.name, type: typeDisplay)
                }
                if let permitted = specDef.permittedTypes {
                    if !permitted.contains(baseName) {
                        throw LilaCompileError.cannotImplementSealedTypespec(typespec: ref.name, type: typeDisplay)
                    }
                } else {
                    throw LilaCompileError.cannotImplementSealedTypespec(typespec: ref.name, type: typeDisplay)
                }
            }

            // Union typespecs cannot be directly implemented
            if let body = specDef.body, isUnionRoot(body, env: ctx.env) {
                throw LilaCompileError.cannotImplementUnionTypespec(typespec: ref.name)
            }

            // Generic argument arity & constraint checks on the typespec ref
            guard ref.typeArgs.count == specDef.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: ref.name,
                    expected: specDef.typeParams.count,
                    actual: ref.typeArgs.count
                )
            }
            let specMap = typeParamSubstitutionMap(specDef.typeParams, args: ref.typeArgs)
            for (i, tp) in specDef.typeParams.enumerated() {
                let arg = ref.typeArgs[i]
                if arg == .void || ctx.env.eraseToRuntimeType(arg) == .void {
                    throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
                }
                if let constraint = tp.constraint {
                    let subConstraint = substituteTypespecExprRaw(constraint, map: specMap, selfType: type)
                    if !typeSatisfies(arg, subConstraint, ctx: ctx) {
                        throw LilaCompileError.constraintNotSatisfied(
                            type: arg.descriptionName,
                            constraint: subConstraint.descriptionName,
                            param: tp.name
                        )
                    }
                }
            }

            // Verify all behavioral, associated-type, and operator requirements
            try verifySingleConformance(
                type: type,
                specDef: specDef,
                specArgs: ref.typeArgs,
                typespecDisplay: ref.descriptionName,
                ctx: ctx
            )
        }
    }

    private static func isUnionRoot(_ expr: LilaTypespecExpr, env: LilaTypeEnv) -> Bool {
        if case .union = expr { return true }
        return false
    }

    private static func verifySingleConformance(
        type: LilaType,
        specDef: CheckedTypespecDef,
        specArgs: [LilaType],
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        guard let body = specDef.body else { return }
        var specMap: [String: LilaType] = [:]
        for (i, tp) in specDef.typeParams.enumerated() where i < specArgs.count {
            specMap[tp.name] = specArgs[i]
        }

        // Gather all associated types declared on `type` (inline + applicable extensions)
        let assocMap = allAssociatedTypes(for: type, ctx: ctx)

        var reqs = FlattenedRequirements()
        flattenRequirements(
            expr: body,
            map: specMap,
            selfType: type,
            assocMap: assocMap,
            ctx: ctx,
            visited: [specDef.name],
            into: &reqs
        )

        // Verify any union clauses that appeared inside intersections
        for uExpr in reqs.unions {
            if !typeSatisfies(type, uExpr, ctx: ctx) {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "does not belong to '\(uExpr.descriptionName)'"
                )
            }
        }

        // 1. Verify associated types first
        for assocReq in reqs.associatedTypes {
            guard let boundType = assocMap[assocReq.name] else {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "missing associated type '\(assocReq.name)'"
                )
            }
            if let constraint = assocReq.constraint {
                if !typeSatisfies(boundType, constraint, ctx: ctx) {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "associated type '\(assocReq.name)' ('\(boundType.descriptionName)') does not satisfy '\(constraint.descriptionName)'"
                    )
                }
            }
        }

        // 2. Verify fields
        for fieldReq in reqs.fields {
            guard let actualField = lookupFieldRequirement(name: fieldReq.name, on: type, ctx: ctx) else {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "missing public field '\(fieldReq.name)'"
                )
            }
            if actualField.visibility != .public {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' must be 'public'"
                )
            }
            if fieldReq.isMutable && !actualField.isMutable {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' must be mutable ('var')"
                )
            }
            if actualField.type != fieldReq.type {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' has type '\(actualField.type.descriptionName)', expected '\(fieldReq.type.descriptionName)'"
                )
            }
        }

        // 3. Verify methods
        for methodReq in reqs.methods {
            guard let (impl, implEffects, implIsPure) = lookupMethodForConformance(name: methodReq.name, on: type, ctx: ctx) else {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "missing method '\(methodReq.name)'"
                )
            }
            if impl.visibility != .public {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' must be 'public'"
                )
            }
            if !methodReq.isMutating && impl.isMutating {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' cannot be 'mutating'"
                )
            }
            if impl.params.count != methodReq.params.count {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' expects \(methodReq.params.count) parameter(s), found \(impl.params.count)"
                )
            }
            for (i, reqP) in methodReq.params.enumerated() {
                if impl.params[i].isTake != reqP.isTake {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' 'take' modifier does not match requirement"
                    )
                }
                if impl.params[i].isMutable != reqP.isMutable {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' 'var' modifier does not match requirement"
                    )
                }
                if !LilaTypeChecker.isTypeAssignable(reqP.type, to: impl.params[i].type) && impl.params[i].type != reqP.type {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' has type '\(impl.params[i].type.descriptionName)', expected '\(reqP.type.descriptionName)'"
                    )
                }
            }
            if !LilaTypeChecker.isTypeAssignable(impl.returnType, to: methodReq.returnType) {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' returns '\(impl.returnType.descriptionName)', expected '\(methodReq.returnType.descriptionName)'"
                )
            }
            let reqLifetime = effectiveLifetimeSources(
                explicit: methodReq.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: methodReq.isMutating,
                returnType: methodReq.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            let implLifetime = effectiveLifetimeSources(
                explicit: impl.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: impl.isMutating,
                returnType: impl.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            if let implSources = implLifetime {
                guard let reqSources = reqLifetime else {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "method '\(methodReq.name)' returns a local view whose '@lifetime' must match the typespec requirement"
                    )
                }
                let implIsImmortal = implSources.contains(where: { $0.isImmortal })
                let reqIsImmortal = reqSources.contains(where: { $0.isImmortal })
                if reqIsImmortal && !implIsImmortal {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "method '\(methodReq.name)' must declare '@lifetime(immortal)' to satisfy the typespec"
                    )
                }
                if !implIsImmortal {
                    for implSrc in implSources {
                        let matchedReq: LilaLifetimeSource?
                        if implSrc.paramName == "self" {
                            matchedReq = reqSources.first(where: { $0.paramName == "self" })
                        } else if let implIdx = impl.params.firstIndex(where: { $0.name == implSrc.paramName }),
                                  implIdx < methodReq.params.count {
                            let reqParamName = methodReq.params[implIdx].name
                            matchedReq = reqSources.first(where: { $0.paramName == reqParamName })
                        } else {
                            matchedReq = nil
                        }
                        guard let reqSrc = matchedReq else {
                            throw LilaCompileError.conformanceViolation(
                                type: type.descriptionName,
                                typespec: typespecDisplay,
                                reason: "method '\(methodReq.name)' '@lifetime' depends on '\(implSrc.paramName)', which is not allowed by the typespec"
                            )
                        }
                        if implSrc.isMutable && !reqSrc.isMutable && !reqSrc.isCopy {
                            throw LilaCompileError.conformanceViolation(
                                type: type.descriptionName,
                                typespec: typespecDisplay,
                                reason: "method '\(methodReq.name)' '@lifetime(mut \(implSrc.paramName))' exceeds non-mutable '@lifetime(\(reqSrc.paramName))' requirement"
                            )
                        }
                        if reqSrc.isCopy && !implSrc.isCopy {
                            throw LilaCompileError.conformanceViolation(
                                type: type.descriptionName,
                                typespec: typespecDisplay,
                                reason: "method '\(methodReq.name)' must declare '@lifetime(copy \(implSrc.paramName))' to match the typespec"
                            )
                        }
                    }
                }
            }
            let reqEffects = methodReq.annotations.effectiveEffects(default: .none)
            if !implEffects.isSubset(of: reqEffects) {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' permits side effects '\(implEffects.description)', exceeding requirement '\(reqEffects.description)'"
                )
            }
            if methodReq.annotations.isPure && !implIsPure {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' must be '@pure'"
                )
            }
        }

        // 4. Verify operators
        for opReq in reqs.operators {
            let key = OperatorKey(op: opReq.op, arity: opReq.params.count)
            let reqParamTypes = opReq.params.map(\.type)
            let reqEffects = opReq.annotations.effectiveEffects(default: .none)
            if let (impl, implEffects, implIsPure) = lookupOperatorForConformance(key: key, on: type, ctx: ctx) {
                if impl.visibility != .public {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' must be 'public'"
                    )
                }
                if impl.params.map(\.type) != reqParamTypes || impl.params.map(\.isTake) != opReq.params.map(\.isTake) {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' parameter types do not match requirement"
                    )
                }
                if !LilaTypeChecker.isTypeAssignable(impl.returnType, to: opReq.returnType) {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' returns '\(impl.returnType.descriptionName)', expected '\(opReq.returnType.descriptionName)'"
                    )
                }
                if !implEffects.isSubset(of: reqEffects) {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' permits side effects '\(implEffects.description)', exceeding requirement '\(reqEffects.description)'"
                    )
                }
                if opReq.annotations.isPure && !implIsPure {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' must be '@pure'"
                    )
                }
            } else if let builtIn = builtInOperatorSignature(for: type, op: opReq.op, arity: opReq.params.count, env: ctx.env) {
                if builtIn.params != reqParamTypes || builtIn.returnType != opReq.returnType {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "built-in operator '\(opReq.op.rawValue)' signature does not match requirement"
                    )
                }
            } else {
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "missing operator '\(opReq.op.rawValue)'"
                )
            }
        }
    }

    private static func flattenRequirements(
        expr: LilaTypespecExpr,
        map: [String: LilaType],
        selfType: LilaType,
        assocMap: [String: LilaType],
        ctx: CheckContext,
        visited: Set<String>,
        into reqs: inout FlattenedRequirements
    ) {
        func resolveReqType(_ raw: LilaType) -> LilaType {
            let sub = substituteTypeRaw(raw, map: map, selfType: selfType)
            return resolveAssocWithMap(sub, selfType: selfType, assocMap: assocMap)
        }

        switch expr {
        case .behavioral(let members):
            for m in members {
                switch m {
                case .associatedType(let name, let constraint):
                    let subConstraint = constraint.map {
                        substituteTypespecExprRaw($0, map: map, selfType: selfType)
                    }
                    reqs.associatedTypes.append((name, subConstraint))
                case .field(let isMutable, let name, let type):
                    reqs.fields.append((isMutable, name, resolveReqType(type)))
                case .method(let annotations, let isMutating, let name, let params, let ret):
                    let resolvedParams = params.map { LilaParam(name: $0.name, type: resolveReqType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable) }
                    let resolvedRet = resolveReqType(ret)
                    reqs.methods.append((annotations, isMutating, name, resolvedParams, resolvedRet))
                case .operatorReq(let annotations, let op, let params, let ret):
                    let resolvedParams = params.map { LilaParam(name: $0.name, type: resolveReqType($0.type), isTake: $0.isTake) }
                    let resolvedRet = resolveReqType(ret)
                    reqs.operators.append((annotations, op, resolvedParams, resolvedRet))
                }
            }

        case .intersection(let lhs, let rhs):
            flattenRequirements(expr: lhs, map: map, selfType: selfType, assocMap: assocMap, ctx: ctx, visited: visited, into: &reqs)
            flattenRequirements(expr: rhs, map: map, selfType: selfType, assocMap: assocMap, ctx: ctx, visited: visited, into: &reqs)

        case .union:
            reqs.unions.append(substituteTypespecExprRaw(expr, map: map, selfType: selfType))

        case .named(let name, let args):
            if visited.contains(name) { return }
            let subArgs = args.map { resolveReqType($0) }
            if let def = ctx.env.lookupTypespec(name) {
                if def.isBuiltIn && def.isSealed {
                    reqs.unions.append(.named(name: name, typeArgs: subArgs))
                    return
                }
                guard let subBody = def.body else { return }
                let nextMap = typeParamSubstitutionMap(def.typeParams, args: subArgs)
                var nextVisited = visited
                nextVisited.insert(name)
                flattenRequirements(
                    expr: subBody,
                    map: nextMap,
                    selfType: selfType,
                    assocMap: assocMap,
                    ctx: ctx,
                    visited: nextVisited,
                    into: &reqs
                )
            }
        }
    }

    static func typespecRequiresMutatingMethod(
        conformances: [LilaTypespecRef],
        methodName: String,
        selfType: LilaType,
        assocMap: [String: LilaType],
        ctx: CheckContext
    ) -> Bool {
        for ref in conformances {
            guard let specDef = ctx.env.lookupTypespec(ref.name),
                  let body = specDef.body else { continue }
            let specMap = typeParamSubstitutionMap(specDef.typeParams, args: ref.typeArgs)
            var reqs = FlattenedRequirements()
            flattenRequirements(
                expr: body,
                map: specMap,
                selfType: selfType,
                assocMap: assocMap,
                ctx: ctx,
                visited: [specDef.name],
                into: &reqs
            )
            if reqs.methods.contains(where: { $0.name == methodName && $0.isMutating }) {
                return true
            }
        }
        return false
    }

    private static func resolveAssocWithMap(
        _ type: LilaType,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaType {
        switch type {
        case .associated(let base, let member):
            let resolvedBase = resolveAssocWithMap(base, selfType: selfType, assocMap: assocMap)
            if resolvedBase == selfType, let bound = assocMap[member] {
                return bound
            }
            return .associated(base: resolvedBase, member: member)
        case .generic(let name, let args):
            return .generic(name: name, args: args.map { resolveAssocWithMap($0, selfType: selfType, assocMap: assocMap) })
        case .buffer(let elem):
            return .buffer(resolveAssocWithMap(elem, selfType: selfType, assocMap: assocMap))
        case .pointer(let kind, let pointee):
            return .pointer(kind, resolveAssocWithMap(pointee, selfType: selfType, assocMap: assocMap))
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: params.map { resolveAssocWithMap($0, selfType: selfType, assocMap: assocMap) },
                returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap))
        case .localComposite(let inner):
            return .localComposite(resolveAssocWithMap(inner, selfType: selfType, assocMap: assocMap))
        default:
            return type
        }
    }

    static func allAssociatedTypes(for type: LilaType, ctx: CheckContext) -> [String: LilaType] {
        var result: [String: LilaType] = [:]
        switch type {
        case .custom(let name):
            if let obj = ctx.env.lookupObject(name) {
                for (k, v) in obj.associatedTypes { result[k] = v }
            }
            if let u = ctx.env.lookupUnion(name) {
                for (k, v) in u.associatedTypes { result[k] = v }
            }
        case .generic(let name, let args):
            if let obj = ctx.env.lookupObject(name) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                for (k, v) in obj.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: subMap, selfType: type)
                }
            }
            if let u = ctx.env.lookupUnion(name) {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                for (k, v) in u.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: subMap, selfType: type)
                }
            }
        default:
            break
        }
        return result
    }

    private static func lookupFieldRequirement(
        name: String,
        on type: LilaType,
        ctx: CheckContext
    ) -> (visibility: LilaVisibility, isMutable: Bool, type: LilaType)? {
        switch type {
        case .custom(let typeName):
            if let st = ctx.env.lookupStruct(typeName),
               let f = st.fields.first(where: { $0.name == name }) {
                return (.public, true, f.type)
            }
            if let obj = ctx.env.lookupObject(typeName),
               let f = obj.fields.first(where: { $0.name == name }) {
                return (f.visibility, f.isMutable, f.type)
            }
            return nil
        case .generic(let typeName, let args):
            if let st = ctx.env.lookupStruct(typeName),
               let f = st.fields.first(where: { $0.name == name }) {
                let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                let t = substituteTypeRaw(f.type, map: subMap, selfType: type)
                return (.public, true, t)
            }
            if let obj = ctx.env.lookupObject(typeName),
               let f = obj.fields.first(where: { $0.name == name }) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let t = substituteTypeRaw(f.type, map: subMap, selfType: type)
                return (f.visibility, f.isMutable, t)
            }
            return nil
        default:
            return nil
        }
    }

    private static func lookupMethodForConformance(
        name: String,
        on type: LilaType,
        ctx: CheckContext
    ) -> (method: LilaObjectMethod, effectiveEffects: LilaEffectSet, isPure: Bool)? {
        switch type {
        case .custom(let typeName):
            if let obj = ctx.env.lookupObject(typeName), let m = obj.methods[name] {
                let objDefault = obj.annotations.effectiveEffects(default: .none)
                return (m, m.annotations.effectiveEffects(default: objDefault), m.annotations.isPure)
            }
            if let u = ctx.env.lookupUnion(typeName), let m = u.methods[name] {
                let uDefault = u.annotations.effectiveEffects(default: .none)
                return (m, m.annotations.effectiveEffects(default: uDefault), m.annotations.isPure)
            }
        case .generic(let typeName, let args):
            if let obj = ctx.env.lookupObject(typeName), let m = obj.methods[name] {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let subParams = m.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                }
                let subRet = substituteTypeRaw(m.returnType, map: subMap, selfType: type)
                let subM = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: subParams,
                    returnType: subRet,
                    body: m.body
                )
                let objDefault = obj.annotations.effectiveEffects(default: .none)
                return (subM, m.annotations.effectiveEffects(default: objDefault), m.annotations.isPure)
            }
            if let u = ctx.env.lookupUnion(typeName), let m = u.methods[name] {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                let subParams = m.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                }
                let subRet = substituteTypeRaw(m.returnType, map: subMap, selfType: type)
                let subM = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: subParams,
                    returnType: subRet,
                    body: m.body
                )
                let uDefault = u.annotations.effectiveEffects(default: .none)
                return (subM, m.annotations.effectiveEffects(default: uDefault), m.annotations.isPure)
            }
        default:
            break
        }
        return nil
    }

    private static func lookupOperatorForConformance(
        key: OperatorKey,
        on type: LilaType,
        ctx: CheckContext
    ) -> (decl: LilaOperatorDecl, effectiveEffects: LilaEffectSet, isPure: Bool)? {
        switch type {
        case .custom(let typeName):
            if let obj = ctx.env.lookupObject(typeName), let opDecl = obj.operators[key] {
                let objDefault = obj.annotations.effectiveEffects(default: .none)
                return (opDecl, opDecl.annotations.effectiveEffects(default: objDefault), opDecl.annotations.isPure)
            }
            if let u = ctx.env.lookupUnion(typeName), let opDecl = u.operators[key] {
                let uDefault = u.annotations.effectiveEffects(default: .none)
                return (opDecl, opDecl.annotations.effectiveEffects(default: uDefault), opDecl.annotations.isPure)
            }
        case .generic(let typeName, let args):
            if let obj = ctx.env.lookupObject(typeName), let opDecl = obj.operators[key] {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let subParams = opDecl.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type), isTake: $0.isTake)
                }
                let subRet = substituteTypeRaw(opDecl.returnType, map: subMap, selfType: type)
                let subOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: subParams,
                    returnType: subRet,
                    body: opDecl.body
                )
                let objDefault = obj.annotations.effectiveEffects(default: .none)
                return (subOp, opDecl.annotations.effectiveEffects(default: objDefault), opDecl.annotations.isPure)
            }
            if let u = ctx.env.lookupUnion(typeName), let opDecl = u.operators[key] {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                let subParams = opDecl.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type), isTake: $0.isTake)
                }
                let subRet = substituteTypeRaw(opDecl.returnType, map: subMap, selfType: type)
                let subOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: subParams,
                    returnType: subRet,
                    body: opDecl.body
                )
                let uDefault = u.annotations.effectiveEffects(default: .none)
                return (subOp, opDecl.annotations.effectiveEffects(default: uDefault), opDecl.annotations.isPure)
            }
        default:
            break
        }
        return nil
    }

    // MARK: - Duplicate Conformance Detection

    private static func checkDuplicateConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        scopeIdx: Int,
        ctx: CheckContext
    ) throws {
        func verifyList(targetType: LilaType, conformances: [LilaTypespecRef]) throws {
            var seenInSameList: [LilaTypespecRef] = []
            for ref in conformances {
                if let prev = seenInSameList.first(where: {
                    $0 == ref || typespecRefImplies($0, ref, env: ctx.env) || typespecRefImplies(ref, $0, env: ctx.env)
                }) {
                    let dupName = typespecRefImplies(prev, ref, env: ctx.env) ? ref.descriptionName : prev.descriptionName
                    throw LilaCompileError.duplicateConformance(type: targetType.descriptionName, typespec: dupName)
                }
                seenInSameList.append(ref)
            }
        }

        let scope = ctx.env.scopes[scopeIdx]
        for name in newtypeNames {
            if let nt = scope.newtypes[name], !nt.conformances.isEmpty {
                try verifyList(targetType: .custom(name), conformances: nt.conformances)
            }
        }
        for name in structNames {
            if let st = scope.structs[name], !st.conformances.isEmpty {
                let target: LilaType = st.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: st.typeParams.map { .custom($0.name) })
                try verifyList(targetType: target, conformances: st.conformances)
            }
        }
        for name in unionNames {
            if let u = scope.unions[name], !u.conformances.isEmpty {
                let target: LilaType = u.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: u.typeParams.map { .custom($0.name) })
                try verifyList(targetType: target, conformances: u.conformances)
            }
        }
        for name in objectNames {
            if let obj = scope.objects[name], !obj.conformances.isEmpty {
                let target: LilaType = obj.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: obj.typeParams.map { .custom($0.name) })
                try verifyList(targetType: target, conformances: obj.conformances)
            }
        }
    }

    private static func typespecRefImplies(_ a: LilaTypespecRef, _ b: LilaTypespecRef, env: LilaTypeEnv) -> Bool {
        if a == b { return true }
        return constraintImplies(
            .named(name: a.name, typeArgs: a.typeArgs),
            .named(name: b.name, typeArgs: b.typeArgs),
            env: env
        )
    }

    // MARK: - Type Unification & Substitution

    static func unifyType(
        pattern: LilaType,
        concrete: LilaType,
        typeParamNames: Set<String>,
        bindings: inout [String: LilaType],
        allowTopLevelPointerCoercion: Bool = false
    ) -> Bool {
        switch pattern {
        case .custom(let pName) where typeParamNames.contains(pName):
            if let existing = bindings[pName] {
                return existing == concrete
            }
            bindings[pName] = concrete
            return true

        case .generic(let pName, let pArgs):
            guard case .generic(let cName, let cArgs) = concrete,
                  pName == cName,
                  pArgs.count == cArgs.count else {
                return false
            }
            for (pArg, cArg) in zip(pArgs, cArgs) {
                if !unifyType(pattern: pArg, concrete: cArg, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return true

        case .buffer(let pElem):
            guard case .buffer(let cElem) = concrete else { return false }
            return unifyType(pattern: pElem, concrete: cElem, typeParamNames: typeParamNames, bindings: &bindings)

        case .pointer(let pKind, let pPointee):
            if allowTopLevelPointerCoercion {
                let cPointee = concrete.pointeeType ?? concrete
                return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)
            }
            guard case .pointer(let cKind, let cPointee) = concrete, pKind == cKind else { return false }
            return unifyType(pattern: pPointee, concrete: cPointee, typeParamNames: typeParamNames, bindings: &bindings)

        case .function(let pParams, let pRet, let pEffects, let pPure):
            guard case .function(let cParams, let cRet, let cEffects, let cPure) = concrete,
                  pParams.count == cParams.count,
                  cEffects.isSubset(of: pEffects),
                  (!pPure || cPure) else {
                return false
            }
            for (pArg, cArg) in zip(pParams, cParams) {
                if !unifyType(pattern: pArg, concrete: cArg, typeParamNames: typeParamNames, bindings: &bindings) {
                    return false
                }
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .invocation(let pRet, _, _):
            guard case .invocation(let cRet, _, _) = concrete else {
                return false
            }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .threadHandle(let pRet):
            guard case .threadHandle(let cRet) = concrete else { return false }
            return unifyType(pattern: pRet, concrete: cRet, typeParamNames: typeParamNames, bindings: &bindings)

        case .localComposite(let pInner):
            let cInner: LilaType
            if case .localComposite(let ci) = concrete {
                cInner = ci
            } else {
                cInner = concrete
            }
            return unifyType(pattern: pInner, concrete: cInner, typeParamNames: typeParamNames, bindings: &bindings)

        default:
            return pattern == concrete
        }
    }

    static func typeParamSubstitutionMap(_ params: [LilaTypeParam], args: [LilaType]) -> [String: LilaType] {
        var map: [String: LilaType] = [:]
        for (i, tp) in params.enumerated() where i < args.count {
            map[tp.name] = args[i]
        }
        return map
    }

    /// Substitutes type variables without resolving `.associated` against concrete objects (safe during early Pass 2/3).
    static func substituteTypeRaw(
        _ type: LilaType,
        map: [String: LilaType],
        selfType: LilaType?
    ) -> LilaType {
        switch type {
        case .selfType:
            return selfType ?? .selfType
        case .custom(let name):
            return map[name] ?? .custom(name)
        case .generic(let name, let args):
            let subArgs = args.map { substituteTypeRaw($0, map: map, selfType: selfType) }
            return .generic(name: name, args: subArgs)
        case .buffer(let elem):
            return .buffer(substituteTypeRaw(elem, map: map, selfType: selfType))
        case .pointer(let kind, let pointee):
            return .pointer(kind, substituteTypeRaw(pointee, map: map, selfType: selfType))
        case .associated(let base, let member):
            let subBase = substituteTypeRaw(base, map: map, selfType: selfType)
            return .associated(base: subBase, member: member)
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: params.map { substituteTypeRaw($0, map: map, selfType: selfType) },
                returnType: substituteTypeRaw(returnType, map: map, selfType: selfType),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: substituteTypeRaw(returnType, map: map, selfType: selfType),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: substituteTypeRaw(returnType, map: map, selfType: selfType))
        case .localComposite(let inner):
            return .localComposite(substituteTypeRaw(inner, map: map, selfType: selfType))
        default:
            return type
        }
    }

    static func substituteTypespecExprRaw(
        _ expr: LilaTypespecExpr,
        map: [String: LilaType],
        selfType: LilaType?
    ) -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            let subArgs = args.map { substituteTypeRaw($0, map: map, selfType: selfType) }
            return .named(name: name, typeArgs: subArgs)
        case .behavioral(let members):
            let subMembers: [LilaTypespecMember] = members.map { m in
                switch m {
                case .associatedType(let name, let constraint):
                    let subC = constraint.map { substituteTypespecExprRaw($0, map: map, selfType: selfType) }
                    return .associatedType(name: name, constraint: subC)
                case .field(let isMutable, let name, let type):
                    return .field(isMutable: isMutable, name: name, type: substituteTypeRaw(type, map: map, selfType: selfType))
                case .method(let annotations, let isMutating, let name, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                    }
                    let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
                    return .method(annotations: annotations, isMutating: isMutating, name: name, params: subParams, returnType: subRet)
                case .operatorReq(let annotations, let op, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType), isTake: $0.isTake)
                    }
                    let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
                    return .operatorReq(annotations: annotations, op: op, params: subParams, returnType: subRet)
                }
            }
            return .behavioral(members: subMembers)
        case .intersection(let l, let r):
            return .intersection(
                substituteTypespecExprRaw(l, map: map, selfType: selfType),
                substituteTypespecExprRaw(r, map: map, selfType: selfType)
            )
        case .union(let l, let r):
            return .union(
                substituteTypespecExprRaw(l, map: map, selfType: selfType),
                substituteTypespecExprRaw(r, map: map, selfType: selfType)
            )
        }
    }

    static func resolveAssociatedType(
        _ type: LilaType,
        ctx: CheckContext
    ) throws -> LilaType {
        switch type {
        case .associated(let base, let member):
            let resolvedBase = try resolveAssociatedType(base, ctx: ctx)
            if resolvedBase == .selfType {
                if let bound = ctx.currentAssociatedTypes[member] {
                    return bound
                }
                if let selfType = ctx.currentSelfType {
                    return try resolveAssociatedType(.associated(base: selfType, member: member), ctx: ctx)
                }
                throw LilaCompileError.selfTypeOutsideTypeContext
            }
            if isConcreteType(resolvedBase, ctx: ctx) {
                let assocMap = allAssociatedTypes(for: resolvedBase, ctx: ctx)
                if let bound = assocMap[member] {
                    return try resolveAssociatedType(bound, ctx: ctx)
                }
                throw LilaCompileError.undefinedAssociatedType(type: resolvedBase.descriptionName, member: member)
            }
            // Abstract base (type parameter or nested associated type)
            let caps = capabilities(for: resolvedBase, ctx: ctx)
            guard caps.associatedTypes.keys.contains(member) else {
                throw LilaCompileError.undefinedAssociatedType(type: resolvedBase.descriptionName, member: member)
            }
            return .associated(base: resolvedBase, member: member)

        case .generic(let name, let args):
            let resolvedArgs = try args.map { try resolveAssociatedType($0, ctx: ctx) }
            return .generic(name: name, args: resolvedArgs)
        case .buffer(let elem):
            return .buffer(try resolveAssociatedType(elem, ctx: ctx))
        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveAssociatedType(pointee, ctx: ctx))

        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map { try resolveAssociatedType($0, ctx: ctx) },
                returnType: try resolveAssociatedType(returnType, ctx: ctx),
                effects: effects,
                isPure: isPure
            )

        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: try resolveAssociatedType(returnType, ctx: ctx),
                effects: effects,
                isPure: isPure
            )

        case .threadHandle(let returnType):
            return .threadHandle(returnType: try resolveAssociatedType(returnType, ctx: ctx))

        case .localComposite(let inner):
            return try resolveAssociatedType(inner, ctx: ctx)

        default:
            return type
        }
    }

    static func substituteType(
        _ type: LilaType,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaType {
        let raw = substituteTypeRaw(type, map: map, selfType: selfType)
        return try resolveAssociatedType(raw, ctx: ctx)
    }

    private static func substituteTypeParams(
        _ typeParams: [LilaTypeParam],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> (params: [LilaTypeParam], innerMap: [String: LilaType]) {
        var innerMap = map
        for tp in typeParams { innerMap.removeValue(forKey: tp.name) }
        let subParams = try typeParams.map { tp -> LilaTypeParam in
            switch tp.kind {
            case .type:
                let subConstraint = tp.constraint.map {
                    substituteTypespecExprRaw($0, map: innerMap, selfType: selfType)
                }
                return LilaTypeParam(name: tp.name, constraint: subConstraint, kind: .type)
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: tp.name,
                    constraint: nil,
                    kind: .comptimeValue(try substituteType(t, map: innerMap, selfType: selfType, ctx: ctx))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: tp.name,
                    constraint: nil,
                    kind: .comptimeFunction(try substituteType(t, map: innerMap, selfType: selfType, ctx: ctx))
                )
            }
        }
        return (subParams, innerMap)
    }

    private static func substituteMethodsAndOperators(
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> ([LilaObjectMethod], [LilaOperatorDecl]) {
        let subMethods = try methods.map { m in
            let subParams = try m.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(m.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try m.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaObjectMethod(
                annotations: m.annotations,
                visibility: m.visibility,
                isMutating: m.isMutating,
                name: m.name,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )
        }
        let subOps = try operators.map { op in
            let subParams = try op.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(op.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try op.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try op.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaOperatorDecl(
                annotations: op.annotations,
                visibility: op.visibility,
                op: op.op,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )
        }
        return (subMethods, subOps)
    }

    static func substituteStmt(
        _ stmt: LilaStmt,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaStmt {
        switch stmt {
        case .moduleHeader, .moduleDecl, .openDecl, .strictnessDirective, .documented:
            return stmt

        case .letDecl(let vis, let name, let type, let value):
            let subType = try type.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subVal = try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            return .letDecl(visibility: vis, name: name, type: subType, value: subVal)

        case .varDecl(let name, let type, let value):
            let subType = try type.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subVal = try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            return .varDecl(name: name, type: subType, value: subVal)

        case .assignment(let name, let value):
            return .assignment(name: name, value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                member: member,
                value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            )

        case .subscriptAssignment(let target, let index, let value):
            return .subscriptAssignment(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                index: try substituteExpr(index, map: map, selfType: selfType, ctx: ctx),
                value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            )

        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: try substituteExpr(cond, map: map, selfType: selfType, ctx: ctx),
                thenBranch: try thenBranch.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                elseBranch: try elseBranch.map { try $0.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) } }
            )

        case .whileLoop(let cond, let body):
            return .whileLoop(
                cond: try substituteExpr(cond, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forLoop(let varName, let start, let end, let body):
            return .forLoop(
                varName: varName,
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return .forRangeLoop(
                varName: varName,
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                isInclusive: isInclusive,
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .forEachLoop(let varName, let mode, let collection, let body):
            return .forEachLoop(
                varName: varName,
                mode: mode,
                collection: try substituteExpr(collection, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .breakStmt, .continueStmt:
            return stmt

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let ret, let body, let whereDecls):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: selfType, ctx: ctx)
            let subParams = try params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: selfType, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let subRet = try substituteType(ret, map: innerMap, selfType: selfType, ctx: ctx)
            let subBody = try body.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
            let subWhere = try whereDecls.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
            return .funcDecl(
                visibility: vis,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: subTypeParams,
                params: subParams,
                returnType: subRet,
                body: subBody,
                whereDecls: subWhere
            )

        case .matchStmt(let subject, let arms):
            let subSubject = try substituteExpr(subject, map: map, selfType: selfType, ctx: ctx)
            let subArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: arm.pattern,
                    guardExpr: try arm.guardExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    body: try arm.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchStmt(subject: subSubject, arms: subArms)

        case .structDecl(let vis, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subFields = try fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let subDeinit = try deinitBody.map { try $0.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) } }
            return .structDecl(
                visibility: vis,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                fields: subFields,
                deinitBody: subDeinit
            )

        case .unionDecl(let vis, let annotations, let name, let typeParams, let conformances, let variants, let assocTypes, let methods, let operators):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subVariants = try variants.map { v in
                LilaUnionVariant(
                    name: v.name,
                    fields: try v.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
                    }
                )
            }
            let subAssoc = try assocTypes.map {
                LilaAssociatedTypeBinding(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let (subMethods, subOps) = try substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            return .unionDecl(
                visibility: vis,
                annotations: annotations,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                variants: subVariants,
                associatedTypes: subAssoc,
                methods: subMethods,
                operators: subOps
            )

        case .objectDecl(let vis, let annotations, let isSynchronized, let isIsolated, let isLocal, let name, let typeParams, let conformances, let assocTypes, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subAssoc = try assocTypes.map {
                LilaAssociatedTypeBinding(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let subFields = try fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx),
                    defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: innerMap, selfType: nil, ctx: ctx) }
                )
            }
            let subInit: LilaObjectInit? = try initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let b = try initDef.body.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                let w = try initDef.whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: b, whereDecls: w)
            }
            let subDeinit: LilaObjectDeinit? = try deinitDecl.map { deinitDef in
                let b = try deinitDef.body.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                let w = try deinitDef.whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                return LilaObjectDeinit(annotations: deinitDef.annotations, body: b, whereDecls: w)
            }
            let (subMethods, subOps) = try substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            let subWhere = try whereDecls.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
            return .objectDecl(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                typeParams: subTypeParams,
                conformances: subConf,
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                deinitDecl: subDeinit,
                methods: subMethods,
                operators: subOps,
                whereDecls: subWhere
            )

        case .newtypeDecl(let vis, let name, let underlyingType, let conformances):
            let subUnderlying = try substituteType(underlyingType, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: map, selfType: nil) })
            }
            return .newtypeDecl(visibility: vis, name: name, underlyingType: subUnderlying, conformances: subConf)

        case .aliasDecl(let vis, let name, let target):
            if let sub = map[target] {
                if case .constant(.function(let fname)) = sub {
                    return .aliasDecl(visibility: vis, name: name, target: fname)
                }
                return .aliasTypeDecl(visibility: vis, name: name, targetType: sub)
            }
            return stmt

        case .aliasTypeDecl(let vis, let name, let targetType):
            return .aliasTypeDecl(visibility: vis, name: name, targetType: try substituteType(targetType, map: map, selfType: selfType, ctx: ctx))

        case .genericAliasDecl(let vis, let name, let typeParams, let targetType):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subTarget = try substituteType(targetType, map: innerMap, selfType: nil, ctx: ctx)
            return .genericAliasDecl(visibility: vis, name: name, typeParams: subTypeParams, targetType: subTarget)

        case .typespecDecl(let vis, let name, let isSealed, let typeParams, let permittedTypes, let body):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subBody = body.map { substituteTypespecExprRaw($0, map: innerMap, selfType: nil) }
            return .typespecDecl(
                visibility: vis,
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                permittedTypes: permittedTypes,
                body: subBody
            )

        case .comptimeBlock(let body):
            return .comptimeBlock(try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) })

        case .block(let body):
            return .block(try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) })

        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingle, let body, let whereDecls):
            let subParams = try params.map { p in
                let subT: LilaType = (p.type == .inferred) ? .inferred : try substituteType(p.type, map: map, selfType: selfType, ctx: ctx)
                return LilaParam(name: p.name, type: subT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
            }
            let subRet: LilaType? = try ret.map { rt in
                rt == .inferred ? .inferred : try substituteType(rt, map: map, selfType: selfType, ctx: ctx)
            }
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            let subWhere = try whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .closureDecl(
                annotations: ann,
                name: name,
                captures: captures,
                params: subParams,
                returnType: subRet,
                isSingleExprBody: isSingle,
                body: subBody,
                whereDecls: subWhere
            )

        case .stmtWithWhere(let innerStmt, let whereDecls):
            return .stmtWithWhere(
                stmt: try substituteStmt(innerStmt, map: map, selfType: selfType, ctx: ctx),
                whereDecls: try whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .expr(let expr):
            return .expr(try substituteExpr(expr, map: map, selfType: selfType, ctx: ctx))
        }
    }

    static func substituteExpr(
        _ expr: LilaExpr,
        map: [String: LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws -> LilaExpr {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef:
            return expr

        case .variable(let name):
            if case .constant(let c)? = map[name] {
                return comptimeValueExpr(c, declared: map["#type:" + name])
            }
            return expr

        case .functionRef:
            return expr

        case .callValue(let callee, let args):
            return .callValue(
                callee: try substituteExpr(callee, map: map, selfType: selfType, ctx: ctx),
                args: try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            )

        case .numericConvert(let target, let inner):
            return .numericConvert(
                target: try substituteType(target, map: map, selfType: selfType, ctx: ctx),
                expr: try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx)
            )

        case .unary(let op, let inner):
            return .unary(op: op, expr: try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .binary(let op, let lhs, let rhs):
            return .binary(
                op: op,
                lhs: try substituteExpr(lhs, map: map, selfType: selfType, ctx: ctx),
                rhs: try substituteExpr(rhs, map: map, selfType: selfType, ctx: ctx)
            )

        case .call(let name, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            if case .constant(.function(let fname))? = map[name] {
                return .callValue(callee: .functionRef(fname), args: subArgs)
            }
            return .call(name: name, args: subArgs)

        case .genericCall(let name, let typeArgs, let args):
            let subTypeArgs = try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .genericCall(name: name, typeArgs: subTypeArgs, args: subArgs)

        case .memberAccess(let target, let member):
            return .memberAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                member: member
            )

        case .methodCall(let target, let method, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .methodCall(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                method: method,
                args: subArgs
            )

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let subTypeArgs = try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map { arr in
                try arr.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            }
            return .qualifiedVariant(typeName: typeName, typeArgs: subTypeArgs, variant: variant, args: subArgs)

        case .variantCandidates(let unionNames, let variant, let args):
            let subArgs = try args.map { arr in
                try arr.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            }
            return .variantCandidates(unionNames: unionNames, variant: variant, args: subArgs)

        case .constructUnion(let typeName, let variant, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, marker: $0.marker, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .constructUnion(typeName: typeName, variant: variant, args: subArgs)

        case .arrayLiteral(let elems):
            return .arrayLiteral(try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                index: try substituteExpr(index, map: map, selfType: selfType, ctx: ctx)
            )

        case .rangeExpr(let start, let end, let isInclusive):
            return .rangeExpr(
                start: try substituteExpr(start, map: map, selfType: selfType, ctx: ctx),
                end: try substituteExpr(end, map: map, selfType: selfType, ctx: ctx),
                isInclusive: isInclusive
            )

        case .rangeSlice(let target, let start, let end, let isInclusive):
            return .rangeSlice(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                start: try start.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                end: try end.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                isInclusive: isInclusive
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) },
                args: try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .constructBuffer(let elems, let capacity):
            return .constructBuffer(
                elements: try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                capacity: capacity
            )

        case .constructObjectDirect(let typeName, let fields):
            return .constructObjectDirect(
                typeName: typeName,
                fields: try fields.map { LilaFieldInit(name: $0.name, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx)) }
            )

        case .comptimeExpr(let inner):
            return .comptimeExpr(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .compileError(let msg):
            return .compileError(try substituteExpr(msg, map: map, selfType: selfType, ctx: ctx))

        case .reflectCall(let method, let targetType, let args):
            let subTarget = try targetType.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) }
            return .reflectCall(method: method, targetType: subTarget, args: subArgs)

        case .take(let inner):
            return .take(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .mutBorrow(let inner):
            return .mutBorrow(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .optionalTake(let target, let unionType):
            return .optionalTake(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                unionType: try substituteType(unionType, map: map, selfType: selfType, ctx: ctx)
            )

        case .convertPointer(let kind, let value):
            return .convertPointer(kind: kind, expr: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))

        case .invocation(let inner):
            return .invocation(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .createInvocation(let fnName, let args, let movedVars):
            return .createInvocation(
                functionName: fnName,
                args: try args.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                movedVars: movedVars
            )

        case .tryExpr(let inner, _):
            return .tryExpr(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx), targetResultType: nil)

        case .closureExpr(let ann, let captures, let params, let ret, let isSingle, let body):
            let subParams = try params.map { p in
                let subT: LilaType = (p.type == .inferred) ? .inferred : try substituteType(p.type, map: map, selfType: selfType, ctx: ctx)
                return LilaParam(name: p.name, type: subT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
            }
            let subRet: LilaType? = try ret.map { rt in
                rt == .inferred ? .inferred : try substituteType(rt, map: map, selfType: selfType, ctx: ctx)
            }
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .closureExpr(
                annotations: ann,
                captures: captures,
                params: subParams,
                returnType: subRet,
                isSingleExprBody: isSingle,
                body: subBody
            )

        case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
            let subCaptures = try captures.map { c in
                LilaLoweredCapture(
                    name: c.name,
                    type: try substituteType(c.type, map: map, selfType: selfType, ctx: ctx),
                    initExpr: try substituteExpr(c.initExpr, map: map, selfType: selfType, ctx: ctx),
                    isOwnedMove: c.isOwnedMove
                )
            }
            let subParams = try params.map { p in
                LilaParam(
                    name: p.name,
                    type: try substituteType(p.type, map: map, selfType: selfType, ctx: ctx),
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable
                )
            }
            let subRet = try substituteType(ret, map: map, selfType: selfType, ctx: ctx)
            let subBody = try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return .loweredClosure(
                name: name,
                annotations: ann,
                captures: subCaptures,
                params: subParams,
                returnType: subRet,
                body: subBody
            )

        case .matchExpr(let subject, let arms):
            let subSubject = try substituteExpr(subject, map: map, selfType: selfType, ctx: ctx)
            let subArms = try arms.map { arm in
                LilaMatchExprArm(
                    pattern: arm.pattern,
                    guardExpr: try arm.guardExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    statements: try arm.statements.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) },
                    valueExpr: try arm.valueExpr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchExpr(subject: subSubject, arms: subArms)
        }
    }

    /// Expression that stands for a substituted compile-time parameter inside a monomorphized body.
    static func comptimeValueExpr(_ value: LilaConstValue, declared: LilaType?) -> LilaExpr {
        switch value {
        case .bool(let b):
            return .boolean(b)
        case .string(let s):
            return .string(s)
        case .function(let name):
            return .functionRef(name)
        case .int(let v):
            let literal: LilaExpr = v < 0
                ? .unary(op: .negate, expr: .intLiteral(String(v.magnitude)))
                : .intLiteral(String(v))
            let typeName = (declared ?? .int64).descriptionName
            return .call(name: typeName, args: [LilaCallArg(expr: literal)])
        }
    }
}
