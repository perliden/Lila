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
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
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
            case .single(false): kindTag = "SinglePtr"
            case .single(true): kindTag = "SingleMutPtr"
            case .multiple(false): kindTag = "MultiplePtr"
            case .multiple(true): kindTag = "MultipleMutPtr"
            case .local(false, false): kindTag = "LocalPtr"
            case .local(false, true): kindTag = "LocalMutPtr"
            case .local(true, false): kindTag = "LocalMultiplePtr"
            case .local(true, true): kindTag = "LocalMultipleMutPtr"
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
        case .reflectDescriptor(let r):
            return r.descriptionName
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
            default:
                return nil
            }
        }
        guard arity == 2 else { return nil }

        switch op {
        case .add, .subtract, .multiply, .divide:
            if type.isNumeric {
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
            if type != .void && env.eraseToRuntimeType(type) != .void && !LilaTypeChecker.containsFunctionType(type, env: env) {
                return ([type, type], .bool)
            }
            return nil
        case .not:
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
        default:
            return true
        }
    }

    static func baseTypeName(of type: LilaType) -> String? {
        switch type {
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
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
        case .pointer: return nil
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
            if def.isBuiltIn || def.body == nil {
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

            // Built-in numeric hierarchy: SignedInt -> Integer -> Number, UnsignedInt -> Integer -> Number, FloatingPoint -> Number.
            if haveName == "SignedInt" || haveName == "UnsignedInt" {
                let integerExpr = LilaTypespecExpr.named(name: "Integer", typeArgs: [])
                if constraintImplies(integerExpr, need, env: env, visited: nextVisited) {
                    return true
                }
            } else if haveName == "FloatingPoint" {
                let numberExpr = LilaTypespecExpr.named(name: "Number", typeArgs: [])
                if constraintImplies(numberExpr, need, env: env, visited: nextVisited) {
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
                   def.isBuiltIn || (!def.isSealed && isPurelyCompositional(body)) {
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
    /// (directly, via applicable `extend`, or transitively via implemented `&` typespecs).
    static func findConformanceTypeArgs(
        of type: LilaType,
        to typespecName: String,
        ctx: CheckContext
    ) -> [[LilaType]] {
        var results: [[LilaType]] = []

        // Built-in numeric sealed category memberships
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
        default:
            break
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

        // Applicable `extend` declarations
        let extCandidates = baseTypeName(of: type).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in extCandidates {
            if let bindings = matchExtension(ext, targetType: type, ctx: ctx) {
                for conf in ext.conformances {
                    let subArgs = conf.typeArgs.map { substituteTypeRaw($0, map: bindings, selfType: type) }
                    directConformances.append(LilaTypespecRef(name: conf.name, typeArgs: subArgs))
                }
            }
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

    /// Attempts to match an `extend` declaration against a concrete or instantiated `targetType`,
    /// verifying that all of the extension's generic constraints are satisfied.
    static func matchExtension(
        _ ext: CheckedExtensionDef,
        targetType: LilaType,
        ctx: CheckContext
    ) -> [String: LilaType]? {
        if ext.typeParams.isEmpty {
            return ext.targetType == targetType ? [:] : nil
        }
        let paramNames = Set(ext.typeParams.map(\.name))
        var bindings: [String: LilaType] = [:]
        guard unifyType(pattern: ext.targetType, concrete: targetType, typeParamNames: paramNames, bindings: &bindings) else {
            return nil
        }
        for tp in ext.typeParams {
            guard let bound = bindings[tp.name] else { return nil }
            if let constraint = tp.constraint {
                let subConstraint = substituteTypespecExprRaw(constraint, map: bindings, selfType: targetType)
                if !typeSatisfies(bound, subConstraint, ctx: ctx) {
                    return nil
                }
            }
        }
        return bindings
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
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: [:], selfType: selfType))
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
        let pureAnn = LilaAnnotations(sideEffects: LilaEffectSet.none, isPure: true)
        for op in [LilaOperatorSymbol.add, .subtract, .multiply, .divide] {
            caps.operators[OperatorKey(op: op, arity: 2)] = [([selfType, selfType], selfType, pureAnn)]
        }
        for op in [LilaOperatorSymbol.lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .equal, .notEqual] {
            caps.operators[OperatorKey(op: op, arity: 2)] = [([selfType, selfType], .bool, pureAnn)]
        }
        if signedInt || float {
            caps.operators[OperatorKey(op: .subtract, arity: 1)] = [([selfType], selfType, pureAnn)]
        }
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

    private struct ConformanceRecord {
        let typeParams: [LilaTypeParam]
        let targetType: LilaType
        let conformances: [LilaTypespecRef]
        let isExtension: Bool
    }

    static func verifyAllConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        newExtensions: [CheckedExtensionDef],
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
                isExtension: false,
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
                isExtension: false,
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
                isExtension: false,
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
                isExtension: false,
                ctx: innerCtx
            )
        }

        // 2. Validate & verify new `extend` declarations.
        for ext in newExtensions {
            var innerCtx = ctx
            for tp in ext.typeParams { innerCtx.activeTypeParams[tp.name] = tp.activeEntry }
            innerCtx.currentSelfType = ext.targetType
            innerCtx.currentAssociatedTypes = ext.associatedTypes
            try validateAndVerifyTypeConformances(
                type: ext.targetType,
                typeParams: ext.typeParams,
                conformances: ext.conformances,
                isExtension: true,
                ctx: innerCtx
            )
        }

        // 3. Check duplicate & overlapping conformances across all declarations in scope + enclosing scopes.
        try checkDuplicateAndOverlappingConformances(
            newtypeNames: newtypeNames,
            structNames: structNames,
            unionNames: unionNames,
            objectNames: objectNames,
            newExtensions: newExtensions,
            scopeIdx: scopeIdx,
            ctx: ctx
        )

        // 4. Check extension member/operator/associated-type conflicts with target types and overlapping extensions.
        try verifyNoExtensionMemberConflicts(newExtensions: newExtensions, ctx: ctx)
    }

    private static func verifyNoExtensionMemberConflicts(
        newExtensions: [CheckedExtensionDef],
        ctx: CheckContext
    ) throws {
        for ext in newExtensions {
            let targetDesc = ext.targetType.descriptionName
            let specDesc = ext.conformances.first?.descriptionName ?? "extend"
            let base = baseTypeName(of: ext.targetType)
            if let base {
                if let obj = ctx.env.lookupObject(base) {
                    for assocName in ext.associatedTypes.keys where obj.associatedTypes[assocName] != nil {
                        throw LilaCompileError.conflictingConformance(
                            type: targetDesc,
                            typespec: specDesc,
                            reason: "associated type '\(assocName)' is already declared on '\(base)'"
                        )
                    }
                    let fieldNames = Set(obj.fields.map(\.name))
                    for methodName in ext.methods.keys where obj.methods[methodName] != nil || fieldNames.contains(methodName) {
                        throw LilaCompileError.conflictingConformance(
                            type: targetDesc,
                            typespec: specDesc,
                            reason: "member '\(methodName)' is already declared on '\(base)'"
                        )
                    }
                    for opKey in ext.operators.keys where obj.operators[opKey] != nil {
                        throw LilaCompileError.conflictingConformance(
                            type: targetDesc,
                            typespec: specDesc,
                            reason: "operator '\(opKey.op.rawValue)' is already declared on '\(base)'"
                        )
                    }
                } else if let st = ctx.env.lookupStruct(base) {
                    let fieldNames = Set(st.fields.map(\.name))
                    for methodName in ext.methods.keys where fieldNames.contains(methodName) {
                        throw LilaCompileError.conflictingConformance(
                            type: targetDesc,
                            typespec: specDesc,
                            reason: "member '\(methodName)' is already declared on '\(base)'"
                        )
                    }
                }
            }

            let r1 = ConformanceRecord(
                typeParams: ext.typeParams,
                targetType: ext.targetType,
                conformances: ext.conformances,
                isExtension: true
            )
            let candidateExts = base.map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
            for other in candidateExts where other.id != ext.id {
                let b1 = baseTypeName(of: ext.targetType)
                let b2 = baseTypeName(of: other.targetType)
                if b1 != b2 { continue }
                let r2 = ConformanceRecord(
                    typeParams: other.typeParams,
                    targetType: other.targetType,
                    conformances: other.conformances,
                    isExtension: true
                )
                guard overlapReason(r1: r1, r2: r2, ctx: ctx) != nil else { continue }
                for assocName in ext.associatedTypes.keys where other.associatedTypes[assocName] != nil {
                    throw LilaCompileError.conflictingConformance(
                        type: targetDesc,
                        typespec: specDesc,
                        reason: "associated type '\(assocName)' conflicts with another extension for '\(other.targetType.descriptionName)'"
                    )
                }
                for methodName in ext.methods.keys where other.methods[methodName] != nil {
                    throw LilaCompileError.conflictingConformance(
                        type: targetDesc,
                        typespec: specDesc,
                        reason: "method '\(methodName)' conflicts with another extension for '\(other.targetType.descriptionName)'"
                    )
                }
                for opKey in ext.operators.keys where other.operators[opKey] != nil {
                    throw LilaCompileError.conflictingConformance(
                        type: targetDesc,
                        typespec: specDesc,
                        reason: "operator '\(opKey.op.rawValue)' conflicts with another extension for '\(other.targetType.descriptionName)'"
                    )
                }
            }
        }
    }

    private static func validateAndVerifyTypeConformances(
        type: LilaType,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        isExtension: Bool,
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
                if impl.params.map(\.type) != reqParamTypes {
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
                    let resolvedParams = params.map { LilaParam(name: $0.name, type: resolveReqType($0.type)) }
                    let resolvedRet = resolveReqType(ret)
                    reqs.methods.append((annotations, isMutating, name, resolvedParams, resolvedRet))
                case .operatorReq(let annotations, let op, let params, let ret):
                    let resolvedParams = params.map { LilaParam(name: $0.name, type: resolveReqType($0.type)) }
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
                if def.isBuiltIn {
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
        case .generic(let name, let args):
            if let obj = ctx.env.lookupObject(name) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                for (k, v) in obj.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: subMap, selfType: type)
                }
            }
        default:
            break
        }
        let extCandidates = baseTypeName(of: type).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in extCandidates {
            if let bindings = matchExtension(ext, targetType: type, ctx: ctx) {
                for (k, v) in ext.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: bindings, selfType: type)
                }
            }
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
        case .generic(let typeName, let args):
            if let obj = ctx.env.lookupObject(typeName), let m = obj.methods[name] {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let subParams = m.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type))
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
        default:
            break
        }
        let extCandidates = baseTypeName(of: type).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in extCandidates {
            if let bindings = matchExtension(ext, targetType: type, ctx: ctx), let m = ext.methods[name] {
                let subParams = m.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: bindings, selfType: type))
                }
                let subRet = substituteTypeRaw(m.returnType, map: bindings, selfType: type)
                let subM = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: subParams,
                    returnType: subRet,
                    body: m.body
                )
                return (subM, m.annotations.effectiveEffects(default: .none), m.annotations.isPure)
            }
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
        case .generic(let typeName, let args):
            if let obj = ctx.env.lookupObject(typeName), let opDecl = obj.operators[key] {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let subParams = opDecl.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: subMap, selfType: type))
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
        default:
            break
        }
        let extCandidates = baseTypeName(of: type).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in extCandidates {
            if let bindings = matchExtension(ext, targetType: type, ctx: ctx), let opDecl = ext.operators[key] {
                let subParams = opDecl.params.map {
                    LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: bindings, selfType: type))
                }
                let subRet = substituteTypeRaw(opDecl.returnType, map: bindings, selfType: type)
                let subOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: subParams,
                    returnType: subRet,
                    body: opDecl.body
                )
                return (subOp, opDecl.annotations.effectiveEffects(default: .none), opDecl.annotations.isPure)
            }
        }
        return nil
    }

    // MARK: - Duplicate & Overlapping Conformance Detection

    private static func checkDuplicateAndOverlappingConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        newExtensions: [CheckedExtensionDef],
        scopeIdx: Int,
        ctx: CheckContext
    ) throws {
        // Only examine base types touched by declarations in the current batch.
        var touchedBases = Set<String>()
        for n in newtypeNames where !(ctx.env.scopes[scopeIdx].newtypes[n]?.conformances.isEmpty ?? true) { touchedBases.insert(n) }
        for s in structNames where !(ctx.env.scopes[scopeIdx].structs[s]?.conformances.isEmpty ?? true) { touchedBases.insert(s) }
        for u in unionNames where !(ctx.env.scopes[scopeIdx].unions[u]?.conformances.isEmpty ?? true) { touchedBases.insert(u) }
        for o in objectNames where !(ctx.env.scopes[scopeIdx].objects[o]?.conformances.isEmpty ?? true) { touchedBases.insert(o) }
        for ext in newExtensions {
            if let base = baseTypeName(of: ext.targetType) {
                touchedBases.insert(base)
            }
        }
        if touchedBases.isEmpty { return }

        // Group conformance records across scopes for touched base types only.
        var recordsByBase: [String: [ConformanceRecord]] = [:]

        for scope in ctx.env.scopes {
            for (name, nt) in scope.newtypes where touchedBases.contains(name) && !nt.conformances.isEmpty {
                recordsByBase[name, default: []].append(
                    ConformanceRecord(typeParams: [], targetType: .custom(name), conformances: nt.conformances, isExtension: false)
                )
            }
            for (name, st) in scope.structs where touchedBases.contains(name) && !st.conformances.isEmpty {
                let target: LilaType = st.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: st.typeParams.map { .custom($0.name) })
                recordsByBase[name, default: []].append(
                    ConformanceRecord(typeParams: st.typeParams, targetType: target, conformances: st.conformances, isExtension: false)
                )
            }
            for (name, u) in scope.unions where touchedBases.contains(name) && !u.conformances.isEmpty {
                let target: LilaType = u.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: u.typeParams.map { .custom($0.name) })
                recordsByBase[name, default: []].append(
                    ConformanceRecord(typeParams: u.typeParams, targetType: target, conformances: u.conformances, isExtension: false)
                )
            }
            for (name, obj) in scope.objects where touchedBases.contains(name) && !obj.conformances.isEmpty {
                let target: LilaType = obj.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: obj.typeParams.map { .custom($0.name) })
                recordsByBase[name, default: []].append(
                    ConformanceRecord(typeParams: obj.typeParams, targetType: target, conformances: obj.conformances, isExtension: false)
                )
            }
            for ext in scope.extensions {
                let base = baseTypeName(of: ext.targetType) ?? ext.targetType.descriptionName
                guard touchedBases.contains(base) else { continue }
                recordsByBase[base, default: []].append(
                    ConformanceRecord(typeParams: ext.typeParams, targetType: ext.targetType, conformances: ext.conformances, isExtension: true)
                )
            }
        }

        for base in touchedBases {
            let records = recordsByBase[base] ?? []
            // Flatten into individual (recordIndex, record, confRef) entries
            var entries: [(recIdx: Int, rec: ConformanceRecord, ref: LilaTypespecRef)] = []
            for (recIdx, rec) in records.enumerated() {
                // Direct duplicates within the same `implements` list
                var seenInSameList: [LilaTypespecRef] = []
                for ref in rec.conformances {
                    if let prev = seenInSameList.first(where: {
                        $0 == ref || typespecRefImplies($0, ref, env: ctx.env) || typespecRefImplies(ref, $0, env: ctx.env)
                    }) {
                        let dupName = typespecRefImplies(prev, ref, env: ctx.env) ? ref.descriptionName : prev.descriptionName
                        throw LilaCompileError.duplicateConformance(type: rec.targetType.descriptionName, typespec: dupName)
                    }
                    seenInSameList.append(ref)
                    entries.append((recIdx, rec, ref))
                }
            }

            // Pairwise check across different records for the same base type
            for i in 0..<entries.count {
                for j in (i + 1)..<entries.count {
                    let e1 = entries[i]
                    let e2 = entries[j]
                    if e1.recIdx == e2.recIdx {
                        continue
                    }

                    // Check if targeting the same typespec or one implies the other
                    let sameOrTransitive = (e1.ref.name == e2.ref.name) ||
                        typespecRefImplies(e1.ref, e2.ref, env: ctx.env) ||
                        typespecRefImplies(e2.ref, e1.ref, env: ctx.env)
                    guard sameOrTransitive else { continue }

                    // Exact identical target types and identical parameter constraints -> duplicateConformance
                    if e1.rec.typeParams.isEmpty && e2.rec.typeParams.isEmpty && e1.rec.targetType == e2.rec.targetType {
                        let dupSpec = typespecRefImplies(e1.ref, e2.ref, env: ctx.env) ? e2.ref.descriptionName : e1.ref.descriptionName
                        throw LilaCompileError.duplicateConformance(type: e1.rec.targetType.descriptionName, typespec: dupSpec)
                    }

                    // Check if target patterns can unify (overlap)
                    if let unifiedReason = overlapReason(
                        r1: e1.rec,
                        r2: e2.rec,
                        ctx: ctx
                    ) {
                        if e1.rec.targetType == e2.rec.targetType && e1.rec.typeParams == e2.rec.typeParams {
                            let dupSpec = typespecRefImplies(e1.ref, e2.ref, env: ctx.env) ? e2.ref.descriptionName : e1.ref.descriptionName
                            throw LilaCompileError.duplicateConformance(type: e1.rec.targetType.descriptionName, typespec: dupSpec)
                        }
                        throw LilaCompileError.conflictingConformance(
                            type: e2.rec.targetType.descriptionName,
                            typespec: e2.ref.descriptionName,
                            reason: unifiedReason
                        )
                    }
                }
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

    private static func overlapReason(
        r1: ConformanceRecord,
        r2: ConformanceRecord,
        ctx: CheckContext
    ) -> String? {
        // Rename type parameters of r1 and r2 to disjoint fresh meta-names `$1_<name>` and `$2_<name>`
        let map1 = Dictionary(uniqueKeysWithValues: r1.typeParams.map { ($0.name, LilaType.custom("$1_\($0.name)")) })
        let map2 = Dictionary(uniqueKeysWithValues: r2.typeParams.map { ($0.name, LilaType.custom("$2_\($0.name)")) })
        let t1 = substituteTypeRaw(r1.targetType, map: map1, selfType: nil)
        let t2 = substituteTypeRaw(r2.targetType, map: map2, selfType: nil)

        var constraints1: [String: LilaTypespecExpr?] = [:]
        for tp in r1.typeParams {
            let subC = tp.constraint.map { substituteTypespecExprRaw($0, map: map1, selfType: nil) }
            constraints1["$1_\(tp.name)"] = subC
        }
        var constraints2: [String: LilaTypespecExpr?] = [:]
        for tp in r2.typeParams {
            let subC = tp.constraint.map { substituteTypespecExprRaw($0, map: map2, selfType: nil) }
            constraints2["$2_\(tp.name)"] = subC
        }

        let metaNames = Set(constraints1.keys).union(constraints2.keys)
        var mgu: [String: LilaType] = [:]
        guard unifyTwoPatterns(t1, t2, metaVars: metaNames, bindings: &mgu) else {
            // Provably disjoint targets (e.g., `Box<Int64>` vs `Box<String>`)
            return nil
        }

        // Check if any bound meta-variable has mutually incompatible concrete or built-in constraints
        for (meta, boundType) in mgu {
            let cOpt = constraints1[meta] ?? constraints2[meta] ?? nil
            if let c = cOpt {
                // If boundType is concrete (no meta-vars), check if it satisfies c
                if case .custom(let bName) = boundType, metaNames.contains(bName) {
                    let otherC = (constraints1[bName] ?? constraints2[bName]) ?? nil
                    if let c2 = otherC, areProvablyDisjointConstraints(c, c2, env: ctx.env) {
                        return nil
                    }
                } else if !containsMeta(boundType, metaVars: metaNames) {
                    if !typeSatisfies(boundType, c, ctx: ctx) {
                        return nil
                    }
                }
            }
        }

        return "overlaps with existing conformance for '\(r1.targetType.descriptionName)'"
    }

    private static func containsMeta(_ type: LilaType, metaVars: Set<String>) -> Bool {
        switch type {
        case .custom(let n): return metaVars.contains(n)
        case .generic(_, let args): return args.contains { containsMeta($0, metaVars: metaVars) }
        case .buffer(let elem): return containsMeta(elem, metaVars: metaVars)
        case .pointer(_, let pointee): return containsMeta(pointee, metaVars: metaVars)
        case .associated(let b, _): return containsMeta(b, metaVars: metaVars)
        case .function(let params, let ret, _, _):
            return params.contains { containsMeta($0, metaVars: metaVars) } || containsMeta(ret, metaVars: metaVars)
        default: return false
        }
    }

    private static func areProvablyDisjointConstraints(_ a: LilaTypespecExpr, _ b: LilaTypespecExpr, env: LilaTypeEnv) -> Bool {
        let builtInSets: [String: Set<String>] = [
            "SignedInt": ["Int16", "Int32", "Int64"],
            "UnsignedInt": ["UInt16", "UInt32", "UInt64"],
            "Integer": ["Int16", "Int32", "Int64", "UInt16", "UInt32", "UInt64"],
            "FloatingPoint": ["Float32", "Float64"],
            "Number": ["Int16", "Int32", "Int64", "UInt16", "UInt32", "UInt64", "Float32", "Float64"],
        ]
        if case .named(let na, _) = a, let sa = builtInSets[na],
           case .named(let nb, _) = b, let sb = builtInSets[nb] {
            return sa.isDisjoint(with: sb)
        }
        return false
    }

    private static func unifyTwoPatterns(
        _ a: LilaType,
        _ b: LilaType,
        metaVars: Set<String>,
        bindings: inout [String: LilaType]
    ) -> Bool {
        let ra = resolveMeta(a, metaVars: metaVars, bindings: bindings)
        let rb = resolveMeta(b, metaVars: metaVars, bindings: bindings)
        if ra == rb { return true }
        if case .custom(let na) = ra, metaVars.contains(na) {
            if containsMeta(rb, metaVars: [na]) { return false }
            bindings[na] = rb
            return true
        }
        if case .custom(let nb) = rb, metaVars.contains(nb) {
            if containsMeta(ra, metaVars: [nb]) { return false }
            bindings[nb] = ra
            return true
        }
        if case .generic(let na, let aa) = ra, case .generic(let nb, let ab) = rb,
           na == nb, aa.count == ab.count {
            for (x, y) in zip(aa, ab) {
                if !unifyTwoPatterns(x, y, metaVars: metaVars, bindings: &bindings) {
                    return false
                }
            }
            return true
        }
        if case .buffer(let ea) = ra, case .buffer(let eb) = rb {
            return unifyTwoPatterns(ea, eb, metaVars: metaVars, bindings: &bindings)
        }
        if case .pointer(let ka, let pa) = ra, case .pointer(let kb, let pb) = rb, ka == kb {
            return unifyTwoPatterns(pa, pb, metaVars: metaVars, bindings: &bindings)
        }
        if case .function(let pa, let reta, let ea, let pureA) = ra,
           case .function(let pb, let retb, let eb, let pureB) = rb,
           pa.count == pb.count, ea == eb, pureA == pureB {
            for (x, y) in zip(pa, pb) {
                if !unifyTwoPatterns(x, y, metaVars: metaVars, bindings: &bindings) {
                    return false
                }
            }
            return unifyTwoPatterns(reta, retb, metaVars: metaVars, bindings: &bindings)
        }
        return false
    }

    private static func resolveMeta(_ type: LilaType, metaVars: Set<String>, bindings: [String: LilaType]) -> LilaType {
        var cur = type
        while case .custom(let n) = cur, metaVars.contains(n), let next = bindings[n] {
            cur = next
        }
        return cur
    }

    // MARK: - Type Unification & Substitution

    static func unifyType(
        pattern: LilaType,
        concrete: LilaType,
        typeParamNames: Set<String>,
        bindings: inout [String: LilaType]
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
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType))
                    }
                    let subRet = substituteTypeRaw(ret, map: map, selfType: selfType)
                    return .method(annotations: annotations, isMutating: isMutating, name: name, params: subParams, returnType: subRet)
                case .operatorReq(let annotations, let op, let params, let ret):
                    let subParams = params.map {
                        LilaParam(name: $0.name, type: substituteTypeRaw($0.type, map: map, selfType: selfType))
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
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx))
            }
            let subRet = try substituteType(m.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try m.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaObjectMethod(
                annotations: m.annotations,
                visibility: m.visibility,
                isMutating: m.isMutating,
                name: m.name,
                params: subParams,
                returnType: subRet,
                body: subBody
            )
        }
        let subOps = try operators.map { op in
            let subParams = try op.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx))
            }
            let subRet = try substituteType(op.returnType, map: map, selfType: selfType, ctx: ctx)
            let subBody = try op.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            return LilaOperatorDecl(
                annotations: op.annotations,
                visibility: op.visibility,
                op: op.op,
                params: subParams,
                returnType: subRet,
                body: subBody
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
        case .importDecl:
            return stmt

        case .letDecl(let name, let type, let value):
            let subType = try type.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subVal = try substituteExpr(value, map: map, selfType: selfType, ctx: ctx)
            return .letDecl(name: name, type: subType, value: subVal)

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

        case .builtInCall(let name, let arg):
            return .builtInCall(name: name, arg: try substituteExpr(arg, map: map, selfType: selfType, ctx: ctx))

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

        case .forEachLoop(let varName, let collection, let body):
            return .forEachLoop(
                varName: varName,
                collection: try substituteExpr(collection, map: map, selfType: selfType, ctx: ctx),
                body: try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
            )

        case .breakStmt, .continueStmt:
            return stmt

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .funcDecl(let annotations, let isComptime, let name, let typeParams, let params, let ret, let body):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: selfType, ctx: ctx)
            let subParams = try params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: selfType, ctx: ctx))
            }
            let subRet = try substituteType(ret, map: innerMap, selfType: selfType, ctx: ctx)
            let subBody = try body.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
            return .funcDecl(
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: subTypeParams,
                params: subParams,
                returnType: subRet,
                body: subBody
            )

        case .matchStmt(let subject, let arms):
            let subSubject = try substituteExpr(subject, map: map, selfType: selfType, ctx: ctx)
            let subArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: arm.pattern,
                    body: try arm.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
                )
            }
            return .matchStmt(subject: subSubject, arms: subArms)

        case .structDecl(let name, let isSealed, let typeParams, let conformances, let fields, let deinitBody):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
            }
            let subFields = try fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
            }
            let subDeinit = try deinitBody.map { try $0.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) } }
            return .structDecl(
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                conformances: subConf,
                fields: subFields,
                deinitBody: subDeinit
            )

        case .unionDecl(let name, let isSealed, let typeParams, let conformances, let variants):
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
            return .unionDecl(
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                conformances: subConf,
                variants: subVariants
            )

        case .objectDecl(let annotations, let name, let isSealed, let typeParams, let conformances, let assocTypes, let fields, let initializer, let methods, let operators):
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
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: innerMap, selfType: nil, ctx: ctx))
                }
                let b = try initDef.body.map { try substituteStmt($0, map: innerMap, selfType: nil, ctx: ctx) }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: b)
            }
            let (subMethods, subOps) = try substituteMethodsAndOperators(
                methods: methods,
                operators: operators,
                map: innerMap,
                selfType: nil,
                ctx: ctx
            )
            return .objectDecl(
                annotations: annotations,
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                conformances: subConf,
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                methods: subMethods,
                operators: subOps
            )

        case .newtypeDecl(let name, let isSealed, let underlyingType, let conformances):
            let subUnderlying = try substituteType(underlyingType, map: map, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: map, selfType: nil) })
            }
            return .newtypeDecl(name: name, isSealed: isSealed, underlyingType: subUnderlying, conformances: subConf)

        case .aliasDecl(let name, let target):
            if let sub = map[target] {
                if case .constant(.function(let fname)) = sub {
                    return .aliasDecl(name: name, target: fname)
                }
                return .aliasTypeDecl(name: name, targetType: sub)
            }
            return stmt

        case .aliasTypeDecl(let name, let targetType):
            return .aliasTypeDecl(name: name, targetType: try substituteType(targetType, map: map, selfType: selfType, ctx: ctx))

        case .genericAliasDecl(let name, let typeParams, let targetType):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subTarget = try substituteType(targetType, map: innerMap, selfType: nil, ctx: ctx)
            return .genericAliasDecl(name: name, typeParams: subTypeParams, targetType: subTarget)

        case .typespecDecl(let name, let isSealed, let typeParams, let permittedTypes, let body):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subBody = body.map { substituteTypespecExprRaw($0, map: innerMap, selfType: nil) }
            return .typespecDecl(
                name: name,
                isSealed: isSealed,
                typeParams: subTypeParams,
                permittedTypes: permittedTypes,
                body: subBody
            )

        case .extendDecl(let typeParams, let targetType, let conformances, let assocTypes, let methods, let operators):
            let (subTypeParams, innerMap) = try substituteTypeParams(typeParams, map: map, selfType: nil, ctx: ctx)
            let subTarget = try substituteType(targetType, map: innerMap, selfType: nil, ctx: ctx)
            let subConf = conformances.map {
                LilaTypespecRef(name: $0.name, typeArgs: $0.typeArgs.map { substituteTypeRaw($0, map: innerMap, selfType: nil) })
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
            return .extendDecl(
                typeParams: subTypeParams,
                targetType: subTarget,
                conformances: subConf,
                associatedTypes: subAssoc,
                methods: subMethods,
                operators: subOps
            )

        case .comptimeBlock(let body):
            return .comptimeBlock(try body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) })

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
        case .intLiteral, .floatLiteral, .int16, .int32, .int64,
             .uint16, .uint32, .uint64, .float32, .float64,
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
                    LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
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
                LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            if case .constant(.function(let fname))? = map[name] {
                return .callValue(callee: .functionRef(fname), args: subArgs)
            }
            return .call(name: name, args: subArgs)

        case .genericCall(let name, let typeArgs, let args):
            let subTypeArgs = try typeArgs.map { try substituteType($0, map: map, selfType: selfType, ctx: ctx) }
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .genericCall(name: name, typeArgs: subTypeArgs, args: subArgs)

        case .memberAccess(let target, let member):
            return .memberAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                member: member
            )

        case .methodCall(let target, let method, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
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
                    LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
                }
            }
            return .qualifiedVariant(typeName: typeName, typeArgs: subTypeArgs, variant: variant, args: subArgs)

        case .constructUnion(let typeName, let variant, let args):
            let subArgs = try args.map {
                LilaCallArg(label: $0.label, expr: try substituteExpr($0.expr, map: map, selfType: selfType, ctx: ctx))
            }
            return .constructUnion(typeName: typeName, variant: variant, args: subArgs)

        case .arrayLiteral(let elems):
            return .arrayLiteral(try elems.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try substituteExpr(target, map: map, selfType: selfType, ctx: ctx),
                index: try substituteExpr(index, map: map, selfType: selfType, ctx: ctx)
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

        case .takes(let inner):
            return .takes(try substituteExpr(inner, map: map, selfType: selfType, ctx: ctx))

        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: try substituteExpr(value, map: map, selfType: selfType, ctx: ctx))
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
