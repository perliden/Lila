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
            exprSpans: result.exprSpans,
            mainName: mainName,
            mainReturnType: mainReturnType,
            callableStructTargets: extractCallableStructTargets(from: typeEnv)
        )
    }

    public static func extractCallableStructTargets(from typeEnv: LilaTypeEnv?) -> [String: LoweredCallableStructTarget] {
        guard let typeEnv else { return [:] }
        var targets: [String: LoweredCallableStructTarget] = [:]
        for (name, def) in typeEnv.instantiatedStructs {
            if let info = def.callableInfo {
                targets[name] = LoweredCallableStructTarget(
                    funcName: info.callTargetCanonicalName,
                    takesSelf: info.takesSelf,
                    tier: info.tier
                )
            }
        }
        return targets
    }

    public static func lowerStatements(
        _ statements: [LilaStmt],
        typeEnv: LilaTypeEnv? = nil,
        existingModule: IRModule? = nil,
        allowComptimeNodes: Bool = false,
        startingExprID: Int = 0,
        explicitSyntaxNodes: [SyntaxSpanNode]? = nil
    ) throws -> (statements: [LoweredStmt], exprTypes: CheckedExprTypeTable, exprSpans: CheckedExprSpanTable, nextExprID: Int) {
        var builder = Builder(
            typeEnv: typeEnv,
            existingModule: existingModule,
            allowComptimeNodes: allowComptimeNodes,
            nextExprID: startingExprID,
            explicitSyntaxNodes: explicitSyntaxNodes
        )
        builder.seedDecls(from: statements)
        let lowered = try builder.convertStmts(statements, isTopLevel: true)
        return (lowered, builder.exprTypes, builder.exprSpans, builder.nextExprID)
    }

    public static func lowerExpr(
        _ expr: LilaExpr,
        typeEnv: LilaTypeEnv? = nil,
        existingModule: IRModule? = nil,
        allowComptimeNodes: Bool = true,
        startingExprID: Int = 0,
        explicitSyntaxNodes: [SyntaxSpanNode]? = nil
    ) throws -> (expr: LoweredExpr, exprTypes: CheckedExprTypeTable, exprSpans: CheckedExprSpanTable, nextExprID: Int) {
        var builder = Builder(
            typeEnv: typeEnv,
            existingModule: existingModule,
            allowComptimeNodes: allowComptimeNodes,
            nextExprID: startingExprID,
            explicitSyntaxNodes: explicitSyntaxNodes
        )
        let lowered = try builder.convertExpr(expr)
        return (lowered, builder.exprTypes, builder.exprSpans, builder.nextExprID)
    }

    private struct Builder {
        let typeEnv: LilaTypeEnv?
        let allowComptimeNodes: Bool
        var exprTypes = CheckedExprTypeTable()
        var exprSpans = CheckedExprSpanTable()
        var syntaxNodesByStatementSpan = LilaOverlayDictionary<SourceSpan, [SyntaxSpanNode]>()
        var declSpans = LilaOverlayDictionary<String, SourceSpan>()
        var syntaxContext: DiagnosticSyntaxContext? = nil
        let explicitSyntaxNodes: [SyntaxSpanNode]?
        var nextExprID: Int

        var structFields: [String: [String: LilaType]] = [:]
        var objectFields: [String: [String: LilaType]] = [:]
        var objectMethods: [String: [String: LilaType]] = [:]
        var objectIsSynchronized: [String: Bool] = [:]
        var unionVariants: [String: [String: [LilaStructField]]] = [:]
        var unionMethods: [String: [String: LilaType]] = [:]
        var functions: [String: LilaType] = [:]
        /// Lexical scope stack; `scopes[0]` holds globals and is never popped.
        var scopes: [[String: LilaType]] = [[:]]
        private struct DeclSnapshot {
            let function: LilaType?
            let structFields: [String: LilaType]?
            let objectFields: [String: LilaType]?
            let objectMethods: [String: LilaType]?
            let objectIsSynchronized: Bool?
            let unionVariants: [String: [LilaStructField]]?
            let unionMethods: [String: LilaType]?
        }
        /// Undo records for nominal/function declarations made in each lexical scope.
        private var declUndoStack: [[(name: String, previous: DeclSnapshot)]] = [[]]
        var currentSelfType: LilaType? = nil

        init(
            typeEnv: LilaTypeEnv?,
            existingModule: IRModule?,
            allowComptimeNodes: Bool,
            nextExprID: Int,
            explicitSyntaxNodes: [SyntaxSpanNode]? = nil
        ) {
            self.typeEnv = typeEnv
            self.allowComptimeNodes = allowComptimeNodes
            self.nextExprID = nextExprID
            self.explicitSyntaxNodes = explicitSyntaxNodes
            if let tree = typeEnv?.moduleTree {
                self.syntaxNodesByStatementSpan = tree.syntaxNodesByStatementSpan
                self.declSpans = tree.declSpans
            }
            if let explicitSyntaxNodes, !explicitSyntaxNodes.isEmpty {
                self.syntaxContext = DiagnosticSyntaxContext(rootSpan: nil, nodes: explicitSyntaxNodes)
            }

            if let mod = existingModule {
                for s in mod.structs {
                    structFields[s.name] = Dictionary(uniqueKeysWithValues: s.fields.map { ($0.name, $0.type.toLilaType()) })
                }
                for o in mod.objects {
                    objectFields[o.name] = Dictionary(uniqueKeysWithValues: o.fields.map { ($0.name, $0.type.toLilaType()) })
                    objectIsSynchronized[o.name] = o.isSynchronized
                    var mMap: [String: LilaType] = [:]
                    for mEntry in o.methods {
                        mMap[mEntry.name] = mEntry.returnType.toLilaType()
                    }
                    objectMethods[o.name] = mMap
                }
                for u in mod.unions {
                    var vMap: [String: [LilaStructField]] = [:]
                    for v in u.variants {
                        vMap[v.name] = v.fields.map { LilaStructField(name: $0.name, type: $0.type.toLilaType()) }
                    }
                    unionVariants[u.name] = vMap
                    var mMap: [String: LilaType] = [:]
                    for mEntry in u.methods {
                        mMap[mEntry.name] = mEntry.returnType.toLilaType()
                    }
                    unionMethods[u.name] = mMap
                }
                for fn in mod.functions {
                    functions[fn.name] = .function(
                        params: fn.params.map { LilaFunctionParam(type: $0.type.toLilaType(), isTake: $0.isTake) },
                        returnType: fn.returnType.toLilaType(),
                        effects: fn.effects.lilaEffectSet
                    )
                }
                for g in mod.globals {
                    scopes[0][g.name] = g.type.toLilaType()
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
                    bindStaticConstantVars(
                        obj.staticMethods,
                        ownerCallGraphID: obj.callGraphID,
                        env: env
                    )
                }
                for (name, u) in env.instantiatedUnions {
                    unionVariants[name] = Dictionary(uniqueKeysWithValues: u.variants.map { ($0.name, $0.fields) })
                    unionMethods[name] = u.methods.mapValues(\.returnType)
                    bindStaticConstantVars(
                        u.staticMethods,
                        ownerCallGraphID: u.callGraphID,
                        env: env
                    )
                }
                for (name, obj) in env.localNominalObjects {
                    objectFields[name] = Dictionary(uniqueKeysWithValues: obj.fields.map { ($0.name, $0.type) })
                    objectIsSynchronized[name] = obj.isSynchronized
                    objectMethods[name] = obj.methods.mapValues(\.returnType)
                }
                for (name, u) in env.localNominalUnions {
                    unionVariants[name] = Dictionary(uniqueKeysWithValues: u.variants.map { ($0.name, $0.fields) })
                    unionMethods[name] = u.methods.mapValues(\.returnType)
                }
                for (name, sig) in env.instantiatedFunctions {
                    functions[name] = .function(
                        params: sig.params.map { LilaFunctionParam(type: env.eraseToRuntimeType($0.type), isTake: $0.isTake) },
                        returnType: env.eraseToRuntimeType(sig.returnType),
                        effects: sig.annotations.effectiveEffects(default: .unannotatedDefault)
                    )
                }
                for (name, sig) in env.methodReferenceSignatures {
                    functions[name] = .function(
                        params: sig.params.map { LilaFunctionParam(type: env.eraseToRuntimeType($0.type), isTake: $0.isTake) },
                        returnType: env.eraseToRuntimeType(sig.returnType),
                        effects: sig.annotations.effectiveEffects(default: .unannotatedDefault)
                    )
                }
                for (name, sig) in env.comptimeFunctions {
                    functions[name] = .function(
                        params: sig.params.map { LilaFunctionParam(type: env.eraseToRuntimeType($0.type), isTake: $0.isTake) },
                        returnType: env.eraseToRuntimeType(sig.returnType),
                        effects: sig.annotations.effectiveEffects(default: .unannotatedDefault)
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
                        bindStaticConstantVars(
                            obj.staticMethods,
                            ownerCallGraphID: obj.callGraphID,
                            env: env
                        )
                    }
                    for (name, u) in top.unions where u.typeParams.isEmpty {
                        unionVariants[name] = Dictionary(uniqueKeysWithValues: u.variants.map { ($0.name, $0.fields) })
                        unionMethods[name] = u.methods.mapValues(\.returnType)
                        bindStaticConstantVars(
                            u.staticMethods,
                            ownerCallGraphID: u.callGraphID,
                            env: env
                        )
                    }
                    for (_, sig) in top.functions where sig.typeParams.isEmpty {
                        functions[sig.canonicalName] = .function(
                            params: sig.params.map { LilaFunctionParam(type: env.eraseToRuntimeType($0.type), isTake: $0.isTake) },
                            returnType: env.eraseToRuntimeType(sig.returnType),
                            effects: sig.annotations.effectiveEffects(default: sig.canonicalName == "main" ? .all : .unannotatedDefault)
                        )
                    }
                    for (name, binding) in top.variables {
                        scopes[0][name] = env.eraseToRuntimeType(binding.type)
                    }
                }
            }
        }

        /// Seeds forward-declaration tables from declarations directly in `stmts`.
        /// Nested blocks/functions are never scanned here; each lexical scope seeds its own
        /// direct declarations when entered, and `popScope` restores shadowed entries.
        mutating func seedDecls(from stmts: [LilaStmt]) {
            for stmt in stmts {
                seedDirectDecl(stmt)
            }
        }

        private mutating func seedDirectDecl(_ stmt: LilaStmt) {
            switch stmt {
            case .structDecl(_, _, let name, let typeParams, _, let fields, _):
                if typeParams.isEmpty {
                    declareStruct(name, fields: fields)
                }
            case .unionDecl(_, _, let name, let typeParams, _, let variants, _, let methods, _):
                if typeParams.isEmpty {
                    declareUnion(name, variants: variants, methods: methods)
                }
            case .objectDecl(
                _, _, let isSynchronized, _, _, let name, let typeParams, _, _,
                let fields, _, _, let methods, _, _
            ):
                if typeParams.isEmpty {
                    declareObject(
                        name,
                        isSynchronized: isSynchronized,
                        fields: fields,
                        methods: methods
                    )
                }
            case .funcDecl(_, let annotations, _, let name, let typeParams, let params, let ret, _, _, _):
                if typeParams.isEmpty {
                    declareFunction(name, type: .function(
                        params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                        returnType: ret,
                        effects: annotations.effectiveEffects(default: name == "main" ? .all : .unannotatedDefault)
                    ))
                }
            case .documented(_, let inner):
                seedDirectDecl(inner)
            case .allowWarnings(let payload):
                seedDirectDecl(payload.stmt)
            case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
                 .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
                 .returnStmt, .block, .matchStmt, .newtypeDecl, .aliasDecl,
                 .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .comptimeBlock,
                 .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                break
            }
        }

        private func snapshotDecl(named name: String) -> DeclSnapshot {
            DeclSnapshot(
                function: functions[name],
                structFields: structFields[name],
                objectFields: objectFields[name],
                objectMethods: objectMethods[name],
                objectIsSynchronized: objectIsSynchronized[name],
                unionVariants: unionVariants[name],
                unionMethods: unionMethods[name]
            )
        }

        private mutating func restoreDecl(_ snapshot: DeclSnapshot, named name: String) {
            if let value = snapshot.function { functions[name] = value } else { functions.removeValue(forKey: name) }
            if let value = snapshot.structFields { structFields[name] = value } else { structFields.removeValue(forKey: name) }
            if let value = snapshot.objectFields { objectFields[name] = value } else { objectFields.removeValue(forKey: name) }
            if let value = snapshot.objectMethods { objectMethods[name] = value } else { objectMethods.removeValue(forKey: name) }
            if let value = snapshot.objectIsSynchronized { objectIsSynchronized[name] = value } else { objectIsSynchronized.removeValue(forKey: name) }
            if let value = snapshot.unionVariants { unionVariants[name] = value } else { unionVariants.removeValue(forKey: name) }
            if let value = snapshot.unionMethods { unionMethods[name] = value } else { unionMethods.removeValue(forKey: name) }
        }

        private mutating func beginDeclare(_ name: String) {
            if declUndoStack.count > 1 {
                let snapshot = snapshotDecl(named: name)
                declUndoStack[declUndoStack.count - 1].append((name: name, previous: snapshot))
            }
            functions.removeValue(forKey: name)
            structFields.removeValue(forKey: name)
            objectFields.removeValue(forKey: name)
            objectMethods.removeValue(forKey: name)
            objectIsSynchronized.removeValue(forKey: name)
            unionVariants.removeValue(forKey: name)
            unionMethods.removeValue(forKey: name)
        }

        private mutating func declareFunction(_ name: String, type: LilaType) {
            beginDeclare(name)
            functions[name] = type
        }

        private mutating func declareStruct(_ name: String, fields: [LilaStructField]) {
            beginDeclare(name)
            structFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
        }

        private mutating func declareUnion(
            _ name: String,
            variants: [LilaUnionVariant],
            methods: [LilaObjectMethod]
        ) {
            beginDeclare(name)
            unionVariants[name] = Dictionary(uniqueKeysWithValues: variants.map { ($0.name, $0.fields) })
            unionMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
            for method in methods where method.isStatic {
                if method.isStaticConstant {
                    let canonical = LilaTypeChecker.staticConstantCanonicalName(
                        ownerCallGraphID: name,
                        member: method.name
                    )
                    scopes[scopes.count - 1][canonical] = method.returnType
                } else {
                    let canonical = LilaTypeChecker.staticFunctionCanonicalName(
                        ownerCallGraphID: name,
                        member: method.name
                    )
                    functions[canonical] = .function(
                        params: method.params.map {
                            LilaFunctionParam(type: $0.type, isTake: $0.isTake)
                        },
                        returnType: method.returnType,
                        effects: method.annotations.effectiveEffects(default: .unannotatedDefault)
                    )
                }
            }
        }

        private mutating func declareObject(
            _ name: String,
            isSynchronized: Bool,
            fields: [LilaObjectField],
            methods: [LilaObjectMethod]
        ) {
            beginDeclare(name)
            objectFields[name] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.type) })
            objectMethods[name] = Dictionary(uniqueKeysWithValues: methods.map { ($0.name, $0.returnType) })
            objectIsSynchronized[name] = isSynchronized
            for method in methods where method.isStatic {
                if method.isStaticConstant {
                    let canonical = LilaTypeChecker.staticConstantCanonicalName(
                        ownerCallGraphID: name,
                        member: method.name
                    )
                    scopes[scopes.count - 1][canonical] = method.returnType
                } else {
                    let canonical = LilaTypeChecker.staticFunctionCanonicalName(
                        ownerCallGraphID: name,
                        member: method.name
                    )
                    functions[canonical] = .function(
                        params: method.params.map {
                            LilaFunctionParam(type: $0.type, isTake: $0.isTake)
                        },
                        returnType: method.returnType,
                        effects: method.annotations.effectiveEffects(default: .unannotatedDefault)
                    )
                }
            }
        }

        private mutating func bindStaticConstantVars(
            _ methods: [String: LilaObjectMethod],
            ownerCallGraphID: String,
            env: LilaTypeEnv
        ) {
            for (_, method) in methods where method.isStaticConstant {
                let canonical = LilaTypeChecker.staticConstantCanonicalName(
                    ownerCallGraphID: ownerCallGraphID,
                    member: method.name
                )
                scopes[0][canonical] = env.eraseToRuntimeType(method.returnType)
            }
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
            declUndoStack.append([])
        }

        private mutating func popScope() {
            scopes.removeLast()
            let undos = declUndoStack.removeLast()
            for undo in undos.reversed() {
                restoreDecl(undo.previous, named: undo.name)
            }
        }

        private mutating func bindVar(_ name: String, type: LilaType) {
            scopes[scopes.count - 1][name] = type
        }

        private mutating func bindPattern(_ pattern: LilaPattern, subjectType: LilaType, borrowed: [String: LilaType]) {
            switch pattern {
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            case .identifier(let n), .binding(let n), .mutableBinding(let n):
                bindVar(n, type: borrowed[n] ?? subjectType)
            case .variant(let typeName, let variantName, let subs):
                let uName = typeName ?? unwrappedNominalName(of: subjectType)
                let fieldTypes = uName.flatMap { unionVariants[$0]?[variantName] } ?? []
                for (idx, sub) in subs.enumerated() {
                    let subType = idx < fieldTypes.count ? fieldTypes[idx].type : .void
                    bindPattern(sub, subjectType: subType, borrowed: borrowed)
                }
            case .tuple(let subs):
                var base = subjectType
                while let pointee = base.pointeeType {
                    if case .localComposite(let inner) = pointee {
                        base = inner
                    } else {
                        base = pointee
                    }
                }
                if case .localComposite(let inner) = base { base = inner }
                let elementTypes: [LilaType]
                if case .tuple(let elems) = base {
                    elementTypes = elems
                } else {
                    elementTypes = []
                }
                for (idx, sub) in subs.enumerated() {
                    let subType = idx < elementTypes.count ? elementTypes[idx] : .void
                    bindPattern(sub, subjectType: subType, borrowed: borrowed)
                }
            }
        }

        private struct ScopeBinding {
            let name: String
            let type: LilaType
        }

        /// Converts `stmts` inside a fresh lexical scope after binding `bindings`.
        /// Always pops the scope, even when conversion throws, so sibling branches
        /// never observe a leaked scope frame.
        private mutating func convertScopedStmts(
            _ stmts: [LilaStmt],
            bindings: [ScopeBinding] = []
        ) throws -> [LoweredStmt] {
            pushScope()
            defer { popScope() }
            for binding in bindings {
                bindVar(binding.name, type: binding.type)
            }
            seedDecls(from: stmts)
            return try convertStmts(stmts)
        }

        /// Converts a function-like body with `currentSelfType` temporarily replaced.
        private mutating func convertFunctionBody(
            _ body: [LilaStmt],
            bindings: [ScopeBinding],
            selfType: LilaType?
        ) throws -> [LoweredStmt] {
            let savedSelf = currentSelfType
            currentSelfType = selfType
            defer { currentSelfType = savedSelf }
            return try convertScopedStmts(body, bindings: bindings)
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

        private mutating func activateSyntaxContext(for stmt: LilaStmt) {
            guard explicitSyntaxNodes == nil else { return }
            guard let name = syntaxDeclarationName(in: stmt),
                  let span = resolveSyntaxDeclarationSpan(name: name, declSpans: declSpans),
                  let nodes = syntaxNodesByStatementSpan[span] else {
                syntaxContext = nil
                return
            }
            syntaxContext = DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
        }

        mutating func convertStmts(_ stmts: [LilaStmt], isTopLevel: Bool = false) throws -> [LoweredStmt] {
            var result: [LoweredStmt] = []
            result.reserveCapacity(stmts.count)
            for stmt in stmts {
                if isTopLevel {
                    activateSyntaxContext(for: stmt)
                }
                result.append(try convertStmt(stmt))
            }
            return result
        }

        mutating func convertStmt(_ stmt: LilaStmt) throws -> LoweredStmt {
            switch stmt {
            case .letDecl(let vis, let name, let type, let value):
                let loweredVal = try convertExpr(value)
                let resolvedType: LilaType
                if let type {
                    resolvedType = type
                } else {
                    resolvedType = try requireExprType(loweredVal.id, context: "binding '\(name)'")
                }
                bindVar(name, type: resolvedType)
                return .letDecl(visibility: vis, name: name, type: resolvedType, value: loweredVal)

            case .letDestructure(let vis, let pattern, let type, let value):
                let loweredVal = try convertExpr(value)
                let sourceType: LilaType
                if let type {
                    sourceType = type
                } else {
                    sourceType = try requireExprType(loweredVal.id, context: "destructuring 'let' value")
                }
                let bindingTypes = try LilaTypeChecker.destructurePatternBindingTypes(
                    pattern: pattern,
                    sourceType: sourceType,
                    env: typeEnv,
                    activeTypeParams: [:]
                )
                for (name, bindingType) in bindingTypes {
                    bindVar(name, type: bindingType)
                }
                return .letDestructure(
                    visibility: vis,
                    pattern: pattern,
                    type: sourceType,
                    value: loweredVal,
                    bindingTypes: bindingTypes
                )

            case .varDecl(let name, let type, let value):
                let loweredVal = try convertExpr(value)
                let resolvedType: LilaType
                if let type {
                    resolvedType = type
                } else {
                    resolvedType = try requireExprType(loweredVal.id, context: "binding '\(name)'")
                }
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

            case .ifElse(let cond, let thenBranch, let elseBranch, _):
                let loweredCond = try convertExpr(cond)
                let loweredThen = try convertScopedStmts(thenBranch)
                let loweredElse = try elseBranch.map { try convertScopedStmts($0) }
                return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

            case .whileLoop(let cond, let body):
                let loweredCond = try convertExpr(cond)
                let loweredBody = try convertScopedStmts(body)
                return .whileLoop(cond: loweredCond, body: loweredBody)

            case .forLoop(let varName, let start, let end, let body):
                return try convertForRangeLoop(
                    varName: varName,
                    start: start,
                    end: end,
                    isInclusive: true,
                    body: body
                )

            case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
                return try convertForRangeLoop(
                    varName: varName,
                    start: start,
                    end: end,
                    isInclusive: isInclusive,
                    body: body
                )

            case .breakStmt:
                return .breakStmt

            case .continueStmt:
                return .continueStmt

            case .funcDecl(let vis, let ann, let isComptime, let name, let typeParams, let params, let returnType, _, let body, let whereDecls):
                return try convertFuncDecl(
                    visibility: vis,
                    annotations: ann,
                    isComptime: isComptime,
                    name: name,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls
                )

            case .returnStmt(let expr):
                return .returnStmt(try expr.map { try convertExpr($0) })

            case .block(let body):
                return .block(try convertScopedStmts(body))

            case .comptimeBlock(let body):
                guard allowComptimeNodes else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered statement '\(stmt)'")
                }
                return .comptimeBlock(try convertScopedStmts(body))

            case .structDecl(let vis, let isLocal, let name, let typeParams, _, let fields, let deinitBody):
                return try convertStructDecl(
                    visibility: vis,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    fields: fields,
                    deinitBody: deinitBody
                )

            case .unionDecl(let vis, let ann, let name, let typeParams, _, let variants, _, let methods, let operators):
                return try convertUnionDecl(
                    visibility: vis,
                    annotations: ann,
                    name: name,
                    typeParams: typeParams,
                    variants: variants,
                    methods: methods,
                    operators: operators
                )

            case .objectDecl(
                let vis, let ann, let isSync, let isIso, let isLocal, let name, let typeParams, _, _,
                let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls
            ):
                return try convertObjectDecl(
                    visibility: vis,
                    annotations: ann,
                    isSynchronized: isSync,
                    isIsolated: isIso,
                    isLocal: isLocal,
                    name: name,
                    typeParams: typeParams,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: operators,
                    whereDecls: whereDecls
                )

            case .matchStmt(let subject, let arms):
                return try convertMatchStmt(subject: subject, arms: arms)

            case .expr(let expr):
                return .expr(try convertExpr(expr))

            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
                 .subscriptAssignment, .forEachLoop, .forEachPatternLoop, .newtypeDecl,
                 .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
                 .closureDecl, .stmtWithWhere, .comptimeIf, .comptimeMatch:
                throw LilaIRLowererError.unsupportedConstruct("unlowered statement '\(stmt)'")
            }
        }

        private mutating func convertForRangeLoop(
            varName: String,
            start: LilaExpr,
            end: LilaExpr,
            isInclusive: Bool,
            body: [LilaStmt]
        ) throws -> LoweredStmt {
            let loweredStart = try convertExpr(start)
            let loweredEnd = try convertExpr(end)
            let loopType = try requireExprType(loweredStart.id, context: "for-range loop start")
            let loweredBody = try convertScopedStmts(
                body,
                bindings: [ScopeBinding(name: varName, type: loopType)]
            )
            return .forRangeLoop(
                varName: varName,
                start: loweredStart,
                end: loweredEnd,
                isInclusive: isInclusive,
                body: loweredBody
            )
        }

        private mutating func convertFuncDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isComptime: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            params: [LilaParam],
            returnType: LilaType,
            body: [LilaStmt],
            whereDecls: [LilaStmt]
        ) throws -> LoweredStmt {
            guard typeParams.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered generic function '\(name)'")
            }
            guard whereDecls.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on function '\(name)'")
            }
            let fnType = LilaType.function(
                params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: returnType,
                effects: annotations.effectiveEffects(default: name == "main" ? .all : .unannotatedDefault)
            )
            bindVar(name, type: fnType)
            declareFunction(name, type: fnType)
            var bodyBindings = params.map { ScopeBinding(name: $0.name, type: $0.type) }
            if name.hasSuffix(".__call"), let env = typeEnv {
                let structName = String(name.dropLast(".__call".count))
                if let structDef = env.instantiatedStructs[structName],
                   let callableInfo = structDef.callableInfo,
                   callableInfo.tier == .once,
                   callableInfo.takesSelf {
                    for field in structDef.fields {
                        bodyBindings.append(ScopeBinding(name: field.name, type: env.eraseToRuntimeType(field.type)))
                    }
                }
            }
            let loweredBody = try convertFunctionBody(
                body,
                bindings: bodyBindings,
                selfType: nil
            )
            return .funcDecl(
                visibility: visibility,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                params: params,
                returnType: returnType,
                body: loweredBody
            )
        }

        private mutating func convertStructDecl(
            visibility: LilaVisibility,
            isLocal: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            fields: [LilaStructField],
            deinitBody: [LilaStmt]?
        ) throws -> LoweredStmt {
            guard typeParams.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered generic struct '\(name)'")
            }
            declareStruct(name, fields: fields)
            let loweredDeinit = try deinitBody.map { body in
                let fieldBindings = fields.map { ScopeBinding(name: $0.name, type: $0.type) }
                return try convertFunctionBody(body, bindings: fieldBindings, selfType: .custom(name))
            }
            return .structDecl(
                visibility: visibility,
                isLocal: isLocal,
                name: name,
                fields: fields,
                deinitBody: loweredDeinit
            )
        }

        private mutating func convertUnionDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            name: String,
            typeParams: [LilaTypeParam],
            variants: [LilaUnionVariant],
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl]
        ) throws -> LoweredStmt {
            guard typeParams.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered generic union '\(name)'")
            }
            guard operators.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered operators on union '\(name)'")
            }
            declareUnion(name, variants: variants, methods: methods)
            let loweredMethods = try convertMethodsWithSelf(methods, selfType: .custom(name))
            return .unionDecl(
                visibility: visibility,
                annotations: annotations,
                name: name,
                variants: variants,
                methods: loweredMethods
            )
        }

        private mutating func convertObjectDecl(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isSynchronized: Bool,
            isIsolated: Bool,
            isLocal: Bool,
            name: String,
            typeParams: [LilaTypeParam],
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            deinitDecl: LilaObjectDeinit?,
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            whereDecls: [LilaStmt]
        ) throws -> LoweredStmt {
            guard typeParams.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered generic object '\(name)'")
            }
            guard operators.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered operators on object '\(name)'")
            }
            guard whereDecls.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on object '\(name)'")
            }
            declareObject(name, isSynchronized: isSynchronized, fields: fields, methods: methods)

            let savedSelf = currentSelfType
            currentSelfType = isSynchronized ? .pointer(.sync(isMutable: true), .custom(name)) : .custom(name)
            defer { currentSelfType = savedSelf }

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
            let loweredInit = try initializer.map { initializer -> LoweredObjectInit in
                guard initializer.whereDecls.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on '\(name).init'")
                }
                let initBody = try convertScopedStmts(
                    initializer.body,
                    bindings: initializer.params.map { ScopeBinding(name: $0.name, type: $0.type) }
                )
                return LoweredObjectInit(
                    annotations: initializer.annotations,
                    visibility: initializer.visibility,
                    params: initializer.params,
                    body: initBody,
                    docComment: initializer.docComment
                )
            }
            let loweredDeinit = try deinitDecl.map { deinitDecl -> LoweredObjectDeinit in
                guard deinitDecl.whereDecls.isEmpty else {
                    throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on '\(name).deinit'")
                }
                let deinitBody = try convertScopedStmts(deinitDecl.body)
                return LoweredObjectDeinit(annotations: deinitDecl.annotations, body: deinitBody)
            }
            let loweredMethods = try methods.map { method in
                if isSynchronized {
                    currentSelfType = .pointer(.sync(isMutable: method.isMutating), .custom(name))
                }
                return try convertObjectMethod(method)
            }
            return .objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods
            )
        }

        private mutating func convertMatchStmt(subject: LilaExpr, arms: [LilaMatchArm]) throws -> LoweredStmt {
            let loweredSubject = try convertExpr(subject)
            let subjectType = try requireExprType(loweredSubject.id, context: "match subject")
            var loweredArms: [LoweredMatchArm] = []
            loweredArms.reserveCapacity(arms.count)
            for arm in arms {
                loweredArms.append(try convertMatchArm(arm, subjectType: subjectType))
            }
            return .matchStmt(subject: loweredSubject, arms: loweredArms)
        }

        private mutating func convertMatchArm(_ arm: LilaMatchArm, subjectType: LilaType) throws -> LoweredMatchArm {
            pushScope()
            defer { popScope() }
            bindPattern(arm.pattern, subjectType: subjectType, borrowed: arm.borrowedBindings)
            let loweredGuard = try arm.guardExpr.map { try convertExpr($0) }
            seedDecls(from: arm.body)
            let loweredBody = try convertStmts(arm.body)
            return LoweredMatchArm(
                pattern: arm.pattern,
                guardExpr: loweredGuard,
                body: loweredBody,
                borrowedBindings: arm.borrowedBindings
            )
        }

        private mutating func convertMethodsWithSelf(
            _ methods: [LilaObjectMethod],
            selfType: LilaType?
        ) throws -> [LoweredObjectMethod] {
            let savedSelf = currentSelfType
            currentSelfType = selfType
            defer { currentSelfType = savedSelf }
            return try methods.map { try convertObjectMethod($0) }
        }

        private mutating func convertObjectMethod(_ method: LilaObjectMethod) throws -> LoweredObjectMethod {
            guard method.whereDecls.isEmpty else {
                throw LilaIRLowererError.unsupportedConstruct("unlowered 'where' clause on method '\(method.name)'")
            }
            let body = try convertScopedStmts(
                method.body,
                bindings: method.params.map { ScopeBinding(name: $0.name, type: $0.type) }
            )
            return LoweredObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                isMutating: method.isMutating,
                isConsuming: method.isConsuming,
                isStatic: method.isStatic,
                isStaticConstant: method.isStaticConstant,
                name: method.name,
                params: method.params,
                returnType: method.returnType,
                body: body,
                docComment: method.docComment
            )
        }

        private func requireExprType(_ id: LoweredExprID, context: String) throws -> LilaType {
            guard let type = exprTypes[id] else {
                throw LilaIRLowererError.invalidState("missing expression type for \(context)")
            }
            return type
        }

        private struct DirectChildSpanCollector: LoweredASTVisitor {
            let spans: CheckedExprSpanTable
            var result: [SourceSpan] = []

            mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool {
                if let span = spans[expr.id] { result.append(span) }
                return false
            }
        }

        mutating func convertExpr(_ expr: LilaExpr) throws -> LoweredExpr {
            var resolvedSpan = syntaxContext?.resolve(expr: expr, consume: true)
            let lowered = try convertExprInner(expr)
            if resolvedSpan == nil {
                var collector = DirectChildSpanCollector(spans: exprSpans)
                try lowered.walkChildren(&collector)
                if let enclosing = syntaxContext?.resolveEnclosing(childSpans: collector.result, consume: true) {
                    resolvedSpan = enclosing
                }
            }
            if let resolvedSpan {
                exprSpans.record(resolvedSpan, for: lowered.id)
            }
            return lowered
        }

        private mutating func convertExprInner(_ expr: LilaExpr) throws -> LoweredExpr {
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
                if let varType = lookupVar(name) ?? functions[name] {
                    return allocExpr(.variable(name), type: varType)
                }
                if let env = typeEnv, let binding = env.lookupVariable(name) {
                    return allocExpr(.variable(name), type: env.eraseToRuntimeType(binding.type))
                }
                // Canonical `where` constants and compiler-generated invocation
                // metadata are resolved by the IR lowerer against module globals or
                // comptime literal tables rather than this builder's lexical scopes.
                if name.contains(".where.") || name.hasPrefix("__inv_meta#") {
                    return allocExpr(.variable(name), type: .void)
                }
                throw LilaIRLowererError.invalidState("undefined variable '\(name)'")

            case .functionRef(let canonical):
                guard let fnType = functions[canonical] else {
                    throw LilaIRLowererError.invalidState("undefined function '\(canonical)'")
                }
                return allocExpr(.functionRef(canonical), type: fnType)

            case .methodReference(let key):
                guard let sig = typeEnv?.methodReferenceSignatures[key] else {
                    throw LilaIRLowererError.invalidState("undefined method reference '\(key)'")
                }
                let fnType = LilaType.function(
                    params: sig.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: sig.returnType,
                    effects: LilaTypeChecker.effectiveEffects(for: sig)
                )
                return allocExpr(.methodReference(key), type: fnType)

            case .selfRef:
                guard let selfType = currentSelfType else {
                    throw LilaIRLowererError.invalidState("'self' outside object/struct/union context")
                }
                return allocExpr(.selfRef, type: selfType)

            case .unary(let op, let inner):
                let loweredInner = try convertExpr(inner)
                let resType: LilaType = (op == .not)
                    ? .bool
                    : try requireExprType(loweredInner.id, context: "unary \(op) operand")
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
                case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
                     .bitAnd, .bitOr, .bitXor, .shl, .shr:
                    resType = try requireExprType(loweredLhs.id, context: "binary \(op) lhs")
                }
                return allocExpr(.binary(op: op, lhs: loweredLhs, rhs: loweredRhs), type: resType)

            case .call(let name, let args):
                let loweredArgs = try convertCallArgs(args)
                return allocExpr(
                    .call(name: name, args: loweredArgs),
                    type: try callResultType(forCallee: name)
                )

            case .memberAccess(let target, let member):
                let loweredTarget = try convertExpr(target)
                let targetType = try requireExprType(loweredTarget.id, context: "member access '\(member)' target")
                if let tupleFieldType = try tupleMemberAccessType(targetType: targetType, member: member) {
                    return allocExpr(.memberAccess(target: loweredTarget, member: member), type: tupleFieldType)
                }
                guard let typeName = unwrappedNominalName(of: targetType) else {
                    throw LilaIRLowererError.invalidState(
                        "member access '\(member)' on non-nominal type '\(targetType.descriptionName)'"
                    )
                }
                guard let fieldType = objectFields[typeName]?[member] ?? structFields[typeName]?[member] else {
                    throw LilaIRLowererError.invalidState("missing field '\(member)' on '\(typeName)'")
                }
                return allocExpr(.memberAccess(target: loweredTarget, member: member), type: fieldType)

            case .methodCall(let target, let method, let args):
                let loweredTarget = try convertExpr(target)
                let loweredArgs = try convertCallArgs(args)
                let targetType = try requireExprType(loweredTarget.id, context: "method call '\(method)' target")
                return allocExpr(
                    .methodCall(target: loweredTarget, method: method, args: loweredArgs),
                    type: try methodCallResultType(targetType: targetType, method: method)
                )

            case .callValue(let callee, let args):
                let loweredCallee = try convertExpr(callee)
                let loweredArgs = try convertCallArgs(args)
                let rawCalleeType = try requireExprType(loweredCallee.id, context: "indirect call callee")
                var fnType = rawCalleeType
                while let inner = fnType.pointeeType {
                    fnType = inner
                }
                guard let sig = fnType.functionSignature else {
                    throw LilaIRLowererError.invalidState(
                        "callValue target is not a function: '\(rawCalleeType.descriptionName)'"
                    )
                }
                return allocExpr(.callValue(callee: loweredCallee, args: loweredArgs), type: sig.returnType)

            case .constructUnion(let typeName, let variant, let args):
                let loweredArgs = try convertCallArgs(args)
                return allocExpr(
                    .constructUnion(typeName: typeName, variant: variant, args: loweredArgs),
                    type: .custom(typeName)
                )

            case .tupleLiteral(let elements):
                let loweredElements = try elements.map { try convertExpr($0) }
                let elementTypes = try loweredElements.map {
                    try requireExprType($0.id, context: "tuple literal element")
                }
                let tupleType = LilaType.tuple(elementTypes)
                return allocExpr(.constructTuple(type: tupleType, elements: loweredElements), type: tupleType)

            case .intrinsicCall(let name, let typeArgs, let args):
                let loweredArgs = try args.map { try convertExpr($0) }
                let firstArgType = loweredArgs.first.flatMap { exprTypes[$0.id] }
                let resType = try intrinsicReturnType(name: name, typeArgs: typeArgs, firstArgType: firstArgType)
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
                let t = try requireExprType(loweredInner.id, context: "comptime expression")
                return allocExpr(.comptimeExpr(loweredInner), type: t)

            case .compileError(let msg):
                let loweredMsg = try convertExpr(msg)
                return allocExpr(.compileError(loweredMsg), type: .void)

            case .reflectCall(let method, let targetType, let args):
                let loweredArgs = try args.map { try convertExpr($0) }
                return allocExpr(
                    .reflectCall(method: method, targetType: targetType, args: loweredArgs),
                    type: try reflectCallReturnType(method)
                )

            case .take(let inner):
                let loweredInner = try convertExpr(inner)
                return allocExpr(.take(loweredInner), type: try requireExprType(loweredInner.id, context: "take target"))

            case .mutBorrow(let inner):
                let loweredInner = try convertExpr(inner)
                let innerType = try requireExprType(loweredInner.id, context: "mut borrow target")
                return allocExpr(.mutBorrow(loweredInner), type: .pointer(.local(isMutable: true), innerType))

            case .allocPointer(let kind, let value):
                let loweredVal = try convertExpr(value)
                var valType = try requireExprType(loweredVal.id, context: "pointer allocation value")
                if (kind == .single(isMutable: false) || kind == .local(isMutable: false)),
                   case .loweredClosure = loweredVal.kind,
                   case .function(let p, let r, let e) = valType {
                    valType = .erasedClosure(params: p, returnType: r, effects: e)
                }
                return allocExpr(.allocPointer(kind: kind, value: loweredVal), type: .pointer(kind, valType))

            case .convertPointer(let kind, let inner):
                let loweredInner = try convertExpr(inner)
                let innerType = try requireExprType(loweredInner.id, context: "pointer conversion source")
                return allocExpr(
                    .convertPointer(kind: kind, expr: loweredInner),
                    type: .pointer(kind, innerType.pointeeType ?? innerType)
                )

            case .createInvocation(let fnName, let args, let movedVars, let defaultArgIndices):
                let loweredArgs = try args.map { try convertExpr($0) }
                guard let sig = (lookupVar(fnName) ?? functions[fnName])?.functionSignature else {
                    throw LilaIRLowererError.invalidState("undefined invocation target '\(fnName)'")
                }
                let resType: LilaType = .pointer(
                    .single(isMutable: false),
                    .invocation(returnType: sig.returnType, effects: sig.effects)
                )
                return allocExpr(
                    .createInvocation(
                        functionName: fnName,
                        args: loweredArgs,
                        movedVars: movedVars,
                        defaultArgIndices: defaultArgIndices
                    ),
                    type: resType
                )

            case .tryExpr(let inner, let targetResultType):
                let loweredInner = try convertExpr(inner)
                let innerType = try requireExprType(loweredInner.id, context: "try operand")
                guard let uName = unwrappedNominalName(of: innerType),
                      let okVariant = unionVariants[uName]?["Ok"] else {
                    throw LilaIRLowererError.invalidState(
                        "try operand has no Result union layout: '\(innerType.descriptionName)'"
                    )
                }
                let okType = okVariant.first?.type ?? .void
                return allocExpr(.tryExpr(loweredInner, targetResultType: targetResultType), type: okType)

            case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
                return try convertLoweredClosure(
                    name: name,
                    annotations: ann,
                    captures: captures,
                    params: params,
                    returnType: ret,
                    body: body
                )

            case .optionalTake(let target, let unionType):
                let loweredTarget = try convertExpr(target)
                return allocExpr(.optionalTake(target: loweredTarget, unionType: unionType), type: unionType)

            case .closureExpr:
                throw LilaIRLowererError.unsupportedConstruct("unlowered closure expression")

            case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr, .rangeSlice,
                 .genericCall, .genericMethodCall, .qualifiedGenericCall, .qualifiedVariant, .variantCandidates, .invocation,
                 .interpolatedString:
                throw LilaIRLowererError.unsupportedConstruct("unlowered AST expression '\(expr)'")
            }
        }

        private func tupleMemberAccessType(targetType: LilaType, member: String) throws -> LilaType? {
            var base = targetType
            var sawPointer = false
            var readOnlyPointer = false
            var seen = Set<LilaType>()
            while seen.insert(base).inserted {
                if case .localComposite(let inner) = base {
                    base = inner
                    continue
                }
                if case .pointer(let pk, let pointee) = base {
                    sawPointer = true
                    if !pk.isMutable || pk == .local(isMutable: false) {
                        readOnlyPointer = true
                    }
                    base = pointee
                    continue
                }
                break
            }
            guard case .tuple = base else { return nil }
            let fieldType = try LilaTypeChecker.tupleElementType(base, member: member)
            if readOnlyPointer, case .pointer(.local(isMutable: true), let pointee) = fieldType {
                return .pointer(.local(isMutable: false), pointee)
            }
            if sawPointer, case .pointer(let outerPK, _) = targetType, outerPK.isLocal,
               case .pointer(.multiple(isMutable: true), let pointee) = fieldType {
                return .pointer(.local(isMutable: false), pointee)
            }
            return fieldType
        }

        /// Lowers call arguments left-to-right; `map` preserves source evaluation order
        /// so allocated `LoweredExprID`s stay deterministic.
        private mutating func convertCallArgs(_ args: [LilaCallArg]) throws -> [LoweredCallArg] {
            try args.map {
                LoweredCallArg(
                    label: $0.label,
                    marker: $0.marker,
                    expr: try convertExpr($0.expr),
                    isDefault: $0.isDefault
                )
            }
        }

        private mutating func convertLoweredClosure(
            name: String,
            annotations: LilaAnnotations,
            captures: [LilaLoweredCapture],
            params: [LilaParam],
            returnType: LilaType,
            body: [LilaStmt]
        ) throws -> LoweredExpr {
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
            var bindings = captures.map { ScopeBinding(name: $0.name, type: $0.type) }
            bindings.append(contentsOf: params.map { ScopeBinding(name: $0.name, type: $0.type) })
            let loweredBody = try convertFunctionBody(body, bindings: bindings, selfType: nil)
            let fnType = LilaType.function(
                params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: returnType,
                effects: annotations.effectiveEffects(default: .unannotatedDefault)
            )
            return allocExpr(
                .loweredClosure(
                    name: name,
                    annotations: annotations,
                    captures: loweredCaps,
                    params: params,
                    returnType: returnType,
                    body: loweredBody
                ),
                type: fnType
            )
        }

        private func callResultType(forCallee name: String) throws -> LilaType {
            if structFields[name] != nil {
                return .custom(name)
            }
            if objectFields[name] != nil {
                return objectIsSynchronized[name] == true
                    ? .pointer(.sync(isMutable: true), .custom(name))
                    : .custom(name)
            }
            if let fn = lookupVar(name) ?? functions[name] {
                guard let sig = (fn.pointeeType ?? fn).functionSignature else {
                    throw LilaIRLowererError.invalidState(
                        "call target '\(name)' has non-function type '\(fn.descriptionName)'"
                    )
                }
                return sig.returnType
            }
            throw LilaIRLowererError.invalidState("undefined function '\(name)'")
        }

        private func methodCallResultType(targetType: LilaType, method: String) throws -> LilaType {
            if case .reflectDescriptor = targetType {
                return try reflectMethodType(method)
            }
            guard let typeName = unwrappedNominalName(of: targetType) else {
                throw LilaIRLowererError.invalidState(
                    "method call '\(method)' on non-nominal type '\(targetType.descriptionName)'"
                )
            }
            if let mRet = objectMethods[typeName]?[method] ?? unionMethods[typeName]?[method] {
                return mRet
            }
            throw LilaIRLowererError.invalidState("unknown method '\(method)' on '\(typeName)'")
        }

        private func intrinsicReturnType(
            name: String,
            typeArgs: [LilaType],
            firstArgType: LilaType?
        ) throws -> LilaType {
            guard let op = IRIntrinsic(rawValue: name) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown intrinsic '\(name)'")
            }
            var firstArgIsPointer = false
            if let firstArgType, case .pointer = firstArgType {
                firstArgIsPointer = true
            }
            return try op.resultLilaType(typeArgs: typeArgs, firstArgIsPointer: firstArgIsPointer)
        }

        private func reflectCallReturnType(_ method: String) throws -> LilaType {
            guard let descriptor = ReflectMethodTable.descriptor(named: method) else {
                throw LilaIRLowererError.invalidState("unknown reflect method '\(method)'")
            }
            return descriptor.returnShape.loweredBuilderLilaType
        }

        private func reflectMethodType(_ method: String) throws -> LilaType {
            guard let descriptor = ReflectDescriptorMethodTable.descriptor(named: method) else {
                throw LilaIRLowererError.invalidState("unknown reflection descriptor method '\(method)'")
            }
            return descriptor.returnShape.loweredBuilderLilaType
        }
    }
}
