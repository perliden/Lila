// LoweredASTBuilder.swift
//
// Converts post-check `[LilaStmt]` / `LilaExpr` into strictly lowered `LoweredStmt` /
// `LoweredExpr` while populating `CheckedExprTypeTable` and rejecting any surface-only
// or unlowered AST variants before IR lowering begins.

import Foundation

public enum LoweredASTBuilder {
    public static func lowerProgram(
        statements: [LilaStmt],
        mainName: String?,
        mainReturnType: LilaType = .void,
        typeEnv: LilaTypeEnv? = nil,
        existingModule: IRModule? = nil,
        allowComptimeNodes: Bool = false,
        startingExprID: Int = 0
    ) throws -> LoweredProgram {
        let result = try lowerStatements(
            statements,
            typeEnv: typeEnv,
            existingModule: existingModule,
            allowComptimeNodes: allowComptimeNodes,
            startingExprID: startingExprID
        )
        return LoweredProgram(
            statements: result.statements,
            exprTypes: result.exprTypes,
            mainName: mainName,
            mainReturnType: mainReturnType
        )
    }

    public static func lowerStatements(
        _ statements: [LilaStmt],
        typeEnv: LilaTypeEnv? = nil,
        existingModule: IRModule? = nil,
        allowComptimeNodes: Bool = false,
        startingExprID: Int = 0
    ) throws -> (statements: [LoweredStmt], exprTypes: CheckedExprTypeTable, nextExprID: Int) {
        var builder = Builder(
            typeEnv: typeEnv,
            existingModule: existingModule,
            allowComptimeNodes: allowComptimeNodes,
            nextExprID: startingExprID
        )
        builder.seedDecls(from: statements)
        let lowered = try builder.convertStmts(statements)
        return (lowered, builder.exprTypes, builder.nextExprID)
    }

    public static func lowerExpr(
        _ expr: LilaExpr,
        typeEnv: LilaTypeEnv? = nil,
        existingModule: IRModule? = nil,
        allowComptimeNodes: Bool = true,
        startingExprID: Int = 0
    ) throws -> (expr: LoweredExpr, exprTypes: CheckedExprTypeTable, nextExprID: Int) {
        var builder = Builder(
            typeEnv: typeEnv,
            existingModule: existingModule,
            allowComptimeNodes: allowComptimeNodes,
            nextExprID: startingExprID
        )
        let lowered = try builder.convertExpr(expr)
        return (lowered, builder.exprTypes, builder.nextExprID)
    }

    private struct Builder {
        let typeEnv: LilaTypeEnv?
        let allowComptimeNodes: Bool
        var exprTypes = CheckedExprTypeTable()
        var nextExprID: Int

        var structFields: [String: [String: LilaType]] = [:]
        var objectFields: [String: [String: LilaType]] = [:]
        var objectMethods: [String: [String: LilaType]] = [:]
        var objectIsSynchronized: [String: Bool] = [:]
        var unionVariants: [String: [String: [LilaStructField]]] = [:]
        var unionMethods: [String: [String: LilaType]] = [:]
        var functions: [String: LilaType] = [:]
        var comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
        var scopes: [[String: LilaType]] = [[:]]
        var currentSelfType: LilaType? = nil

        init(
            typeEnv: LilaTypeEnv?,
            existingModule: IRModule?,
            allowComptimeNodes: Bool,
            nextExprID: Int
        ) {
            self.typeEnv = typeEnv
            self.allowComptimeNodes = allowComptimeNodes
            self.nextExprID = nextExprID

            if let mod = existingModule {
                for s in mod.structs {
                    structFields[s.name] = Dictionary(uniqueKeysWithValues: s.fields.map { ($0.name, $0.type) })
                }
                for o in mod.objects {
                    objectFields[o.name] = Dictionary(uniqueKeysWithValues: o.fields.map { ($0.name, $0.type) })
                    objectIsSynchronized[o.name] = o.isSynchronized
                    var mMap: [String: LilaType] = [:]
                    for (mName, mEntry) in o.methods {
                        mMap[mName] = mEntry.returnType
                    }
                    objectMethods[o.name] = mMap
                }
                for u in mod.unions {
                    var vMap: [String: [LilaStructField]] = [:]
                    for v in u.variants {
                        vMap[v.name] = v.fields.map { LilaStructField(name: $0.name, type: $0.type) }
                    }
                    unionVariants[u.name] = vMap
                    var mMap: [String: LilaType] = [:]
                    for (mName, mEntry) in u.methods {
                        mMap[mName] = mEntry.returnType
                    }
                    unionMethods[u.name] = mMap
                }
                for fn in mod.functions {
                    functions[fn.name] = .function(
                        params: fn.params.map(\.lilaType),
                        returnType: fn.returnType,
                        effects: fn.effects,
                        isPure: fn.isPure
                    )
                }
                for g in mod.globals {
                    scopes[0][g.name] = g.type
                }
            }

            if let env = typeEnv {
                for (name, st) in env.instantiatedStructs {
                    structFields[name] = Dictionary(uniqueKeysWithValues: st.fields.map { ($0.name, $0.type) })
                }
                for (name, obj) in env.instantiatedObjects {
                    objectFields[name] = Dictionary(uniqueKeysWithValues: obj.fields.map { ($0.name, $0.type) })
                    objectIsSynchronized[name] = obj.isSynchronized
                    objectMethods[name] = obj.methods.mapValues(\.returnType)
                }
                for (name, u) in env.instantiatedUnions {
                    unionVariants[name] = Dictionary(uniqueKeysWithValues: u.variants.map { ($0.name, $0.fields) })
                    unionMethods[name] = u.methods.mapValues(\.returnType)
                }
                for (name, sig) in env.instantiatedFunctions {
                    functions[name] = .function(
                        params: sig.params.map { env.eraseToRuntimeType($0.type) },
                        returnType: env.eraseToRuntimeType(sig.returnType),
                        effects: sig.annotations.effectiveEffects(default: .none),
                        isPure: sig.annotations.isPure
                    )
                }
                for (name, sig) in env.comptimeFunctions {
                    functions[name] = .function(
                        params: sig.params.map { env.eraseToRuntimeType($0.type) },
                        returnType: env.eraseToRuntimeType(sig.returnType),
                        effects: sig.annotations.effectiveEffects(default: .none),
                        isPure: sig.annotations.isPure
                    )
                }
                if let top = env.scopes.first {
                    for (name, st) in top.structs where st.typeParams.isEmpty {
                        structFields[name] = Dictionary(uniqueKeysWithValues: st.fields.map { ($0.name, $0.type) })
                    }
                    for (name, obj) in top.objects where obj.typeParams.isEmpty {
                        objectFields[name] = Dictionary(uniqueKeysWithValues: obj.fields.map { ($0.name, $0.type) })
                        objectIsSynchronized[name] = obj.isSynchronized
                        objectMethods[name] = obj.methods.mapValues(\.returnType)
                    }
                    for (name, u) in top.unions where u.typeParams.isEmpty {
                        unionVariants[name] = Dictionary(uniqueKeysWithValues: u.variants.map { ($0.name, $0.fields) })
                        unionMethods[name] = u.methods.mapValues(\.returnType)
                    }
                    for (_, sig) in top.functions where sig.typeParams.isEmpty {
                        functions[sig.canonicalName] = .function(
                            params: sig.params.map { env.eraseToRuntimeType($0.type) },
                            returnType: env.eraseToRuntimeType(sig.returnType),
                            effects: sig.annotations.effectiveEffects(default: sig.canonicalName == "main" ? .all : .none),
                            isPure: sig.annotations.isPure
                        )
                    }
                    for (name, binding) in top.variables {
                        scopes[0][name] = env.eraseToRuntimeType(binding.type)
                    }
                }
                comptimeInvocationLiterals = env.comptimeInvocationLiterals
            }
        }

        mutating func seedDecls(from stmts: [LilaStmt]) {
            struct Scanner: LilaASTVisitor {
                var structFields: [String: [String: LilaType]] = [:]
                var objectFields: [String: [String: LilaType]] = [:]
                var objectMethods: [String: [String: LilaType]] = [:]
                var objectIsSynchronized: [String: Bool] = [:]
                var unionVariants: [String: [String: [LilaStructField]]] = [:]
                var unionMethods: [String: [String: LilaType]] = [:]
                var functions: [String: LilaType] = [:]

                mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
                    switch stmt {
                    case .structDecl(_, _, let name, let typeParams, _, let fields, _):
                        if typeParams.isEmpty {
                            structFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
                        }
                        return true
                    case .unionDecl(_, _, let name, let typeParams, _, let variants, _, let methods, _):
                        if typeParams.isEmpty {
                            unionVariants[name] = Dictionary(uniqueKeysWithValues: variants.map { ($0.name, $0.fields) })
                            unionMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
                        }
                        return true
                    case .objectDecl(_, _, let isSync, _, _, let name, let typeParams, _, _, let fields, _, _, let methods, _, _):
                        if typeParams.isEmpty {
                            objectFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
                            objectMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
                            objectIsSynchronized[name] = isSync
                        }
                        return true
                    case .funcDecl(_, let ann, _, let name, let typeParams, let params, let ret, _, _):
                        if typeParams.isEmpty {
                            functions[name] = .function(
                                params: params.map(\.type),
                                returnType: ret,
                                effects: ann.effectiveEffects(default: name == "main" ? .all : .none),
                                isPure: ann.isPure
                            )
                        }
                        return true
                    default:
                        return true
                    }
                }
            }
            var scanner = Scanner()
            try? scanner.walk(stmts)
            for (k, v) in scanner.structFields { structFields[k] = v }
            for (k, v) in scanner.objectFields { objectFields[k] = v }
            for (k, v) in scanner.objectMethods { objectMethods[k] = v }
            for (k, v) in scanner.objectIsSynchronized { objectIsSynchronized[k] = v }
            for (k, v) in scanner.unionVariants { unionVariants[k] = v }
            for (k, v) in scanner.unionMethods { unionMethods[k] = v }
            for (k, v) in scanner.functions { functions[k] = v }
        }

        private mutating func allocExpr(_ kind: LoweredExprKind, type: LilaType) -> LoweredExpr {
            let id = LoweredExprID(nextExprID)
            nextExprID += 1
            exprTypes.record(type, for: id)
            return LoweredExpr(id: id, kind: kind)
        }

        private func lookupVar(_ name: String) -> LilaType? {
            for scope in scopes.reversed() {
                if let t = scope[name] {
                    return t
                }
            }
            return nil
        }

        private mutating func pushScope() {
            scopes.append([:])
        }

        private mutating func popScope() {
            scopes.removeLast()
        }

        private mutating func bindVar(_ name: String, type: LilaType) {
            scopes[scopes.count - 1][name] = type
        }

        private mutating func bindPattern(_ pattern: LilaPattern, subjectType: LilaType, borrowed: [String: LilaType]) {
            var base = subjectType
            while let pt = base.pointeeType { base = pt }
            if case .localComposite(let inner) = base { base = inner }
            switch pattern {
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            case .identifier(let n), .binding(let n):
                bindVar(n, type: borrowed[n] ?? subjectType)
            case .variant(let typeName, let variantName, let subs):
                let uName: String? = {
                    if let typeName { return typeName }
                    switch base {
                    case .custom(let n): return n
                    case .generic: return LilaTypeChecker.mangleType(base)
                    default: return nil
                    }
                }()
                let fieldTypes = uName.flatMap { unionVariants[$0]?[variantName] } ?? []
                for (idx, sub) in subs.enumerated() {
                    let subType = idx < fieldTypes.count ? fieldTypes[idx].type : .void
                    bindPattern(sub, subjectType: subType, borrowed: borrowed)
                }
            }
        }

        private func unwrappedNominalName(of type: LilaType) -> String? {
            var cur = type
            while let pt = cur.pointeeType { cur = pt }
            if case .localComposite(let inner) = cur { cur = inner }
            switch cur {
            case .custom(let n): return n
            case .generic: return LilaTypeChecker.mangleType(cur)
            default: return nil
            }
        }

        mutating func convertStmts(_ stmts: [LilaStmt]) throws -> [LoweredStmt] {
            var result: [LoweredStmt] = []
            result.reserveCapacity(stmts.count)
            for stmt in stmts {
                result.append(try convertStmt(stmt))
            }
            return result
        }

        mutating func convertStmt(_ stmt: LilaStmt) throws -> LoweredStmt {
            switch stmt {
            case .letDecl(let vis, let name, let type, let value):
                let loweredVal = try convertExpr(value)
                let resolvedType = type ?? exprTypes[loweredVal.id] ?? .void
                bindVar(name, type: resolvedType)
                return .letDecl(visibility: vis, name: name, type: resolvedType, value: loweredVal)

            case .varDecl(let name, let type, let value):
                let loweredVal = try convertExpr(value)
                let resolvedType = type ?? exprTypes[loweredVal.id] ?? .void
                bindVar(name, type: resolvedType)
                return .varDecl(name: name, type: resolvedType, value: loweredVal)

            case .assignment(let name, let value):
                return .assignment(name: name, value: try convertExpr(value))

            case .memberAssignment(let target, let member, let value):
                return .memberAssignment(
                    target: try convertExpr(target),
                    member: member,
                    value: try convertExpr(value)
                )

            case .ifElse(let cond, let thenBranch, let elseBranch):
                let loweredCond = try convertExpr(cond)
                pushScope()
                let loweredThen = try convertStmts(thenBranch)
                popScope()
                let loweredElse: [LoweredStmt]?
                if let elseBranch {
                    pushScope()
                    loweredElse = try convertStmts(elseBranch)
                    popScope()
                } else {
                    loweredElse = nil
                }
                return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

            case .whileLoop(let cond, let body):
                let loweredCond = try convertExpr(cond)
                pushScope()
                let loweredBody = try convertStmts(body)
                popScope()
                return .whileLoop(cond: loweredCond, body: loweredBody)

            case .forLoop(let varName, let start, let end, let body):
                let loweredStart = try convertExpr(start)
                let loweredEnd = try convertExpr(end)
                let loopType = exprTypes[loweredStart.id] ?? .int64
                pushScope()
                bindVar(varName, type: loopType)
                let loweredBody = try convertStmts(body)
                popScope()
                return .forRangeLoop(
                    varName: varName,
                    start: loweredStart,
                    end: loweredEnd,
                    isInclusive: true,
                    body: loweredBody
                )

            case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
                let loweredStart = try convertExpr(start)
                let loweredEnd = try convertExpr(end)
                let loopType = exprTypes[loweredStart.id] ?? .int64
                pushScope()
                bindVar(varName, type: loopType)
                let loweredBody = try convertStmts(body)
                popScope()
                return .forRangeLoop(
                    varName: varName,
                    start: loweredStart,
                    end: loweredEnd,
                    isInclusive: isInclusive,
                    body: loweredBody
                )

            case .breakStmt:
                return .breakStmt

            case .continueStmt:
                return .continueStmt

            case .funcDecl(let vis, let ann, let isComptime, let name, let typeParams, let params, let returnType, let body, let whereDecls):
                guard typeParams.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered generic function '\(name)'")
                }
                guard whereDecls.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on function '\(name)'")
                }
                let fnType = LilaType.function(
                    params: params.map(\.type),
                    returnType: returnType,
                    effects: ann.effectiveEffects(default: name == "main" ? .all : .none),
                    isPure: ann.isPure
                )
                bindVar(name, type: fnType)
                functions[name] = fnType
                let savedSelf = currentSelfType
                currentSelfType = nil
                pushScope()
                for p in params {
                    bindVar(p.name, type: p.type)
                }
                let loweredBody = try convertStmts(body)
                popScope()
                currentSelfType = savedSelf
                return .funcDecl(
                    visibility: vis,
                    annotations: ann,
                    isComptime: isComptime,
                    name: name,
                    params: params,
                    returnType: returnType,
                    body: loweredBody
                )

            case .returnStmt(let expr):
                return .returnStmt(try expr.map { try convertExpr($0) })

            case .block(let body):
                pushScope()
                let loweredBody = try convertStmts(body)
                popScope()
                return .block(loweredBody)

            case .comptimeBlock(let body):
                guard allowComptimeNodes else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered statement '\(stmt)'")
                }
                pushScope()
                let loweredBody = try convertStmts(body)
                popScope()
                return .comptimeBlock(loweredBody)

            case .structDecl(let vis, let isLocal, let name, let typeParams, _, let fields, let deinitBody):
                guard typeParams.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered generic struct '\(name)'")
                }
                structFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
                let loweredDeinit: [LoweredStmt]?
                if let deinitBody {
                    let savedSelf = currentSelfType
                    currentSelfType = .custom(name)
                    pushScope()
                    for f in fields {
                        bindVar(f.name, type: f.type)
                    }
                    loweredDeinit = try convertStmts(deinitBody)
                    popScope()
                    currentSelfType = savedSelf
                } else {
                    loweredDeinit = nil
                }
                return .structDecl(
                    visibility: vis,
                    isLocal: isLocal,
                    name: name,
                    fields: fields,
                    deinitBody: loweredDeinit
                )

            case .unionDecl(let vis, let ann, let name, let typeParams, _, let variants, _, let methods, let operators):
                guard typeParams.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered generic union '\(name)'")
                }
                guard operators.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered operators on union '\(name)'")
                }
                unionVariants[name] = Dictionary(uniqueKeysWithValues: variants.map { ($0.name, $0.fields) })
                unionMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
                let savedSelf = currentSelfType
                currentSelfType = .custom(name)
                let loweredMethods = try methods.map { try convertObjectMethod($0) }
                currentSelfType = savedSelf
                return .unionDecl(
                    visibility: vis,
                    annotations: ann,
                    name: name,
                    variants: variants,
                    methods: loweredMethods
                )

            case .objectDecl(
                let vis, let ann, let isSync, let isIso, let isLocal, let name, let typeParams, _, _,
                let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls
            ):
                guard typeParams.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered generic object '\(name)'")
                }
                guard operators.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered operators on object '\(name)'")
                }
                guard whereDecls.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on object '\(name)'")
                }
                objectFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
                objectMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
                objectIsSynchronized[name] = isSync

                let savedSelf = currentSelfType
                currentSelfType = isSync ? .pointer(.sync(isMutable: true), .custom(name)) : .custom(name)
                let loweredFields = try fields.map { f -> LoweredObjectField in
                    let loweredDef = try f.defaultValue.map { try convertExpr($0) }
                    return LoweredObjectField(
                        visibility: f.visibility,
                        isMutable: f.isMutable,
                        name: f.name,
                        type: f.type,
                        defaultValue: loweredDef,
                        docComment: f.docComment
                    )
                }
                let loweredInit: LoweredObjectInit?
                if let initializer {
                    guard initializer.whereDecls.isEmpty else {
                        throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on '\(name).init'")
                    }
                    pushScope()
                    for p in initializer.params {
                        bindVar(p.name, type: p.type)
                    }
                    let initBody = try convertStmts(initializer.body)
                    popScope()
                    loweredInit = LoweredObjectInit(
                        annotations: initializer.annotations,
                        visibility: initializer.visibility,
                        params: initializer.params,
                        body: initBody,
                        docComment: initializer.docComment
                    )
                } else {
                    loweredInit = nil
                }
                let loweredDeinit: LoweredObjectDeinit?
                if let deinitDecl {
                    guard deinitDecl.whereDecls.isEmpty else {
                        throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on '\(name).deinit'")
                    }
                    pushScope()
                    let deinitBody = try convertStmts(deinitDecl.body)
                    popScope()
                    loweredDeinit = LoweredObjectDeinit(annotations: deinitDecl.annotations, body: deinitBody)
                } else {
                    loweredDeinit = nil
                }
                let loweredMethods = try methods.map { try convertObjectMethod($0) }
                currentSelfType = savedSelf
                return .objectDecl(
                    visibility: vis,
                    annotations: ann,
                    isSynchronized: isSync,
                    isIsolated: isIso,
                    isLocal: isLocal,
                    name: name,
                    fields: loweredFields,
                    initializer: loweredInit,
                    deinitDecl: loweredDeinit,
                    methods: loweredMethods
                )

            case .matchStmt(let subject, let arms):
                let loweredSubject = try convertExpr(subject)
                let subjectType = exprTypes[loweredSubject.id] ?? .void
                var loweredArms: [LoweredMatchArm] = []
                loweredArms.reserveCapacity(arms.count)
                for arm in arms {
                    pushScope()
                    bindPattern(arm.pattern, subjectType: subjectType, borrowed: arm.borrowedBindings)
                    let loweredGuard = try arm.guardExpr.map { try convertExpr($0) }
                    let loweredBody = try convertStmts(arm.body)
                    popScope()
                    loweredArms.append(LoweredMatchArm(
                        pattern: arm.pattern,
                        guardExpr: loweredGuard,
                        body: loweredBody,
                        borrowedBindings: arm.borrowedBindings
                    ))
                }
                return .matchStmt(subject: loweredSubject, arms: loweredArms)

            case .expr(let expr):
                return .expr(try convertExpr(expr))

            case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
                 .subscriptAssignment, .forEachLoop, .newtypeDecl, .aliasDecl, .aliasTypeDecl,
                 .genericAliasDecl, .typespecDecl, .closureDecl, .stmtWithWhere:
                throw LilaIRLowererError.unsupportedConstruct("unlowered statement '\(stmt)'")
            }
        }

        private mutating func convertObjectMethod(_ method: LilaObjectMethod) throws -> LoweredObjectMethod {
            guard method.whereDecls.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on method '\(method.name)'")
            }
            pushScope()
            for p in method.params {
                bindVar(p.name, type: p.type)
            }
            let body = try convertStmts(method.body)
            popScope()
            return LoweredObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                isMutating: method.isMutating,
                name: method.name,
                params: method.params,
                returnType: method.returnType,
                body: body,
                docComment: method.docComment
            )
        }

        mutating func convertExpr(_ expr: LilaExpr) throws -> LoweredExpr {
            switch expr {
            case .intLiteral(let s):
                return allocExpr(.intLiteral(s), type: .int64)
            case .floatLiteral(let s):
                return allocExpr(.floatLiteral(s), type: .float64)
            case .int8(let v):
                return allocExpr(.int8(v), type: .int8)
            case .int16(let v):
                return allocExpr(.int16(v), type: .int16)
            case .int32(let v):
                return allocExpr(.int32(v), type: .int32)
            case .int64(let v):
                return allocExpr(.int64(v), type: .int64)
            case .uint8(let v):
                return allocExpr(.uint8(v), type: .uint8)
            case .uint16(let v):
                return allocExpr(.uint16(v), type: .uint16)
            case .uint32(let v):
                return allocExpr(.uint32(v), type: .uint32)
            case .uint64(let v):
                return allocExpr(.uint64(v), type: .uint64)
            case .float32(let v):
                return allocExpr(.float32(v), type: .float32)
            case .float64(let v):
                return allocExpr(.float64(v), type: .float64)
            case .numericConvert(let target, let inner):
                let loweredInner = try convertExpr(inner)
                return allocExpr(.numericConvert(target: target, expr: loweredInner), type: target)
            case .string(let s):
                return allocExpr(.string(s), type: .string)
            case .boolean(let b):
                return allocExpr(.boolean(b), type: .bool)

            case .variable(let name):
                let varType = lookupVar(name) ?? functions[name] ?? .void
                return allocExpr(.variable(name), type: varType)

            case .functionRef(let canonical):
                let fnType = functions[canonical] ?? .function(params: [], returnType: .void)
                return allocExpr(.functionRef(canonical), type: fnType)

            case .selfRef:
                return allocExpr(.selfRef, type: currentSelfType ?? .void)

            case .unary(let op, let inner):
                let loweredInner = try convertExpr(inner)
                let resType: LilaType = (op == .not) ? .bool : (exprTypes[loweredInner.id] ?? .void)
                return allocExpr(.unary(op: op, expr: loweredInner), type: resType)

            case .binary(let op, let lhs, let rhs):
                let loweredLhs = try convertExpr(lhs)
                let loweredRhs = try convertExpr(rhs)
                let resType: LilaType
                switch op {
                case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual,
                     .logicalAnd, .logicalOr, .logicalXor:
                    resType = .bool
                case .concat:
                    resType = .string
                default:
                    resType = exprTypes[loweredLhs.id] ?? .void
                }
                return allocExpr(.binary(op: op, lhs: loweredLhs, rhs: loweredRhs), type: resType)

            case .call(let name, let args):
                let loweredArgs = try args.map {
                    LoweredCallArg(label: $0.label, marker: $0.marker, expr: try convertExpr($0.expr))
                }
                let resType: LilaType
                if structFields[name] != nil {
                    resType = .custom(name)
                } else if objectFields[name] != nil {
                    resType = (objectIsSynchronized[name] == true)
                        ? .pointer(.sync(isMutable: true), .custom(name))
                        : .custom(name)
                } else if case .function(_, let ret, _, _) = (lookupVar(name) ?? functions[name]) {
                    resType = ret
                } else {
                    resType = .void
                }
                return allocExpr(.call(name: name, args: loweredArgs), type: resType)

            case .memberAccess(let target, let member):
                let loweredTarget = try convertExpr(target)
                let targetType = exprTypes[loweredTarget.id] ?? .void
                let fieldType: LilaType
                if let typeName = unwrappedNominalName(of: targetType) {
                    fieldType = objectFields[typeName]?[member] ?? structFields[typeName]?[member] ?? .void
                } else {
                    fieldType = .void
                }
                return allocExpr(.memberAccess(target: loweredTarget, member: member), type: fieldType)

            case .methodCall(let target, let method, let args):
                let loweredTarget = try convertExpr(target)
                let loweredArgs = try args.map {
                    LoweredCallArg(label: $0.label, marker: $0.marker, expr: try convertExpr($0.expr))
                }
                let targetType = exprTypes[loweredTarget.id] ?? .void
                let resType: LilaType
                if case .reflectDescriptor = targetType {
                    resType = reflectMethodType(method)
                } else if let typeName = unwrappedNominalName(of: targetType) {
                    resType = objectMethods[typeName]?[method] ?? unionMethods[typeName]?[method] ?? .void
                } else {
                    resType = .void
                }
                return allocExpr(.methodCall(target: loweredTarget, method: method, args: loweredArgs), type: resType)

            case .callValue(let callee, let args):
                let loweredCallee = try convertExpr(callee)
                let loweredArgs = try args.map {
                    LoweredCallArg(label: $0.label, marker: $0.marker, expr: try convertExpr($0.expr))
                }
                let rawCalleeType = exprTypes[loweredCallee.id] ?? .void
                let fnType = rawCalleeType.pointeeType ?? rawCalleeType
                let resType: LilaType
                if case .function(_, let ret, _, _) = fnType {
                    resType = ret
                } else {
                    resType = .void
                }
                return allocExpr(.callValue(callee: loweredCallee, args: loweredArgs), type: resType)

            case .constructUnion(let typeName, let variant, let args):
                let loweredArgs = try args.map {
                    LoweredCallArg(label: $0.label, marker: $0.marker, expr: try convertExpr($0.expr))
                }
                return allocExpr(
                    .constructUnion(typeName: typeName, variant: variant, args: loweredArgs),
                    type: .custom(typeName)
                )

            case .intrinsicCall(let name, let typeArgs, let args):
                let loweredArgs = try args.map { try convertExpr($0) }
                let resType = intrinsicReturnType(name: name, typeArgs: typeArgs)
                return allocExpr(.intrinsicCall(name: name, typeArgs: typeArgs, args: loweredArgs), type: resType)

            case .constructBuffer(let elements, let capacity):
                let loweredElems = try elements.map { try convertExpr($0) }
                let elemType = loweredElems.first.flatMap { exprTypes[$0.id] } ?? .void
                return allocExpr(
                    .constructBuffer(elements: loweredElems, capacity: capacity),
                    type: .buffer(elemType)
                )

            case .constructObjectDirect(let typeName, let fields):
                let loweredFields = try fields.map {
                    LoweredFieldInit(name: $0.name, expr: try convertExpr($0.expr))
                }
                return allocExpr(.constructObjectDirect(typeName: typeName, fields: loweredFields), type: .custom(typeName))

            case .comptimeExpr(let inner):
                guard allowComptimeNodes else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered AST expression '\(expr)'")
                }
                let loweredInner = try convertExpr(inner)
                let t = exprTypes[loweredInner.id] ?? .void
                return allocExpr(.comptimeExpr(loweredInner), type: t)

            case .compileError(let msg):
                let loweredMsg = try convertExpr(msg)
                return allocExpr(.compileError(loweredMsg), type: .void)

            case .reflectCall(let method, let targetType, let args):
                let loweredArgs = try args.map { try convertExpr($0) }
                return allocExpr(
                    .reflectCall(method: method, targetType: targetType, args: loweredArgs),
                    type: reflectCallReturnType(method)
                )

            case .take(let inner):
                let loweredInner = try convertExpr(inner)
                return allocExpr(.take(loweredInner), type: exprTypes[loweredInner.id] ?? .void)

            case .mutBorrow(let inner):
                let loweredInner = try convertExpr(inner)
                let innerType = exprTypes[loweredInner.id] ?? .void
                return allocExpr(.mutBorrow(loweredInner), type: .pointer(.local(isMutable: true), innerType))

            case .allocPointer(let kind, let value):
                let loweredVal = try convertExpr(value)
                let valType = exprTypes[loweredVal.id] ?? .void
                return allocExpr(.allocPointer(kind: kind, value: loweredVal), type: .pointer(kind, valType))

            case .convertPointer(let kind, let inner):
                let loweredInner = try convertExpr(inner)
                let innerType = exprTypes[loweredInner.id] ?? .void
                return allocExpr(
                    .convertPointer(kind: kind, expr: loweredInner),
                    type: .pointer(kind, innerType.pointeeType ?? innerType)
                )

            case .createInvocation(let fnName, let args, let movedVars):
                let loweredArgs = try args.map { try convertExpr($0) }
                let resType: LilaType
                if case .function(_, let ret, let eff, let isPure) = (lookupVar(fnName) ?? functions[fnName]) {
                    resType = .invocation(returnType: ret, effects: eff, isPure: isPure)
                } else {
                    resType = .invocation(returnType: .void)
                }
                return allocExpr(
                    .createInvocation(functionName: fnName, args: loweredArgs, movedVars: movedVars),
                    type: resType
                )

            case .tryExpr(let inner, let targetResultType):
                let loweredInner = try convertExpr(inner)
                let innerType = exprTypes[loweredInner.id] ?? .void
                let okType: LilaType
                if let uName = unwrappedNominalName(of: innerType),
                   let okVariant = unionVariants[uName]?["Ok"],
                   let firstField = okVariant.first {
                    okType = firstField.type
                } else {
                    okType = .void
                }
                return allocExpr(.tryExpr(loweredInner, targetResultType: targetResultType), type: okType)

            case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
                var loweredCaps: [LoweredClosureCapture] = []
                loweredCaps.reserveCapacity(captures.count)
                for cap in captures {
                    loweredCaps.append(LoweredClosureCapture(
                        name: cap.name,
                        type: cap.type,
                        initExpr: try convertExpr(cap.initExpr),
                        isOwnedMove: cap.isOwnedMove
                    ))
                }
                let savedSelf = currentSelfType
                currentSelfType = nil
                pushScope()
                for cap in captures {
                    bindVar(cap.name, type: cap.type)
                }
                for p in params {
                    bindVar(p.name, type: p.type)
                }
                let loweredBody = try convertStmts(body)
                popScope()
                currentSelfType = savedSelf
                let fnType = LilaType.function(
                    params: params.map(\.type),
                    returnType: ret,
                    effects: ann.effectiveEffects(default: .none),
                    isPure: ann.isPure
                )
                return allocExpr(
                    .loweredClosure(
                        name: name,
                        annotations: ann,
                        captures: loweredCaps,
                        params: params,
                        returnType: ret,
                        body: loweredBody
                    ),
                    type: fnType
                )

            case .optionalTake(let target, let unionType):
                let loweredTarget = try convertExpr(target)
                return allocExpr(.optionalTake(target: loweredTarget, unionType: unionType), type: unionType)

            case .matchExpr(let subject, let arms):
                let loweredSubject = try convertExpr(subject)
                let subjectType = exprTypes[loweredSubject.id] ?? .void
                var loweredArms: [LoweredMatchExprArm] = []
                loweredArms.reserveCapacity(arms.count)
                var resultType: LilaType = .void
                for arm in arms {
                    pushScope()
                    bindPattern(arm.pattern, subjectType: subjectType, borrowed: arm.borrowedBindings)
                    let loweredGuard = try arm.guardExpr.map { try convertExpr($0) }
                    let loweredStmts = try convertStmts(arm.statements)
                    let loweredVal = try arm.valueExpr.map { try convertExpr($0) }
                    popScope()
                    if let loweredVal, !isDiverging(loweredVal.kind), let t = exprTypes[loweredVal.id], t != .void {
                        resultType = t
                    }
                    loweredArms.append(LoweredMatchExprArm(
                        pattern: arm.pattern,
                        guardExpr: loweredGuard,
                        statements: loweredStmts,
                        valueExpr: loweredVal,
                        borrowedBindings: arm.borrowedBindings
                    ))
                }
                return allocExpr(.matchExpr(subject: loweredSubject, arms: loweredArms), type: resultType)

            case .closureExpr:
                throw LilaIRLowererError.unsupportedConstruct("unlowered closure expression")

            case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr, .rangeSlice,
                 .genericCall, .qualifiedVariant, .variantCandidates, .invocation:
                throw LilaIRLowererError.unsupportedConstruct("unlowered AST expression '\(expr)'")
            }
        }

        private func isDiverging(_ kind: LoweredExprKind) -> Bool {
            switch kind {
            case .compileError:
                return true
            case .intrinsicCall(let n, _, _):
                return n == "__trap"
            case .call(let n, _):
                return n == LilaStdlibNames.assertPanic
            default:
                return false
            }
        }

        private func intrinsicReturnType(name: String, typeArgs: [LilaType]) -> LilaType {
            let elem = typeArgs.first ?? .void
            switch name {
            case "__bufAt": return .pointer(.local(isMutable: false), elem)
            case "__bufAtMut": return .pointer(.local(isMutable: true), elem)
            case "__bufMutDup": return .pointer(.local(isMutable: true), .buffer(elem))
            case "__bufEmpty": return .pointer(.local(isMutable: false), .buffer(elem))
            case "__bufGet", "__bufTake": return elem
            case "__bufAlloc": return .buffer(elem)
            case "__bufLen": return .int64
            case "__threadLaunch": return .threadHandle(returnType: elem)
            case "__threadJoin": return elem
            default: return .void
            }
        }

        private func reflectCallReturnType(_ method: String) -> LilaType {
            switch method {
            case "typeOf", "pointee", "elementType", "underlyingType", "returnType":
                return .reflectDescriptor(.typeInfo)
            case "name", "kind":
                return .string
            case "pointerAccess":
                return .custom("ReflectPointerAccess")
            case "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal",
                 "hasDeinit", "isFrozen", "isUnion", "isNewtype",
                 "isFunction", "isPointer", "isArray", "isInvocation", "isThreadHandle",
                 "isVoid", "isConcrete", "isPointerMutable", "isPure",
                 "hasAnnotation", "hasSideEffect", "callerPermitsSideEffect":
                return .bool
            case "fields":
                return .custom(LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.fieldInfo)])))
            case "variants":
                return .custom(LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.variantInfo)])))
            case "params", "args":
                return .custom(LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.paramInfo)])))
            case "getFuncSideEffects", "getObjSideEffects", "annotations", "sideEffects", "callerSideEffects":
                return .custom(LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.string])))
            default:
                return .void
            }
        }

        private func reflectMethodType(_ method: String) -> LilaType {
            switch method {
            case "name", "typeName", "fieldName", "fieldType", "access":
                return .string
            case "type", "fieldTypeHandle":
                return .reflectDescriptor(.typeInfo)
            case "fieldCount":
                return .int64
            case "isMutable", "isPublic", "isIsolated", "isTransferred":
                return .bool
            default:
                return .void
            }
        }
    }
}
