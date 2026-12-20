// TypespecCapabilities.swift
//
// Type mangling, built-in operator signatures, semantic capability typespecs (`Escapable`,
// `Copyable`, `NoDeinit`, `Frozen`), compositional implication, satisfaction checks, and capability extraction.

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
        var isEscapable = false
        var isCopyable = false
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
        case .tuple(let elements):
            return "__Tuple<\(elements.map(mangleType).joined(separator: ","))>"
        case .buffer(let elem):
            return "__Buffer$\(mangleType(elem))"
        case .channelHandle(let elem):
            return "__ChannelHandle$\(mangleType(elem))"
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
            }
            return "\(kindTag)<\(mangleType(pointee))>"
        case .constant(let value):
            switch value {
            case .int(let v): return String(v)
            case .bool(let b): return b ? "true" : "false"
            case .string(let s):
                let hexDigits: [Character] = Array("0123456789abcdef")
                let hex = s.utf8.map { byte in
                    let hi = (byte >> 4) & 0xF
                    let lo = byte & 0xF
                    return String([hexDigits[Int(hi)], hexDigits[Int(lo)]])
                }.joined()
                return "str:\(s.utf8.count):\(hex)"
            case .function(let name): return "fn:\(name)"
            }
        case .associated(let base, let member):
            return "\(mangleType(base)).\(member)"
        case .function(let params, let returnType, let effects):
            let tag = mangledEffectTag(effects: effects)
            return "Fn<(\(params.map(mangleType).joined(separator: ","))),\(mangleType(returnType))\(tag)>"
        case .invocation(let returnType, let effects):
            let tag = mangledEffectTag(effects: effects)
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

    private static func mangledEffectTag(effects: LilaEffectSet) -> String {
        if effects.isPure { return "@Pure" }
        if effects.isContained { return "@Contained" }
        return "@\(effects.names.joined(separator: "+"))"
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
            case .add, .multiply, .divide, .intDivide, .intModulo, .concat,
                 .equal, .notEqual, .lessThan, .lessThanOrEqual,
                 .greaterThan, .greaterThanOrEqual, .bitAnd, .bitOr, .bitXor,
                 .shl, .shr:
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
               !LilaTypeChecker.containsChannelEndpointType(type, env: env) &&
               !LilaTypeChecker.containsSynchronizedObject(type, env: env) &&
               !LilaTypeChecker.containsNonComparableLinkType(type, env: env) {
                return ([type, type], .bool)
            }
            return nil
        case .not, .bitNot:
            return nil
        }
    }

    static func isConcreteType(_ type: LilaType, ctx: CheckContext) -> Bool {
        if case .selfType = type { return false }
        if case .custom(let name) = type {
            return ctx.callable.activeTypeParams[name] == nil
        }
        return !type.anyChild { !isConcreteType($0, ctx: ctx) }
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
        case .tuple: return nil
        case .buffer: return nil
        case .channelHandle: return nil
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

    // MARK: - Built-In Semantic Typespecs (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`)

    private static let elementwiseContainerGenericNames: Set<String> = [
        LilaStdlibNames.array,
        LilaStdlibNames.fixedArray,
        "Optional",
        "Result",
        LilaStdlibNames.range,
        LilaStdlibNames.closedRange,
    ]

    /// Non-constant element arguments of a generic container whose elements are checked
    /// individually for capability typespecs, or `nil` if `type` is not such a container.
    /// `Void` in `Result<Void, E>` acts as `Escapable & Copyable & NoDeinit & Frozen`.
    private static func elementwiseContainerArgs(of type: LilaType) -> [LilaType]? {
        guard case .generic(let baseName, let args) = type,
              elementwiseContainerGenericNames.contains(baseName) else {
            return nil
        }
        return args.enumerated().compactMap { idx, arg in
            if case .constant = arg { return nil }
            if baseName == "Result", idx == 0, arg == .void { return nil }
            return arg
        }
    }

    private static func nonConstantGenericArgs(of type: LilaType) -> [LilaType] {
        guard case .generic(_, let args) = type else { return [] }
        return args.filter { if case .constant = $0 { return false }; return true }
    }

    private static func activeTypeParamSatisfiesCapability(
        _ current: LilaType,
        activeTypeParams: [String: LilaTypespecExpr?],
        capabilityName: String,
        source: NominalLookupSource,
        localTypeParams: Set<String>
    ) -> Bool {
        guard case .custom(let name) = current,
              let paramBoundOpt = activeTypeParams[name] else {
            return false
        }
        let isLocalParam = localTypeParams.contains(name)
        if capabilityName == "Escapable" {
            if !isLocalParam { return true }
            guard let paramBound = paramBoundOpt, case .env(let env) = source else { return false }
            return constraintImplies(paramBound, .named(name: "Escapable", typeArgs: []), env: env)
        }
        if capabilityName == "Frozen" && isLocalParam {
            return false
        }
        guard let paramBound = paramBoundOpt, case .env(let env) = source else { return false }
        let effectiveBound: LilaTypespecExpr = isLocalParam
            ? paramBound
            : .intersection(paramBound, .named(name: "Escapable", typeArgs: []))
        return constraintImplies(effectiveBound, .named(name: capabilityName, typeArgs: []), env: env)
    }

    static func satisfiesEscapable(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        !containsLocalType(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func satisfiesEscapable(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        !containsLocalType(type, source: source, activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func satisfiesNoDeinit(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        satisfiesNoDeinit(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func satisfiesNoDeinit(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        let childPolicy = CompositeChildPolicy.noBoundary
        var walker = NominalCycleWalker(source: source, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .constant, .reflectDescriptor, .channelHandle:
                return .skip
            case .invocation, .threadHandle, .inferred, .associated, .selfType:
                return .stop(false)
            case .localComposite(let inner):
                return .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
            case .function:
                // Plain copyable closures/functions satisfy NoDeinit in v1.
                return .skip
            case .buffer:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            case .pointer(let kind, let inner):
                switch kind {
                case .sync, .local:
                    return .skip
                case .single:
                    return .descend([inner])
                case .multiple(isMutable: false), .multiple(isMutable: true):
                    if case .function = inner { return .stop(false) }
                    return .skip
                }
            case .custom, .generic:
                if let containerArgs = elementwiseContainerArgs(of: current) {
                    return .descend(containerArgs)
                }
                switch info {
                case .activeTypeParam:
                    let satisfied = activeTypeParamSatisfiesCapability(
                        current,
                        activeTypeParams: activeTypeParams,
                        capabilityName: "NoDeinit",
                        source: source,
                        localTypeParams: localTypeParams
                    )
                    return satisfied ? .skip : .stop(false)
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(let immediateUnderlying, _):
                    return .descend([immediateUnderlying])
                case .nominal(let flags, let fieldTypes):
                    if flags.kind == .object && flags.isSynchronized { return .skip }
                    if flags.hasDeinit { return .stop(false) }
                    // Descend stored fields only (not type args) so non-owning views like
                    // Slice<WorkItem>/MutSlice<WorkItem>/SliceIter<WorkItem> never recurse into T.
                    return .descend(fieldTypes)
                case .none:
                    let nonConstArgs = nonConstantGenericArgs(of: current)
                    return nonConstArgs.isEmpty ? .skip : .descend(nonConstArgs)
                }
            }
        } ?? true
    }

    static func satisfiesCopyable(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        satisfiesCopyable(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func satisfiesCopyable(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        let childPolicy = CompositeChildPolicy.noBoundary
        var walker = NominalCycleWalker(source: source, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .constant, .reflectDescriptor:
                return .skip
            case .invocation, .threadHandle, .channelHandle, .inferred, .associated, .selfType:
                return .stop(false)
            case .localComposite(let inner):
                return .descend([inner])
            case .tuple(let elements):
                return .descend(elements)
            case .function:
                return .skip
            case .buffer:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            case .pointer(let kind, _):
                switch kind {
                case .single, .local(isMutable: true):
                    return .stop(false)
                case .local(isMutable: false), .multiple, .sync:
                    return .skip
                }
            case .custom, .generic:
                if let containerArgs = elementwiseContainerArgs(of: current) {
                    return .descend(containerArgs)
                }
                switch info {
                case .activeTypeParam:
                    let satisfied = activeTypeParamSatisfiesCapability(
                        current,
                        activeTypeParams: activeTypeParams,
                        capabilityName: "Copyable",
                        source: source,
                        localTypeParams: localTypeParams
                    )
                    return satisfied ? .skip : .stop(false)
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(let immediateUnderlying, _):
                    return .descend([immediateUnderlying])
                case .nominal(let flags, let fieldTypes):
                    if flags.isSynchronized || flags.isIsolated || flags.hasDeinit {
                        return .stop(false)
                    }
                    return .descend(fieldTypes)
                case .none:
                    let nonConstArgs = nonConstantGenericArgs(of: current)
                    return nonConstArgs.isEmpty ? .stop(false) : .descend(nonConstArgs)
                }
            }
        } ?? true
    }

    static func isFrozenType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        isFrozenType(type, source: .env(env), activeTypeParams: activeTypeParams, localTypeParams: localTypeParams)
    }

    static func isFrozenType(
        _ type: LilaType,
        source: NominalLookupSource,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> Bool {
        let childPolicy = CompositeChildPolicy.noBoundary
        var walker = NominalCycleWalker(source: source, activeTypeParams: activeTypeParams)
        return walker.search(type) { current, info in
            switch current {
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .constant:
                return .skip
            case .void, .invocation, .threadHandle, .channelHandle, .reflectDescriptor, .localComposite, .inferred, .associated, .selfType:
                return .stop(false)
            case .function(_, _, let effects):
                guard !effects.hasAmbientEffects else { return .stop(false) }
                return .skip
            case .tuple(let elements):
                return .descend(elements)
            case .pointer(let kind, let inner):
                switch kind {
                case .multiple(isMutable: false):
                    if case .function = inner { return .stop(false) }
                    return .descend([inner])
                case .single, .multiple(isMutable: true), .sync, .local:
                    return .stop(false)
                }
            case .buffer:
                return .descend(compositeChildren(of: current, policy: childPolicy))
            case .custom, .generic:
                if let containerArgs = elementwiseContainerArgs(of: current) {
                    return .descend(containerArgs)
                }
                switch info {
                case .activeTypeParam:
                    let satisfied = activeTypeParamSatisfiesCapability(
                        current,
                        activeTypeParams: activeTypeParams,
                        capabilityName: "Frozen",
                        source: source,
                        localTypeParams: localTypeParams
                    )
                    return satisfied ? .skip : .stop(false)
                case .alias(let aliasT):
                    return .descend([aliasT])
                case .newtype(let immediateUnderlying, _):
                    return .descend([immediateUnderlying])
                case .nominal(let flags, let fieldTypes):
                    if flags.isLocal || flags.isSynchronized || flags.isIsolated || flags.hasDeinit {
                        return .stop(false)
                    }
                    return .descend(fieldTypes)
                case .none:
                    return .stop(false)
                }
            }
        } ?? true
    }

    // MARK: - Typespec Expression Structural Helpers

    private static func isPurelyCompositional(_ expr: LilaTypespecExpr) -> Bool {
        switch expr {
        case .behavioral:
            return false
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            return isPurelyCompositional(lhs) && isPurelyCompositional(rhs)
        case .named:
            return true
        }
    }

    /// Built-in numeric/capability hierarchy edges checked before a named typespec's own body
    /// (e.g. `SignedInt` -> `Integer`, `FloatingPoint` -> `Number`, `Number` -> `Equatable`/`Frozen`,
    /// `Frozen` -> `Escapable`/`Copyable`/`NoDeinit`, `Copyable` -> `NoDeinit`).
    private static func builtInImpliedTypespecNames(for name: String) -> [String] {
        switch name {
        case "SignedInt", "UnsignedInt":
            return ["Integer"]
        case "Integer", "FloatingPoint":
            return ["Number"]
        case "Number":
            return ["Equatable", "Comparable", "Hashable", "Frozen"]
        case "Frozen":
            return ["Escapable", "Copyable", "NoDeinit"]
        case "Copyable":
            return ["NoDeinit"]
        default:
            return []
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

            for impliedName in builtInImpliedTypespecNames(for: haveName) {
                let impliedExpr = LilaTypespecExpr.named(name: impliedName, typeArgs: [])
                if constraintImplies(impliedExpr, need, env: env, visited: nextVisited) {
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
        if case .custom(let name) = type, let paramBoundOpt = ctx.callable.activeTypeParams[name] {
            if !ctx.callable.localTypeParams.contains(name) {
                let escapable = LilaTypespecExpr.named(name: "Escapable", typeArgs: [])
                let effectiveBound = paramBoundOpt.map { LilaTypespecExpr.intersection($0, escapable) } ?? escapable
                return constraintImplies(effectiveBound, constraint, env: ctx.program.env)
            }
            guard let paramBound = paramBoundOpt else { return false }
            return constraintImplies(paramBound, constraint, env: ctx.program.env)
        }
        if case .associated(let base, let member) = type {
            let escapable = LilaTypespecExpr.named(name: "Escapable", typeArgs: [])
            if constraintImplies(escapable, constraint, env: ctx.program.env) {
                return true
            }
            let assocCaps = capabilities(for: type, ctx: ctx)
            if assocCaps.isInteger && constraintImplies(.named(name: "Integer", typeArgs: []), constraint, env: ctx.program.env) {
                return true
            }
            if assocCaps.isNumeric && constraintImplies(.named(name: "Number", typeArgs: []), constraint, env: ctx.program.env) {
                return true
            }
            let baseCaps = capabilities(for: base, ctx: ctx)
            if let boundOpt = baseCaps.associatedTypes[member], let bound = boundOpt {
                return constraintImplies(.intersection(bound, escapable), constraint, env: ctx.program.env)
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
                if let def = ctx.program.env.lookupTypespec(specName), let body = def.body,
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
        case "Escapable" where satisfiesEscapable(
            type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ):
            results.append([])
        case "Copyable" where satisfiesCopyable(
            type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ):
            results.append([])
        case "NoDeinit" where satisfiesNoDeinit(
            type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ):
            results.append([])
        case "Frozen" where isFrozenType(
            type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ):
            results.append([])
        default:
            break
        }

        if case .pointer(.sync(let isMutable), let inner) = type,
           !LilaType.builtInTypespecNames.contains(typespecName) {
            if !isMutable && typespecHasMutatingRequirement(typespecName, ctx: ctx) {
                return []
            }
            return findConformanceTypeArgs(of: inner, to: typespecName, ctx: ctx)
        }

        results.append(contentsOf: conformanceTypeArgs(
            from: directConformances(of: type, ctx: ctx),
            to: typespecName,
            selfType: type,
            ctx: ctx
        ))
        return results
    }

    private static func typespecHasMutatingRequirement(
        _ name: String,
        ctx: CheckContext
    ) -> Bool {
        var visited = Set<String>()
        return typespecHasMutatingRequirement(name, ctx: ctx, visited: &visited)
    }

    private static func typespecHasMutatingRequirement(
        _ name: String,
        ctx: CheckContext,
        visited: inout Set<String>
    ) -> Bool {
        guard visited.insert(name).inserted,
              let def = ctx.program.env.lookupTypespec(name),
              let body = def.body else {
            return false
        }
        return typespecExprHasMutatingRequirement(body, ctx: ctx, visited: &visited)
    }

    private static func typespecExprHasMutatingRequirement(
        _ expr: LilaTypespecExpr,
        ctx: CheckContext,
        visited: inout Set<String>
    ) -> Bool {
        switch expr {
        case .named(let subName, _):
            return typespecHasMutatingRequirement(subName, ctx: ctx, visited: &visited)
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(_, let isMutating, _, _, _) where isMutating:
                    return true
                case .field(let isMutable, _, _) where isMutable:
                    return true
                case .method, .field, .associatedType, .operatorReq:
                    continue
                }
            }
            return false
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            return typespecExprHasMutatingRequirement(lhs, ctx: ctx, visited: &visited)
                || typespecExprHasMutatingRequirement(rhs, ctx: ctx, visited: &visited)
        }
    }

    private static func directConformances(
        of type: LilaType,
        ctx: CheckContext
    ) -> [LilaTypespecRef] {
        if case .custom(let name) = type {
            if let nt = ctx.program.env.lookupNewtype(name) {
                return nt.conformances
            }
            if let st = ctx.program.env.lookupStruct(name) {
                return st.conformances
            }
            if let obj = ctx.program.env.lookupObject(name) {
                return obj.conformances
            }
            if let u = ctx.program.env.lookupUnion(name) {
                return u.conformances
            }
            return []
        }
        if case .generic(let name, let args) = type {
            if let st = ctx.program.env.lookupStruct(name) {
                return substitutedConformances(
                    st.conformances,
                    typeParams: st.typeParams,
                    args: args,
                    selfType: type
                )
            }
            if let obj = ctx.program.env.lookupObject(name) {
                return substitutedConformances(
                    obj.conformances,
                    typeParams: obj.typeParams,
                    args: args,
                    selfType: type
                )
            }
            if let u = ctx.program.env.lookupUnion(name) {
                return substitutedConformances(
                    u.conformances,
                    typeParams: u.typeParams,
                    args: args,
                    selfType: type
                )
            }
        }
        return []
    }

    private static func substitutedConformances(
        _ conformances: [LilaTypespecRef],
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType
    ) -> [LilaTypespecRef] {
        let subMap = typeParamSubstitutionMap(typeParams, args: args)
        return conformances.map { conf in
            let subArgs = conf.typeArgs.map {
                substituteTypeRaw($0, map: subMap, selfType: selfType)
            }
            return LilaTypespecRef(name: conf.name, typeArgs: subArgs)
        }
    }

    /// Collects direct matches and transitive matches via expanded `&` intersections.
    private static func conformanceTypeArgs(
        from conformances: [LilaTypespecRef],
        to typespecName: String,
        selfType: LilaType,
        ctx: CheckContext
    ) -> [[LilaType]] {
        var results: [[LilaType]] = []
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
                if let def = ctx.program.env.lookupTypespec(name), let body = def.body {
                    let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
                    let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: selfType)
                    collectFromExpr(subBody)
                }
            case .intersection(let l, let r):
                collectFromExpr(l)
                collectFromExpr(r)
            case .union, .behavioral:
                break
            }
        }
        for conf in conformances {
            collectFromExpr(.named(name: conf.name, typeArgs: conf.typeArgs))
        }
        return results
    }

    // MARK: - Capability Extraction (for Generic Bodies)

    private static func rootTypeParamName(of type: LilaType) -> String? {
        if case .custom(let n) = type { return n }
        if case .associated(let base, _) = type { return rootTypeParamName(of: base) }
        return nil
    }

    static func capabilities(for type: LilaType, ctx: CheckContext) -> TypeCapabilities {
        guard let rootName = rootTypeParamName(of: type),
              let rootBound = ctx.callable.activeTypeParams[rootName] else {
            return TypeCapabilities()
        }
        let isLocalRoot = ctx.callable.localTypeParams.contains(rootName)
        let cacheKey = CapabilitiesCache.Key(type: type, bound: rootBound, isLocalRoot: isLocalRoot)
        if let cached = ctx.program.capabilitiesCache.get(cacheKey) {
            return cached
        }
        var result: TypeCapabilities
        if case .associated(let base, let member) = type {
            let baseCaps = capabilities(for: base, ctx: ctx)
            if let boundOpt = baseCaps.associatedTypes[member], let bound = boundOpt {
                result = capabilities(forConstraint: bound, selfType: type, ctx: ctx)
            } else {
                result = TypeCapabilities()
            }
            result.isEscapable = true
        } else if let bound = rootBound {
            result = capabilities(forConstraint: bound, selfType: type, ctx: ctx)
            if !isLocalRoot { result.isEscapable = true }
        } else {
            result = TypeCapabilities()
            if !isLocalRoot { result.isEscapable = true }
        }
        ctx.program.capabilitiesCache.set(result, for: cacheKey)
        return result
    }

    private static func capabilities(
        forConstraint expr: LilaTypespecExpr,
        selfType: LilaType,
        ctx: CheckContext,
        visited: Set<String> = []
    ) -> TypeCapabilities {
        switch expr {
        case .named(let name, let args):
            if name == "Escapable" {
                var caps = TypeCapabilities()
                caps.isEscapable = true
                return caps
            }
            if name == "Copyable" {
                var caps = TypeCapabilities()
                caps.isCopyable = true
                caps.isNoDeinit = true
                return caps
            }
            if name == "NoDeinit" {
                var caps = TypeCapabilities()
                caps.isNoDeinit = true
                return caps
            }
            if name == "Frozen" {
                var caps = TypeCapabilities()
                caps.isEscapable = true
                caps.isCopyable = true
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
            guard let def = ctx.program.env.lookupTypespec(name), let body = def.body else {
                return TypeCapabilities()
            }
            var nextVisited = visited
            nextVisited.insert(key)
            let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
            let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: selfType)
            return capabilities(forConstraint: subBody, selfType: selfType, ctx: ctx, visited: nextVisited)

        case .behavioral(let members):
            return behavioralCapabilities(from: members, selfType: selfType)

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

    private static func behavioralCapabilities(
        from members: [LilaTypespecMember],
        selfType: LilaType
    ) -> TypeCapabilities {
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
        caps.isEscapable = true
        caps.isCopyable = true
        caps.isNoDeinit = true
        caps.isFrozen = true
        let pureAnn = LilaAnnotations(sideEffects: .pure)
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

    /// Intersection (`&`): capabilities are combined from both branches.
    private static func joinCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
        var res = a
        res.isSignedInteger = a.isSignedInteger || b.isSignedInteger
        res.isUnsignedInteger = a.isUnsignedInteger || b.isUnsignedInteger
        res.isInteger = a.isInteger || b.isInteger
        res.isFloat = a.isFloat || b.isFloat
        res.isNumeric = a.isNumeric || b.isNumeric
        res.isString = a.isString || b.isString
        res.isBool = a.isBool || b.isBool
        res.isEscapable = a.isEscapable || b.isEscapable
        res.isCopyable = a.isCopyable || b.isCopyable
        res.isNoDeinit = a.isNoDeinit || b.isNoDeinit
        res.isFrozen = a.isFrozen || b.isFrozen
        for (name, methods) in b.methods {
            var mergedList = res.methods[name] ?? []
            for incoming in methods {
                if let idx = mergedList.firstIndex(where: { existing in
                    existing.params.map(\.type) == incoming.params.map(\.type) &&
                    existing.returnType == incoming.returnType
                }) {
                    let existing = mergedList[idx]
                    mergedList[idx] = LilaObjectMethod(
                        annotations: intersectRequirementAnnotations(existing.annotations, incoming.annotations),
                        visibility: existing.visibility,
                        isMutating: existing.isMutating && incoming.isMutating,
                        name: existing.name,
                        params: existing.params,
                        returnType: existing.returnType,
                        body: existing.body
                    )
                } else {
                    mergedList.append(incoming)
                }
            }
            res.methods[name] = mergedList
        }
        res.fields = mergeCapabilityFields(a.fields, b.fields, policy: .join)
        for (key, sigs) in b.operators {
            var mergedList = res.operators[key] ?? []
            for incoming in sigs {
                if let idx = mergedList.firstIndex(where: { existing in
                    existing.params == incoming.params && existing.returnType == incoming.returnType
                }) {
                    let existing = mergedList[idx]
                    mergedList[idx] = (
                        params: existing.params,
                        returnType: existing.returnType,
                        annotations: intersectRequirementAnnotations(existing.annotations, incoming.annotations)
                    )
                } else {
                    mergedList.append(incoming)
                }
            }
            res.operators[key] = mergedList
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

    /// Union (`|`): only capabilities guaranteed by both branches are kept.
    private static func meetCapabilities(_ a: TypeCapabilities, _ b: TypeCapabilities) -> TypeCapabilities {
        var res = TypeCapabilities()
        res.isSignedInteger = a.isSignedInteger && b.isSignedInteger
        res.isUnsignedInteger = a.isUnsignedInteger && b.isUnsignedInteger
        res.isInteger = a.isInteger && b.isInteger
        res.isFloat = a.isFloat && b.isFloat
        res.isNumeric = a.isNumeric && b.isNumeric
        res.isString = a.isString && b.isString
        res.isBool = a.isBool && b.isBool
        res.isEscapable = a.isEscapable && b.isEscapable
        res.isCopyable = a.isCopyable && b.isCopyable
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
                        common.append(LilaObjectMethod(
                            annotations: unionRequirementAnnotations(am.annotations, bm.annotations),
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
        res.fields = mergeCapabilityFields(a.fields, b.fields, policy: .meet)
        for (key, aSigs) in a.operators {
            if let bSigs = b.operators[key] {
                var common: [(params: [LilaType], returnType: LilaType, annotations: LilaAnnotations)] = []
                for aSig in aSigs {
                    if let bSig = bSigs.first(where: { $0.params == aSig.params && $0.returnType == aSig.returnType }) {
                        common.append((
                            params: aSig.params,
                            returnType: aSig.returnType,
                            annotations: unionRequirementAnnotations(aSig.annotations, bSig.annotations)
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

    private enum CapabilityFieldMergePolicy {
        case join
        case meet
    }

    /// Shared structural-field merge. `join` keeps fields from either branch, drops
    /// same-name type conflicts deterministically (order-independent), and ORs mutability;
    /// `meet` keeps only fields guaranteed by both branches with matching types and ANDs mutability.
    private static func mergeCapabilityFields(
        _ a: [String: (isMutable: Bool, type: LilaType)],
        _ b: [String: (isMutable: Bool, type: LilaType)],
        policy: CapabilityFieldMergePolicy
    ) -> [String: (isMutable: Bool, type: LilaType)] {
        switch policy {
        case .join:
            var result = a
            for (name, field) in b {
                if let existing = result[name] {
                    if existing.type == field.type {
                        result[name] = (existing.isMutable || field.isMutable, existing.type)
                    } else {
                        result.removeValue(forKey: name)
                    }
                } else {
                    result[name] = field
                }
            }
            return result
        case .meet:
            var result: [String: (isMutable: Bool, type: LilaType)] = [:]
            for (name, aField) in a {
                if let bField = b[name], aField.type == bField.type {
                    result[name] = (aField.isMutable && bField.isMutable, aField.type)
                }
            }
            return result
        }
    }

    private static func intersectRequirementAnnotations(
        _ lhs: LilaAnnotations,
        _ rhs: LilaAnnotations
    ) -> LilaAnnotations {
        let lifetime = lhs.lifetime ?? rhs.lifetime
        switch (lhs.typespecEffectConstraint, rhs.typespecEffectConstraint) {
        case (nil, nil):
            return LilaAnnotations(lifetime: lifetime)
        case (let c?, nil), (nil, let c?):
            return LilaAnnotations(
                sideEffects: c.effects,
                lifetime: lifetime
            )
        case (let a?, let b?):
            let merged = a.intersecting(b)
            return LilaAnnotations(
                sideEffects: merged.effects,
                lifetime: lifetime
            )
        }
    }

    private static func unionRequirementAnnotations(
        _ lhs: LilaAnnotations,
        _ rhs: LilaAnnotations
    ) -> LilaAnnotations {
        let lifetime = lhs.lifetime == rhs.lifetime ? lhs.lifetime : nil
        guard let a = lhs.typespecEffectConstraint, let b = rhs.typespecEffectConstraint else {
            return LilaAnnotations(lifetime: lifetime)
        }
        let merged = a.unioning(b)
        return LilaAnnotations(
            sideEffects: merged.effects,
            lifetime: lifetime
        )
    }

}
