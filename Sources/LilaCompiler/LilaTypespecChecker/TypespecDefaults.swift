// TypespecDefaults.swift
//
// Effective default-member resolution for behavioral typespecs: refinement
// overlay, shared-ancestor deduplication, sibling conflicts, and the concrete
// type restrictions that decide whether an inherited default may be used.

import Foundation

struct ResolvedTypespecDefault: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case method(isMutating: Bool, isConsuming: Bool)
        case operatorReq(LilaOperatorSymbol, arity: Int)
        case staticMethod
    }

    let helperName: String
    let originTypespec: String
    let helperTypeArgs: [LilaType]
    let kind: Kind
    let memberName: String
    let annotations: LilaAnnotations
    let methodTypeParams: [LilaTypeParam]
    let params: [LilaParam]
    let returnType: LilaType

    var isMutating: Bool {
        if case .method(let m, _) = kind { return m }
        return false
    }

    var isConsuming: Bool {
        if case .method(_, let c) = kind { return c }
        return false
    }
}

enum TypespecDefaultKey: Hashable {
    case method(String)
    case operatorReq(OperatorKey)
    case staticMethod(String)

    var displayName: String {
        switch self {
        case .method(let name), .staticMethod(let name):
            return name
        case .operatorReq(let key):
            return "operator \(key.op.rawValue)"
        }
    }
}

enum TypespecDefaultValue {
    case one(ResolvedTypespecDefault)
    case conflict([ResolvedTypespecDefault])

    var members: [ResolvedTypespecDefault] {
        switch self {
        case .one(let d): return [d]
        case .conflict(let ds): return ds
        }
    }
}

struct TypespecDefaultSet {
    var values: [TypespecDefaultKey: TypespecDefaultValue] = [:]

    subscript(_ key: TypespecDefaultKey) -> TypespecDefaultValue? {
        get { values[key] }
        set { values[key] = newValue }
    }

    mutating func insert(_ key: TypespecDefaultKey, _ value: ResolvedTypespecDefault) {
        guard let existing = values[key] else {
            values[key] = .one(value)
            return
        }
        let old = existing.members
        if old.contains(where: { $0.helperName == value.helperName }) { return }
        values[key] = .conflict(old + [value])
    }

    mutating func merge(_ other: TypespecDefaultSet) {
        for (key, value) in other.values {
            for entry in value.members {
                insert(key, entry)
            }
        }
    }

    mutating func overlay(_ direct: TypespecDefaultSet) {
        for (key, value) in direct.values {
            values[key] = value
        }
    }

    /// Type-form unions expose a default only when every branch agrees on the
    /// same default body.
    static func unionMeet(_ lhs: TypespecDefaultSet, _ rhs: TypespecDefaultSet) -> TypespecDefaultSet {
        var result = TypespecDefaultSet()
        for (key, lv) in lhs.values {
            guard let rv = rhs.values[key] else { continue }
            let lh = lv.members, rh = rv.members
            let shared = lh.filter { l in rh.contains(where: { $0.helperName == l.helperName }) }
            if shared.count == lh.count && shared.count == rh.count {
                result.values[key] = lh.count == 1 ? .one(shared[0]) : .conflict(shared)
            }
        }
        return result
    }
}

extension LilaTypeChecker {
    // MARK: - Public Queries

    static func inheritedDefaultInstanceMethod(
        named name: String,
        on type: LilaType,
        ctx: CheckContext
    ) throws -> ResolvedTypespecDefault? {
        guard !typeHasExplicitInstanceMethod(name, type: type, ctx: ctx) else { return nil }
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        guard let value = defaults[TypespecDefaultKey.method(name)] else { return nil }
        let chosen = try chooseDefault(value, member: "method '\(name)'", type: type)
        try validateDefaultRestrictions(chosen, kind: .instanceMethod, on: type, ctx: ctx)
        return chosen
    }

    static func inheritedDefaultOperator(
        op: LilaOperatorSymbol,
        arity: Int,
        on type: LilaType,
        ctx: CheckContext
    ) throws -> ResolvedTypespecDefault? {
        guard !typeHasExplicitOperator(op, arity: arity, type: type, ctx: ctx) else { return nil }
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        guard let value = defaults[TypespecDefaultKey.operatorReq(OperatorKey(op: op, arity: arity))] else {
            return nil
        }
        let chosen = try chooseDefault(value, member: "operator '\(op.rawValue)'", type: type)
        try validateDefaultRestrictions(chosen, kind: .operatorReq, on: type, ctx: ctx)
        return chosen
    }

    static func inheritedDefaultStaticMethod(
        named name: String,
        on type: LilaType,
        ctx: CheckContext
    ) throws -> ResolvedTypespecDefault? {
        guard !typeHasExplicitStaticMethod(name, type: type, ctx: ctx) else { return nil }
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        guard let value = defaults[TypespecDefaultKey.staticMethod(name)] else { return nil }
        let chosen = try chooseDefault(value, member: "static function '\(name)'", type: type)
        try validateDefaultRestrictions(chosen, kind: .staticMethod, on: type, ctx: ctx)
        return chosen
    }

    static func inheritedInstanceMethodDefaultsForSynchronization(
        on type: LilaType,
        ctx: CheckContext
    ) throws -> [ResolvedTypespecDefault] {
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        var result: [ResolvedTypespecDefault] = []
        for (key, value) in defaults.values.sorted(by: { $0.key.displayName < $1.key.displayName }) {
            guard case .method = key else { continue }
            if isExplicitlyImplemented(key, on: type, ctx: ctx) { continue }
            let chosen = try chooseDefault(value, member: key.displayName, type: type)
            try validateDefaultRestrictions(chosen, kind: .instanceMethod, on: type, ctx: ctx)
            result.append(chosen)
        }
        return result
    }

    static func hasInheritedDefault(
        for key: TypespecDefaultKey,
        on type: LilaType,
        ctx: CheckContext
    ) throws -> Bool {
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        return defaults.values[key] != nil
    }

    /// Validates all inherited defaults for a concrete conforming type,
    /// including conflicts that may never be reached by a call site.
    static func validateAllInheritedDefaults(
        for type: LilaType,
        ctx: CheckContext
    ) throws {
        let defaults = try effectiveTypespecDefaults(for: type, ctx: ctx)
        for (key, value) in defaults.values.sorted(by: { $0.key.displayName < $1.key.displayName }) {
            if isExplicitlyImplemented(key, on: type, ctx: ctx) { continue }
            switch key {
            case .method:
                let chosen = try chooseDefault(value, member: key.displayName, type: type)
                try validateDefaultRestrictions(chosen, kind: .instanceMethod, on: type, ctx: ctx)
            case .operatorReq:
                let chosen = try chooseDefault(value, member: key.displayName, type: type)
                try validateDefaultRestrictions(chosen, kind: .operatorReq, on: type, ctx: ctx)
            case .staticMethod:
                let chosen = try chooseDefault(value, member: key.displayName, type: type)
                try validateDefaultRestrictions(chosen, kind: .staticMethod, on: type, ctx: ctx)
            }
        }
    }

    // MARK: - Restrictions

    private enum DefaultRestrictionKind {
        case instanceMethod
        case operatorReq
        case staticMethod
    }

    private enum DeclarationKind {
        case object, synchronizedObject, isolatedObject, union, structType, newtype
    }

    private static func validateDefaultRestrictions(
        _ def: ResolvedTypespecDefault,
        kind: DefaultRestrictionKind,
        on type: LilaType,
        ctx: CheckContext
    ) throws {
        guard let declKind = declarationKind(for: type, env: ctx.program.env) else { return }
        let typeDisplay = type.descriptionName

        switch declKind {
        case .union:
            if kind == .instanceMethod, def.isMutating {
                throw LilaCompileError.conformanceViolation(type: typeDisplay, typespec: def.originTypespec, reason: "union cannot inherit default mutating \(defaultDisplayName(def)); provide an explicit non-mutating override"
                )
            }
            return
        case .newtype:
            if def.annotations.lifetime != nil && kind == .instanceMethod {
                // Newtypes have no stored instance view; only field-free defaults are usable.
            }
            if def.isMutating {
                throw LilaCompileError.conformanceViolation(type: typeDisplay, typespec: def.originTypespec, reason: "newtype cannot inherit default mutating \(defaultDisplayName(def))"
                )
            }
            if let raw = ctx.program.env.lookupFunctionByCanonical(def.helperName)?.rawBody,
               defaultBodyAccessesInstanceField(raw) {
                throw LilaCompileError.conformanceViolation(
                    type: typeDisplay,
                    typespec: def.originTypespec,
                    reason: "newtype cannot inherit default \(defaultDisplayName(def)) because its body accesses instance fields"
                )
            }
            return
        case .synchronizedObject:
            if kind == .operatorReq {
                throw LilaCompileError.conformanceViolation(type: typeDisplay, typespec: def.originTypespec, reason: "synchronized object cannot inherit default \(defaultDisplayName(def))"
                )
            }
            if kind == .instanceMethod {
                if def.isConsuming {
                    throw LilaCompileError.conformanceViolation(
                        type: typeDisplay,
                        typespec: def.originTypespec,
                        reason: "synchronized object cannot inherit default consuming \(defaultDisplayName(def))"
                    )
                }
                if def.annotations.lifetime != nil {
                    throw LilaCompileError.conformanceViolation(
                        type: typeDisplay,
                        typespec: def.originTypespec,
                        reason: "synchronized object cannot inherit default \(defaultDisplayName(def)) with @lifetime"
                    )
                }
                if !isEscapableType(def.returnType, env: ctx.program.env) {
                    throw LilaCompileError.conformanceViolation(
                        type: typeDisplay,
                        typespec: def.originTypespec,
                        reason: "synchronized object cannot inherit default \(defaultDisplayName(def)) returning non-Escapable type '\(def.returnType.descriptionName)'"
                    )
                }
                if let constraint = def.annotations.typespecEffectConstraint {
                    let ceiling = LilaEffectSet.forbidding(LilaEffectSet.synchronizedObjectForbidden)
                    if !constraint.effects.isSubset(of: ceiling) {
                        throw LilaCompileError.conformanceViolation(
                            type: typeDisplay,
                            typespec: def.originTypespec,
                            reason: "synchronized object cannot inherit default \(defaultDisplayName(def)) with forbidden effects '\(constraint.effects.description)'"
                        )
                    }
                }
            }
            return
        case .object, .isolatedObject, .structType:
            return
        }
    }

    private static func isEscapableType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        if type.isBuiltInValueType || type == .void { return true }
        if case .localComposite = type { return false }
        switch type {
        case .pointer(.local, _), .pointer(.single, _): return false
        default: break
        }
        return true
    }

    private static func defaultDisplayName(_ def: ResolvedTypespecDefault) -> String {
        switch def.kind {
        case .method: return "method '\(def.memberName)'"
        case .operatorReq(let op, _): return "operator '\(op.rawValue)'"
        case .staticMethod: return "static function '\(def.memberName)'"
        }
    }

    private static func chooseDefault(
        _ value: TypespecDefaultValue,
        member: String,
        type: LilaType
    ) throws -> ResolvedTypespecDefault {
        switch value {
        case .one(let def):
            return def
        case .conflict(let defs):
            let origins = defs.map(\.originTypespec).sorted().joined(separator: ", ")
            throw LilaCompileError.conflictingConformance(
                type: type.descriptionName,
                typespec: origins,
                reason: "conflicting default implementations for \(member); provide an explicit override or resolve the conflict in a refining typespec"
            )
        }
    }

    // MARK: - Effective Default Collection

    private static func effectiveTypespecDefaults(
        for type: LilaType,
        ctx: CheckContext
    ) throws -> TypespecDefaultSet {
        guard let conformances = conformancesForType(type, env: ctx.program.env) else {
            return TypespecDefaultSet()
        }
        let conformanceMap = conformanceTypeParamMap(for: type, env: ctx.program.env)
        var result = TypespecDefaultSet()
        for ref in conformances {
            var args = ref.typeArgs.map {
                LilaTypeChecker.substituteTypeRaw($0, map: conformanceMap, selfType: nil)
            }
            if case .generic(let base, let concreteArgs) = type, ref.name == base, args.count == concreteArgs.count {
                args = concreteArgs
            }
            let set = try defaultsOfNamedTypespec(
                name: ref.name,
                typeArgs: args,
                selfType: type,
                ctx: ctx,
                visited: []
            )
            result.merge(set)
        }
        return result
    }

    private static func defaultsOfNamedTypespec(
        name: String,
        typeArgs: [LilaType],
        selfType: LilaType,
        ctx: CheckContext,
        visited: Set<String>
    ) throws -> TypespecDefaultSet {
        guard let def = ctx.program.env.lookupTypespec(name), let rawBody = def.body else {
            return TypespecDefaultSet()
        }
        let visitKey = "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ","))>"
        if visited.contains(visitKey) { return TypespecDefaultSet() }
        var nextVisited = visited
        nextVisited.insert(visitKey)
        var map: [String: LilaType] = [:]
        for (i, tp) in def.typeParams.enumerated() where i < typeArgs.count {
            map[tp.name] = typeArgs[i]
        }
        let body = LilaTypeChecker.substituteTypespecExprRaw(rawBody, map: map, selfType: selfType)
        return try defaultsOfNominalBody(
            body,
            originTypespec: name,
            typeArgs: typeArgs,
            selfType: selfType,
            ctx: ctx,
            visited: nextVisited
        )
    }

    private static func defaultsOfNominalBody(
        _ body: LilaTypespecExpr,
        originTypespec: String,
        typeArgs: [LilaType],
        selfType: LilaType,
        ctx: CheckContext,
        visited: Set<String>
    ) throws -> TypespecDefaultSet {
        var inherited = TypespecDefaultSet()
        try collectInheritedDefaults(
            body,
            selfType: selfType,
            ctx: ctx,
            visited: visited,
            into: &inherited
        )
        let direct = collectDirectDefaults(
            body,
            originTypespec: originTypespec,
            typeArgs: typeArgs,
            selfType: selfType
        )
        inherited.overlay(direct)
        return inherited
    }

    private static func collectInheritedDefaults(
        _ expr: LilaTypespecExpr,
        selfType: LilaType,
        ctx: CheckContext,
        visited: Set<String>,
        into result: inout TypespecDefaultSet
    ) throws {
        switch expr {
        case .behavioral, .callable:
            return
        case .named(let name, let args):
            let sub = try defaultsOfNamedTypespec(
                name: name,
                typeArgs: args,
                selfType: selfType,
                ctx: ctx,
                visited: visited
            )
            result.merge(sub)
        case .intersection(let lhs, let rhs):
            try collectInheritedDefaults(lhs, selfType: selfType, ctx: ctx, visited: visited, into: &result)
            try collectInheritedDefaults(rhs, selfType: selfType, ctx: ctx, visited: visited, into: &result)
        case .union(let lhs, let rhs):
            var l = TypespecDefaultSet(), r = TypespecDefaultSet()
            try collectInheritedDefaults(lhs, selfType: selfType, ctx: ctx, visited: visited, into: &l)
            try collectInheritedDefaults(rhs, selfType: selfType, ctx: ctx, visited: visited, into: &r)
            result.merge(TypespecDefaultSet.unionMeet(l, r))
        }
    }

    private static func collectDirectDefaults(
        _ expr: LilaTypespecExpr,
        originTypespec: String,
        typeArgs: [LilaType],
        selfType: LilaType
    ) -> TypespecDefaultSet {
        var result = TypespecDefaultSet()
        switch expr {
        case .named, .callable, .union:
            return result
        case .intersection(let lhs, let rhs):
            result.merge(collectDirectDefaults(lhs, originTypespec: originTypespec, typeArgs: typeArgs, selfType: selfType))
            result.merge(collectDirectDefaults(rhs, originTypespec: originTypespec, typeArgs: typeArgs, selfType: selfType))
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    let def = ResolvedTypespecDefault(
                        helperName: helper,
                        originTypespec: originTypespec,
                        helperTypeArgs: typeArgs + [selfType],
                        kind: .method(isMutating: isMutating, isConsuming: isConsuming),
                        memberName: name,
                        annotations: annotations,
                        methodTypeParams: typeParams,
                        params: params,
                        returnType: ret
                    )
                    result.insert(.method(name), def)
                case .operatorReq(let annotations, let op, let params, let ret, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    let def = ResolvedTypespecDefault(
                        helperName: helper,
                        originTypespec: originTypespec,
                        helperTypeArgs: typeArgs + [selfType],
                        kind: .operatorReq(op, arity: params.count),
                        memberName: "operator \(op.rawValue)",
                        annotations: annotations,
                        methodTypeParams: [],
                        params: params,
                        returnType: ret
                    )
                    result.insert(.operatorReq(OperatorKey(op: op, arity: params.count)), def)
                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    let def = ResolvedTypespecDefault(
                        helperName: helper,
                        originTypespec: originTypespec,
                        helperTypeArgs: typeArgs + [selfType],
                        kind: .staticMethod,
                        memberName: name,
                        annotations: annotations,
                        methodTypeParams: typeParams,
                        params: params,
                        returnType: ret
                    )
                    result.insert(.staticMethod(name), def)
                case .associatedType, .field, .staticConstant:
                    continue
                }
            }
        }
        return result
    }

    // MARK: - Type Metadata

    private static func conformancesForType(_ type: LilaType, env: LilaTypeEnv) -> [LilaTypespecRef]? {
        switch type {
        case .custom(let name):
            if let o = env.lookupObject(name) { return o.conformances }
            if let u = env.lookupUnion(name) { return u.conformances }
            if let s = env.lookupStruct(name) { return s.conformances }
            if let n = env.lookupNewtype(name) { return n.conformances }
            return nil
        case .generic(let base, _):
            if let o = env.lookupObject(base) { return o.conformances }
            if let u = env.lookupUnion(base) { return u.conformances }
            if let s = env.lookupStruct(base) { return s.conformances }
            if let n = env.lookupNewtype(base) { return n.conformances }
            return nil
        default:
            return nil
        }
    }

    private static func conformanceTypeArgs(for type: LilaType, env: LilaTypeEnv) -> [LilaType] {
        if case .generic(_, let args) = type { return args }
        return []
    }

    private static func conformanceTypeParamMap(for type: LilaType, env: LilaTypeEnv) -> [String: LilaType] {
        guard case .generic(let base, let args) = type else { return [:] }
        let params: [LilaTypeParam]
        if let o = env.lookupObject(base) { params = o.typeParams }
        else if let u = env.lookupUnion(base) { params = u.typeParams }
        else if let s = env.lookupStruct(base) { params = s.typeParams }
        else { return [:] }
        var map: [String: LilaType] = [:]
        for (i, tp) in params.enumerated() where i < args.count { map[tp.name] = args[i] }
        return map
    }

    private static func baseDeclarationName(of type: LilaType) -> String? {
        if case .custom(let name) = type { return name }
        if case .generic(let base, _) = type { return base }
        return nil
    }

    private static func declarationKind(for type: LilaType, env: LilaTypeEnv) -> DeclarationKind? {
        guard let name = baseDeclarationName(of: type) else { return nil }
        if let o = env.lookupObject(name) {
            if o.isSynchronized { return .synchronizedObject }
            if o.isIsolated { return .isolatedObject }
            return .object
        }
        if env.lookupUnion(name) != nil { return .union }
        if env.lookupStruct(name) != nil { return .structType }
        if env.lookupNewtype(name) != nil { return .newtype }
        return nil
    }

    // MARK: - Explicit Member Checks

    private static func typeHasExplicitInstanceMethod(_ name: String, type: LilaType, ctx: CheckContext) -> Bool {
        guard let base = baseDeclarationName(of: type) else { return false }
        if let o = ctx.program.env.lookupObject(base) { return o.methods[name] != nil }
        if let u = ctx.program.env.lookupUnion(base) { return u.methods[name] != nil }
        return false
    }

    private static func typeHasExplicitStaticMethod(_ name: String, type: LilaType, ctx: CheckContext) -> Bool {
        guard let base = baseDeclarationName(of: type) else { return false }
        if let o = ctx.program.env.lookupObject(base) { return o.staticMethods[name] != nil }
        if let u = ctx.program.env.lookupUnion(base) { return u.staticMethods[name] != nil }
        return false
    }

    private static func typeHasExplicitOperator(_ op: LilaOperatorSymbol, arity: Int, type: LilaType, ctx: CheckContext) -> Bool {
        guard let base = baseDeclarationName(of: type) else { return false }
        let key = OperatorKey(op: op, arity: arity)
        if let o = ctx.program.env.lookupObject(base) { return o.operators[key] != nil || o.rawOperators.contains { $0.op == op && $0.params.count == arity } }
        if let u = ctx.program.env.lookupUnion(base) { return u.operators[key] != nil || u.rawOperators.contains { $0.op == op && $0.params.count == arity } }
        return false
    }

    private static func isExplicitlyImplemented(_ key: TypespecDefaultKey, on type: LilaType, ctx: CheckContext) -> Bool {
        switch key {
        case .method(let name): return typeHasExplicitInstanceMethod(name, type: type, ctx: ctx)
        case .staticMethod(let name): return typeHasExplicitStaticMethod(name, type: type, ctx: ctx)
        case .operatorReq(let opKey): return typeHasExplicitOperator(opKey.op, arity: opKey.arity, type: type, ctx: ctx)
        }
    }
}

extension LilaTypeChecker {
    /// The checked object definition carries synthesized synchronized-default
    /// wrapper methods, but the original AST needs those declarations before IR
    /// layout construction registers method entries.
    static func injectSynchronizedDefaultWrappers(
        into statements: [LilaStmt],
        env: LilaTypeEnv
    ) throws -> [LilaStmt] {
        var rewriter = SynchronizedDefaultWrapperInjector(env: env)
        return try rewriter.rewriteStmts(statements)
    }

    private struct SynchronizedDefaultWrapperInjector: LilaASTRewriter {
        let env: LilaTypeEnv

        mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            guard case .objectDecl(
                let visibility,
                let annotations,
                let isSynchronized,
                let isIsolated,
                let isLocal,
                let name,
                let typeParams,
                let conformances,
                let associatedTypes,
                let fields,
                let initializer,
                let deinitDecl,
                let methods,
                let operators,
                let whereDecls
            ) = stmt else {
                return try stmt.mapChildrenRemovable(&self)
            }
            var mergedMethods = methods
            if isSynchronized, let def = env.lookupObject(name) {
                let existing = Set(methods.filter { !$0.isStatic }.map(\.name))
                let extras = def.methods.values
                    .filter { !$0.isStatic && $0.typeParams.isEmpty && !existing.contains($0.name) }
                    .sorted { $0.name < $1.name }
                mergedMethods.append(contentsOf: extras)
            }
            let rebuilt = LilaStmt.objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                typeParams: typeParams,
                conformances: conformances,
                associatedTypes: associatedTypes,
                fields: fields,
                initializer: initializer,
                deinitDecl: deinitDecl,
                methods: mergedMethods,
                operators: operators,
                whereDecls: whereDecls
            )
            return try rebuilt.mapChildrenRemovable(&self)
        }
    }
}

extension LilaTypeChecker {
    static func materializeAllSynchronizedDefaultWrappers(ctx: inout CheckContext) throws {
        var seenObjects = Set<String>()
        for scope in ctx.program.env.scopes {
            for (name, object) in scope.objects.sorted(by: { $0.key < $1.key }) where object.isSynchronized {
                guard seenObjects.insert(name).inserted else { continue }
                guard let current = ctx.program.env.lookupObject(name) else { continue }
                let targetType: LilaType = current.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: current.typeParams.map { .custom($0.name) })
                var updated = current
                try materializeSynchronizedDefaultMethods(
                    into: &updated,
                    targetType: targetType,
                    ctx: &ctx
                )
                for (idx, scopeObj) in ctx.program.env.scopes.enumerated() where scopeObj.objects[name] != nil {
                    ctx.program.env.scopes[idx].objects[name] = updated
                }
            }
        }
    }
}

extension LilaTypeChecker {
    /// Builds and type-checks a synchronized-object wrapper method for an
    /// inherited default (generic method type arguments optional). This is the
    /// single construction path shared by bulk materialization and on-demand
    /// generic-default specialization.
    static func makeSynchronizedDefaultWrapper(
        _ def: ResolvedTypespecDefault,
        methodArgs: [LilaType]?,
        targetType: LilaType,
        syncObj: CheckedObjectDef,
        ctx: inout CheckContext
    ) throws -> LilaObjectMethod {
        guard let meta = ctx.program.env.typespecDefaultHelpers[def.helperName] else {
            throw LilaCompileError.undefinedFunction(def.helperName)
        }
        guard meta.specCanonicalName == def.originTypespec,
              meta.memberName == def.memberName else {
            throw LilaCompileError.invalidControlFlow(
                "typespec default helper '\(def.helperName)' metadata does not match '\(def.originTypespec).\(def.memberName)'"
            )
        }
        guard let helperSig = ctx.program.env.lookupFunctionByCanonical(def.helperName),
              let rawBody = helperSig.rawBody else {
            throw LilaCompileError.undefinedFunction(def.helperName)
        }
        let fullTypeArgs = def.helperTypeArgs + (methodArgs ?? [])
        var bindings: [String: LilaType] = [:]
        for (idx, tp) in helperSig.typeParams.enumerated() where idx < fullTypeArgs.count {
            bindings[tp.name] = fullTypeArgs[idx]
        }
        let bodyMap = withComptimeValueTypes(bindings, typeParams: helperSig.typeParams)
        let substituted = try rawBody.map {
            try substituteStmt($0, map: bodyMap, selfType: targetType, ctx: ctx)
        }
        var bodyRewriter = SynchronizedDefaultBodyRewriter()
        let body = try bodyRewriter.rewriteStmts(substituted)
        let subParams = try def.params.map { p in
            LilaParam(
                name: p.name,
                type: try substituteType(p.type, map: bodyMap, selfType: targetType, ctx: ctx),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: try p.defaultValue.map {
                    try substituteExpr($0, map: bodyMap, selfType: targetType, ctx: ctx)
                },
                isGenericTake: p.isTake && (containsAnyTypeParam(p.type, Set(bindings.keys)) || isAbstractType(p.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(def.returnType, map: bodyMap, selfType: targetType, ctx: ctx)
        let wrapperName = methodArgs == nil
            ? def.memberName
            : specializedGenericMethodName(methodName: def.memberName, typeArgs: methodArgs ?? [])
        let wrapper = LilaObjectMethod(
            annotations: def.annotations,
            visibility: .public,
            receiverKind: MethodReceiverKind.from(isMutating: def.isMutating, isConsuming: false),
            name: wrapperName,
            params: subParams,
            returnType: subRet,
            body: body,
            isStatic: false,
            typeParams: methodArgs == nil ? def.methodTypeParams : []
        )
        var defCopy = syncObj
        defCopy.methods[wrapperName] = wrapper
        let objDefault = syncObj.annotations.effectiveEffects(default: .contained)
        let checked: LilaObjectMethod? = try ctx.withSavedState { innerCtx in
            var usedEffects: LilaEffectSet = .pure
            var violatesPurity = false
            var invokedEffectAgnostic = false
            return try checkObjectMethod(
                wrapper,
                def: defCopy,
                name: syncObj.name,
                selfType: targetType,
                defaultEffects: objDefault,
                typeIsPure: syncObj.annotations.isPure,
                combinedUsedEffects: &usedEffects,
                combinedViolatesPurity: &violatesPurity,
                combinedInvokedEffectAgnosticRequirement: &invokedEffectAgnostic,
                ctx: &innerCtx
            )
        }
        guard let checked else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: def.memberName)
        }
        return checked
    }
}

struct SynchronizedDefaultBodyRewriter: LilaASTRewriter {
    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
        switch expr {
        case .variable("__LilaDefaultReceiver"):
            return .selfRef
        case .variable("__LilaDefaultSelf"):
            return .variable("Self")
        case .call("__LilaDefaultSelf", let args):
            return try LilaExpr.call(name: "Self", args: args).mapChildren(&self)
        case .genericCall("__LilaDefaultSelf", let typeArgs, let args):
            return try LilaExpr.genericCall(name: "Self", typeArgs: typeArgs, args: args).mapChildren(&self)
        case .genericCall(let name, let typeArgs, let args) where name.hasPrefix("__LilaDefaultSelf."):
            let member = String(name.dropFirst("__LilaDefaultSelf.".count))
            return try LilaExpr.genericMethodCall(
                target: .variable("Self"),
                method: member,
                typeArgs: typeArgs,
                args: args
            ).mapChildren(&self)
        case .qualifiedVariant("__LilaDefaultSelf", let typeArgs, let variant, let args):
            return try LilaExpr.qualifiedVariant(typeName: "Self", typeArgs: typeArgs, variant: variant, args: args).mapChildren(&self)
        case .qualifiedGenericCall("__LilaDefaultSelf", let typeArgs, let method, let methodTypeArgs, let args):
            return try LilaExpr.qualifiedGenericCall(typeName: "Self", typeArgs: typeArgs, method: method, methodTypeArgs: methodTypeArgs, args: args).mapChildren(&self)
        default:
            return try expr.mapChildren(&self)
        }
    }
}

private struct ReceiverFieldAccessFinder: LilaASTVisitor {
    var found = false

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        switch expr {
        case .memberAccess(target: .variable("__LilaDefaultReceiver"), member: _):
            found = true
            return false
        case .memberAccess(target: .selfRef, member: _):
            found = true
            return false
        default:
            return !found
        }
    }
}

private func defaultBodyAccessesInstanceField(_ body: [LilaStmt]) -> Bool {
    var finder = ReceiverFieldAccessFinder()
    try? finder.walk(body)
    return finder.found
}

func isUnannotatedTypespecDefaultHelper(
    _ sig: CheckedFunctionSig,
    env: LilaTypeEnv
) -> Bool {
    guard let meta = env.typespecDefaultHelpers[sig.canonicalName] else { return false }
    return meta.isUnannotated && !sig.annotations.hasExplicitEffectAnnotation
}

func registerTypespecDefaultMethods(
    from statements: [LilaStmt],
    into env: inout LilaTypeEnv
) {
    func register(_ body: LilaTypespecExpr?, specName: String) {
        guard let body else { return }
        switch body {
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(let annotations, let isMutating, let isConsuming, let name, _, _, _, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    env.typespecDefaultHelpers[helper] = CheckedDefaultMethod(
                        specCanonicalName: specName,
                        memberName: name,
                        kind: .instance(isMutating: isMutating, isConsuming: isConsuming),
                        isUnannotated: !annotations.hasExplicitEffectAnnotation
                    )
                case .operatorReq(let annotations, let op, let params, _, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    env.typespecDefaultHelpers[helper] = CheckedDefaultMethod(
                        specCanonicalName: specName,
                        memberName: "operator \(op.rawValue)",
                        kind: .operatorRequirement(op, params.count),
                        isUnannotated: !annotations.hasExplicitEffectAnnotation
                    )
                case .staticMethod(let annotations, let name, _, _, _, let defaultImpl):
                    guard let helper = defaultImpl?.helperName else { continue }
                    env.typespecDefaultHelpers[helper] = CheckedDefaultMethod(
                        specCanonicalName: specName,
                        memberName: name,
                        kind: .staticMethod,
                        isUnannotated: !annotations.hasExplicitEffectAnnotation
                    )
                case .associatedType, .field, .staticConstant:
                    continue
                }
            }
        case .intersection(let lhs, let rhs):
            register(lhs, specName: specName)
            register(rhs, specName: specName)
        case .union(let lhs, let rhs):
            register(lhs, specName: specName)
            register(rhs, specName: specName)
        case .named, .callable:
            return
        }
    }
    for stmt in statements {
        let bare = stmt.unwrappingAllow.stmt
        if case .typespecDecl(_, let name, _, _, _, let body) = bare {
            register(body, specName: name)
        }
    }
}

extension LilaTypeChecker {
    static func validateInheritedDefaultEffectsAtImplementors(ctx: inout CheckContext) throws {
        var checkedNames = Set<String>()
        var work: [(type: LilaType, headerBound: LilaEffectSet)] = []

        for scope in ctx.program.env.scopes {
            for (name, obj) in scope.objects where obj.typeParams.isEmpty && checkedNames.insert("obj:\(name)").inserted {
                if obj.isSynchronized { continue }
                let bound = obj.annotations.effectiveEffects(default: .unannotatedDefault)
                work.append((.custom(name), bound))
            }
            for (name, union) in scope.unions where union.typeParams.isEmpty && checkedNames.insert("union:\(name)").inserted {
                let bound = union.annotations.effectiveEffects(default: .unannotatedDefault)
                work.append((.custom(name), bound))
            }
            for (name, st) in scope.structs where st.typeParams.isEmpty && checkedNames.insert("struct:\(name)").inserted {
                work.append((.custom(name), .unannotatedDefault))
            }
            for (name, nt) in scope.newtypes where checkedNames.insert("newtype:\(name)").inserted {
                _ = nt
                work.append((.custom(name), .unannotatedDefault))
            }
        }

        for item in work {
            let defaults = try effectiveTypespecDefaults(for: item.type, ctx: ctx)
            for (key, value) in defaults.values.sorted(by: { $0.key.displayName < $1.key.displayName }) {
                if isExplicitlyImplemented(key, on: item.type, ctx: ctx) { continue }
                let def = try chooseDefault(value, member: key.displayName, type: item.type)
                guard let helper = ctx.program.env.lookupFunctionByCanonical(def.helperName) else { continue }
                var validationCtx = ctx
                validationCtx.callable.allowedEffects = item.headerBound
                validationCtx.callable.callerEffectsForReflect = item.headerBound
                validationCtx.callable.isInComptimeContext = false
                var sig = helper
                if let contract = helper.annotations.typespecEffectConstraint {
                    let desired = contract.effects.intersection(item.headerBound)
                    if desired != contract.effects {
                        sig = CheckedFunctionSig(
                            annotations: LilaAnnotations(
                                sideEffects: desired,
                                lifetime: helper.annotations.lifetime,
                                rawNames: helper.annotations.rawNames,
                                allowedWarnings: helper.annotations.allowedWarnings
                            ),
                            isComptime: helper.isComptime,
                            canonicalName: helper.canonicalName,
                            callGraphID: helper.callGraphID,
                            typeParams: helper.typeParams,
                            params: helper.params,
                            returnType: helper.returnType,
                            isSingleExprBody: helper.isSingleExprBody,
                            rawBody: helper.rawBody,
                            rawWhereDecls: helper.rawWhereDecls,
                            comptimeBody: helper.comptimeBody,
                            definingScopeDepth: helper.definingScopeDepth,
                            staticOwnerName: helper.staticOwnerName,
                            staticOwnerType: helper.staticOwnerType
                        )
                    }
                }
                if !def.methodTypeParams.isEmpty {
                    try validateGenericDefaultHelperEffects(
                        helper: sig,
                        def: def,
                        headerBound: item.headerBound,
                        implementorName: item.type.descriptionName,
                        ctx: &validationCtx
                    )
                    continue
                }
                _ = try specializeFunctionValue(
                    sig: sig,
                    typeArgs: def.helperTypeArgs,
                    callName: def.helperName,
                    ctx: &validationCtx
                )
            }
        }
    }

    /// Eagerly validates a generic method default's body against an
    /// implementor's header effect bound without concrete call-site method
    /// type arguments. The concrete implementor/spec type arguments are
    /// substituted, while the method's own generic parameters remain abstract.
    private static func validateGenericDefaultHelperEffects(
        helper: CheckedFunctionSig,
        def: ResolvedTypespecDefault,
        headerBound: LilaEffectSet,
        implementorName: String,
        ctx: inout CheckContext
    ) throws {
        let prefixCount = def.helperTypeArgs.count
        guard prefixCount > 0, prefixCount <= helper.typeParams.count else { return }
        let prefixParams = Array(helper.typeParams.prefix(prefixCount))
        let remainingTypeParams = Array(helper.typeParams.dropFirst(prefixCount))
        guard let rawBody = helper.rawBody else { return }
        let rawWhere = helper.rawWhereDecls ?? []
        let bindings = typeParamSubstitutionMap(prefixParams, args: def.helperTypeArgs)

        // Validate the concrete prefix arguments (typespec args + implementor Self).
        let argValidationSig = CheckedFunctionSig(
            annotations: helper.annotations,
            isComptime: helper.isComptime,
            canonicalName: helper.canonicalName,
            callGraphID: helper.callGraphID,
            typeParams: prefixParams,
            params: helper.params,
            returnType: helper.returnType,
            isSingleExprBody: helper.isSingleExprBody,
            rawBody: helper.rawBody,
            rawWhereDecls: helper.rawWhereDecls,
            comptimeBody: helper.comptimeBody,
            definingScopeDepth: helper.definingScopeDepth,
            staticOwnerName: helper.staticOwnerName,
            staticOwnerType: helper.staticOwnerType
        )
        try validateGenericTypeArguments(
            sig: argValidationSig,
            typeArgs: def.helperTypeArgs,
            ctx: &ctx
        )

        let (subRemaining, _) = try substituteTypeParams(
            remainingTypeParams,
            map: bindings,
            selfType: nil,
            ctx: ctx
        )
        let isUnannotated = isUnannotatedTypespecDefaultHelper(helper, env: ctx.program.env)
        let baseAllowed: LilaEffectSet = isUnannotated
            ? headerBound
            : helper.annotations.effectiveEffects(default: .unannotatedDefault)
        let capturedLocalScope = captureLocalNominalScope(
            for: def.helperTypeArgs + helper.params.map(\.type) + [helper.returnType],
            from: ctx.program.env.scopes
        )
        let depth = min(helper.definingScopeDepth, ctx.program.env.scopes.count - 1)
        let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
        ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
        var whereOwners = Set(collectObjectWhereOwners(
            in: def.helperTypeArgs + [helper.returnType]
        ))
        if let r = helper.canonicalName.range(of: ".where.") {
            whereOwners.insert(String(helper.canonicalName[..<r.lowerBound]))
        }
        var pushedWhereScopes = 0
        for owner in whereOwners.sorted() {
            if let ws = ctx.program.env.objectWhereScopes[owner] {
                ctx.program.env.scopes.append(ws)
                pushedWhereScopes += 1
            }
        }
        if let capturedLocalScope {
            ctx.program.env.scopes.append(capturedLocalScope)
            pushedWhereScopes += 1
        }
        defer {
            for _ in 0..<pushedWhereScopes { ctx.program.env.popScope() }
            ctx.program.env.scopes.append(contentsOf: savedScopes)
        }

        try ctx.withMonomorphizedBody { inner in
            inner.flow.resetForCallable()
            inner.callable.key = "func:\(helper.canonicalName)__validate<\(implementorName)>"
            inner.callable.syncObjectName = nil
            inner.callable.isInsideSyncContext = false
            inner.bindTypeParams(subRemaining, clearExisting: true)
            let bodyMap = withComptimeValueTypes(bindings, typeParams: helper.typeParams)
            let subBody = try rawBody.map {
                try substituteStmt($0, map: bodyMap, selfType: nil, ctx: inner)
            }
            let subWhere = try rawWhere.map {
                try substituteStmt($0, map: bodyMap, selfType: nil, ctx: inner)
            }
            let subParams = try helper.params.map { p in
                LilaParam(
                    name: p.name,
                    type: try substituteType(p.type, map: bodyMap, selfType: nil, ctx: inner),
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable,
                    defaultValue: try p.defaultValue.map {
                        try substituteExpr($0, map: bodyMap, selfType: nil, ctx: inner)
                    },
                    isGenericTake: p.isTake && (
                        containsAnyTypeParam(p.type, Set(bodyMap.keys))
                            || isAbstractType(p.type, ctx: inner)
                    )
                )
            }
            let subRet = try substituteType(helper.returnType, map: bodyMap, selfType: nil, ctx: inner)
            inner.callable.returnType = subRet
            inner.callable.objectType = helper.staticOwnerName
            inner.callable.selfType = helper.staticOwnerType.map {
                substituteTypeRaw($0, map: bodyMap, selfType: nil)
            }
            inner.callable.selfMode = nil
            inner.lastExprProvenance = .empty
            inner.callable.lifetime = effectiveLifetimeSources(
                explicit: helper.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: subRet,
                env: inner.program.env,
                activeTypeParams: inner.callable.activeTypeParams
            )
            inner.callable.isInStructDeinit = false
            inner.callable.associatedTypes = [:]
            inner.callable.isInComptimeContext = false
            inner.callable.isCheckingComptimeFn = helper.isComptime
            inner.callable.strictness = inner.program.declStrictness[helper.canonicalName]
                ?? inner.program.entryStrictness
            inner.callable.allowedWarnings = (inner.program.declAllowedWarnings[helper.canonicalName] ?? .empty)
                .union(helper.annotations.allowedWarnings)
            let adaptsCollector = helper.annotations.adaptsEffects
                ? LilaAdaptsEffectCollector(baseEffects: baseAllowed)
                : nil
            inner.callable.allowedEffects = helper.annotations.adaptsEffects ? .all : baseAllowed
            inner.callable.callerEffectsForReflect = isUnannotated ? headerBound : baseAllowed
            inner.callable.usedEffects = .pure
            inner.callable.invokedEffectAgnosticRequirement = false
            inner.callable.violatesPurity = paramsHavePurityViolation(
                subParams,
                env: inner.program.env,
                activeTypeParams: inner.callable.activeTypeParams
            )
            configureAdaptsCallableContext(
                annotations: helper.annotations,
                baseEffects: baseAllowed,
                collector: adaptsCollector,
                ctx: &inner
            )
            inner.callable.isCheckingAbstractComptimeFunction = false
            if inner.callable.isAdaptsScope {
                inner.callable.isCheckingAdaptsDefaultExpression = true
            }
            try checkCallableParamDefaults(
                params: subParams,
                displayName: helper.canonicalName,
                ctx: &inner
            )
            inner.callable.isCheckingAdaptsDefaultExpression = false
            _ = try checkCallableBody(
                body: subBody,
                whereDecls: subWhere,
                displayName: helper.canonicalName,
                params: subParams,
                returnType: subRet,
                bindComptimeTypeParams: subRemaining,
                forbidComptimeParamIsolation: true,
                discardEmittedWhereDecls: true,
                enforceReturn: false,
                ctx: &inner
            )
        }
    }
}
