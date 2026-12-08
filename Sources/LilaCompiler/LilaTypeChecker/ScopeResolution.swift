// ScopeResolution.swift
//
// Multi-pass lexical scope declaration collection, definite-return analysis,
// and statement-list type checking (`checkStatementListWithDeclarations`) for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    enum VisitingKind {
        case newtype
        case alias
        case typespec
    }

    enum GenericFunctionAliasTarget {
        case localRaw(name: String)
        case existing(CheckedFunctionSig)
    }

    struct PendingGenericFunctionAlias {
        let name: String
        let aliasTypeParams: [LilaTypeParam]
        let target: GenericFunctionAliasTarget
        let targetTypeArgs: [LilaType]
    }

    enum ResolvedScopeSymbol {
        case type(LilaType)
        case typespec(String)
        case localRawFunction(name: String)
        case existingFunction(CheckedFunctionSig)
        case pendingGenericFunctionAlias(name: String)
        case existingGenericFunctionAlias(CheckedGenericFunctionAlias)
    }

    struct RawTypespecDecl {
        let name: String
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let permittedTypes: [String]?
        let body: LilaTypespecExpr?
    }

    struct RawStructDecl {
        let isLocal: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let fields: [LilaStructField]
        let deinitBody: [LilaStmt]?
    }

    struct RawUnionDecl {
        let annotations: LilaAnnotations
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let variants: [LilaUnionVariant]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
    }

    struct RawObjectDecl {
        let annotations: LilaAnnotations
        let isLocal: Bool
        let isSynchronized: Bool
        let isIsolated: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let fields: [LilaObjectField]
        let initializer: LilaObjectInit?
        let deinitDecl: LilaObjectDeinit?
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
        let whereDecls: [LilaStmt]
    }

    struct RawNewtypeDecl {
        let underlyingType: LilaType
        let conformances: [LilaTypespecRef]
    }

    struct RawFuncDecl {
        let annotations: LilaAnnotations
        let isComptime: Bool
        let typeParams: [LilaTypeParam]
        let params: [LilaParam]
        let returnType: LilaType
        let body: [LilaStmt]
        let whereDecls: [LilaStmt]
    }

    struct RawScopeDecls {
        var typespecs: [String: RawTypespecDecl] = [:]
        var structs: [String: RawStructDecl] = [:]
        var unions: [String: RawUnionDecl] = [:]
        var objects: [String: RawObjectDecl] = [:]
        var funcs: [String: RawFuncDecl] = [:]
        var newtypes: [String: RawNewtypeDecl] = [:]
        var aliases: [String: String] = [:]
        var aliasTypes: [String: LilaType] = [:]
        var genericAliases: [String: (typeParams: [LilaTypeParam], target: LilaType)] = [:]
        var genericAliasOrder: [String] = []
        var varNames: Set<String> = []
        var typespecOrder: [String] = []
        var newtypeOrder: [String] = []
        var aliasOrder: [String] = []
        var aliasTypeOrder: [String] = []
        var structOrder: [String] = []
        var unionOrder: [String] = []
        var objectOrder: [String] = []
        var funcOrder: [String] = []

        func hasLocalDeclaration(_ name: String) -> Bool {
            typespecs[name] != nil || structs[name] != nil || unions[name] != nil || objects[name] != nil ||
            funcs[name] != nil || newtypes[name] != nil || aliases[name] != nil ||
            aliasTypes[name] != nil || genericAliases[name] != nil || varNames.contains(name)
        }
    }


    // MARK: Definite-Return Analysis

    static func definitelyReturns(_ stmts: [LilaStmt]) -> Bool {
        stmts.contains { stmtDefinitelyReturns($0) }
    }

    static func stmtDefinitelyReturns(_ stmt: LilaStmt) -> Bool {
        switch stmt {
        case .returnStmt:
            return true
        case .ifElse(_, let thenBranch, let elseBranch):
            guard let elseBranch else { return false }
            return definitelyReturns(thenBranch) && definitelyReturns(elseBranch)
        case .matchStmt(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { definitelyReturns($0.body) }
        case .whileLoop(let cond, let body):
            return cond == .boolean(true) && !containsTopLevelLoopBreak(body)
        case .comptimeBlock(let body):
            return definitelyReturns(body)
        case .stmtWithWhere(let inner, _):
            return stmtDefinitelyReturns(inner)
        case .expr(let expr):
            return exprDefinitelyDiverges(expr)
        default:
            return false
        }
    }

    static func exprDefinitelyDiverges(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .compileError:
            return true
        case .intrinsicCall(let name, _, _) where name == "__trap":
            return true
        case .call(let name, _) where name == LilaStdlibNames.assertPanic:
            return true
        case .matchExpr(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { arm in
                definitelyReturns(arm.statements) || (arm.valueExpr.map { exprDefinitelyDiverges($0) } ?? false)
            }
        default:
            return false
        }
    }

    static func containsTopLevelLoopBreak(_ stmts: [LilaStmt]) -> Bool {
        for stmt in stmts {
            switch stmt {
            case .breakStmt:
                return true
            case .ifElse(_, let thenB, let elseB):
                if containsTopLevelLoopBreak(thenB) { return true }
                if let elseB, containsTopLevelLoopBreak(elseB) { return true }
            case .matchStmt(_, let arms):
                if arms.contains(where: { containsTopLevelLoopBreak($0.body) }) { return true }
            case .comptimeBlock(let body):
                if containsTopLevelLoopBreak(body) { return true }
            case .stmtWithWhere(let inner, _):
                if containsTopLevelLoopBreak([inner]) { return true }
            default:
                // Do not descend into nested loops or nested declarations.
                break
            }
        }
        return false
    }

    static func enforceDefiniteReturn(
        body: [LilaStmt],
        returnType: LilaType,
        callableName: String
    ) throws {
        guard returnType != .void else { return }
        if !definitelyReturns(body) {
            throw LilaCompileError.missingReturn(
                function: callableName,
                expectedReturnType: returnType.descriptionName
            )
        }
    }

    static func checkStatementList(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool = false,
        isInteractiveRoot: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        if !isTopLevelProgram && !isInteractiveRoot {
            let hasDecls = statements.contains { stmt in
                switch stmt {
                case .typespecDecl, .structDecl, .unionDecl, .objectDecl, .funcDecl,
                     .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl:
                    return true
                default:
                    return false
                }
            }
            if !hasDecls {
                return try checkExecutableStatementsOnly(statements, ctx: &ctx)
            }
        }
        return try checkStatementListWithDeclarations(
            statements,
            isTopLevelProgram: isTopLevelProgram,
            isInteractiveRoot: isInteractiveRoot,
            ctx: &ctx
        )
    }

    static func checkExecutableStatementsOnly(
        _ statements: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        let scopeIdx = ctx.program.env.scopes.count - 1
        var loweredStatements: [LilaStmt] = []
        for stmt in statements {
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                if let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
                loweredStatements.append(lowered)
            } else {
                if let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
            }
        }
        let remainingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        return loweredStatements + remainingMonos
    }

    static func checkStatementListWithDeclarations(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool,
        isInteractiveRoot: Bool,
        afterPass3_7: ((inout [LilaStmt], inout CheckContext) throws -> Void)? = nil,
        stopAfterSignatures: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        var mutableStatements = statements
        // Pass 1: Collect raw declarations in the current scope.
        var raw = RawScopeDecls()
        var declaredSymbols = Set<String>()
        let scopeIdx = ctx.program.env.scopes.count - 1
        let currentScope = ctx.program.env.scopes[scopeIdx]

        func registerSymbol(_ name: String) throws {
            if LilaType.builtInTypeNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInType(name)
            }
            if LilaType.builtInTypespecNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
            }
            if declaredSymbols.contains(name) || raw.varNames.contains(name) ||
               currentScope.hasDeclarationNamed(name) || currentScope.variables[name] != nil {
                throw LilaCompileError.duplicateDeclaration(name)
            }
            declaredSymbols.insert(name)
        }

        for stmt in statements {
            switch stmt {
            case .typespecDecl(_, let name, let isSealed, let typeParams, let permittedTypes, let body):
                try registerSymbol(name)
                raw.typespecs[name] = RawTypespecDecl(
                    name: name,
                    isSealed: isSealed,
                    typeParams: typeParams,
                    permittedTypes: permittedTypes,
                    body: body
                )
                raw.typespecOrder.append(name)

            case .structDecl(_, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
                try registerSymbol(name)
                raw.structs[name] = RawStructDecl(
                    isLocal: isLocal,
                    typeParams: typeParams,
                    conformances: conformances,
                    fields: fields,
                    deinitBody: deinitBody
                )
                raw.structOrder.append(name)

            case .unionDecl(_, let annotations, let name, let typeParams, let conformances, let variants, let assocTypes, let methods, let operators):
                try registerSymbol(name)
                raw.unions[name] = RawUnionDecl(
                    annotations: annotations,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants,
                    associatedTypes: assocTypes,
                    methods: methods,
                    operators: operators
                )
                raw.unionOrder.append(name)

            case .objectDecl(_, let annotations, let isSynchronized, let isIsolated, let isLocal, let name, let typeParams, let conformances, let assocTypes, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
                try registerSymbol(name)
                raw.objects[name] = RawObjectDecl(
                    annotations: annotations,
                    isLocal: isLocal,
                    isSynchronized: isSynchronized,
                    isIsolated: isIsolated,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: assocTypes,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: operators,
                    whereDecls: whereDecls
                )
                raw.objectOrder.append(name)

            case .funcDecl(_, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body, let whereDecls):
                try registerSymbol(name)
                raw.funcs[name] = RawFuncDecl(
                    annotations: annotations,
                    isComptime: isComptime,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls
                )
                raw.funcOrder.append(name)

            case .newtypeDecl(_, let name, let underlyingType, let conformances):
                try registerSymbol(name)
                raw.newtypes[name] = RawNewtypeDecl(underlyingType: underlyingType, conformances: conformances)
                raw.newtypeOrder.append(name)

            case .aliasDecl(_, let name, let target):
                try registerSymbol(name)
                raw.aliases[name] = target
                raw.aliasOrder.append(name)

            case .aliasTypeDecl(_, let name, let targetType):
                try registerSymbol(name)
                raw.aliasTypes[name] = targetType
                raw.aliasTypeOrder.append(name)

            case .genericAliasDecl(_, let name, let typeParams, let targetType):
                try registerSymbol(name)
                raw.genericAliases[name] = (typeParams, targetType)
                raw.genericAliasOrder.append(name)

            case .letDecl(_, let name, _, _), .varDecl(let name, _, _):
                if declaredSymbols.contains(name) || currentScope.hasDeclarationNamed(name) {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                raw.varNames.insert(name)

            default:
                break
            }
        }

        // Pass 2: Resolve newtypes, aliases, aliasTypes, and typespecs with cycle detection.
        var resolvedAliases: [String: ResolvedScopeSymbol] = [:]
        var resolvedAliasTypes: [String: LilaType] = [:]
        var resolvedNewtypes: [String: CheckedNewtypeDef] = [:]
        var resolvedTypespecs: [String: CheckedTypespecDef] = [:]
        var resolvedGenericAliases: [String: CheckedGenericAlias] = [:]
        var pendingGenericFunctionAliases: [String: PendingGenericFunctionAlias] = [:]
        var visiting: [(name: String, kind: VisitingKind)] = []

        func resolveTypeInRaw(
            _ type: LilaType,
            typeParamNames: Set<String> = [],
            assocNames: Set<String> = [],
            allowSelf: Bool = false,
            allowUnappliedGeneric: Bool = false
        ) throws -> LilaType {
            switch type {
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void:
                return type

            case .selfType:
                guard allowSelf else {
                    throw LilaCompileError.selfTypeOutsideTypeContext
                }
                return .selfType

            case .buffer(let elem):
                guard ctx.callable.isInsideStdlib else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                }
                return .buffer(try resolveTypeInRaw(
                    elem,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                ))

            case .pointer(let kind, let pointee):
                return .pointer(kind, try resolveTypeInRaw(
                    pointee,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                ))

            case .localComposite(let inner):
                let resolvedInner = try resolveTypeInRaw(
                    inner,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf,
                    allowUnappliedGeneric: allowUnappliedGeneric
                )
                switch resolvedInner {
                case .selfType:
                    return .localComposite(.selfType)
                case .custom(let targetName):
                    let isLocal = raw.objects[targetName]?.isLocal == true
                        || raw.structs[targetName]?.isLocal == true
                        || ctx.program.env.lookupObject(targetName)?.isLocal == true
                        || ctx.program.env.lookupStruct(targetName)?.isLocal == true
                        || ctx.program.env.instantiatedObjects[targetName]?.isLocal == true
                        || ctx.program.env.instantiatedStructs[targetName]?.isLocal == true
                    guard isLocal else {
                        throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                        )
                    }
                    return resolvedInner
                case .generic(let baseName, _):
                    let mangled = mangleType(resolvedInner)
                    let isLocal = raw.objects[baseName]?.isLocal == true
                        || raw.structs[baseName]?.isLocal == true
                        || ctx.program.env.lookupObject(baseName)?.isLocal == true
                        || ctx.program.env.lookupStruct(baseName)?.isLocal == true
                        || ctx.program.env.instantiatedObjects[mangled]?.isLocal == true
                        || ctx.program.env.instantiatedStructs[mangled]?.isLocal == true
                    guard isLocal else {
                        throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                        )
                    }
                    return resolvedInner
                default:
                    throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }

            case .custom(let targetName):
                if typeParamNames.contains(targetName) || ctx.callable.activeTypeParams.keys.contains(targetName) {
                    return .custom(targetName)
                }
                if assocNames.contains(targetName) {
                    return .associated(base: .selfType, member: targetName)
                }
                if let bound = ctx.callable.associatedTypes[targetName] {
                    return bound
                }
                if let hit = visiting.first(where: { $0.name == targetName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(targetName)
                }
                let sym = try resolveSymbolName(targetName, originatingAlias: nil, allowUnappliedGeneric: allowUnappliedGeneric)
                switch sym {
                case .type(let t):
                    return t
                case .typespec(let tsName):
                    throw LilaCompileError.typespecUsedAsConcreteType(tsName)
                case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                    throw LilaCompileError.undefinedType(targetName)
                }

            case .constant:
                return type

            case .generic(let baseName, let args):
                let resolvedArgs = try args.map {
                    try resolveGenericArgInRaw($0, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                }
                if baseName == "__Buffer" {
                    guard ctx.callable.isInsideStdlib else {
                        throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                    }
                    guard resolvedArgs.count == 1 else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: "__Buffer", expected: 1, actual: resolvedArgs.count)
                    }
                    if resolvedArgs[0] == .void {
                        throw LilaCompileError.voidVariable("__Buffer element")
                    }
                    return .buffer(resolvedArgs[0])
                }
                if raw.genericAliases[baseName] != nil {
                    guard let ga = try resolveRawGenericAlias(baseName) else {
                        throw LilaCompileError.undefinedType(baseName)
                    }
                    return try LilaTypeEnv.expandGenericAlias(ga, args: resolvedArgs)
                }
                if !raw.hasLocalDeclaration(baseName), let outer = ctx.program.env.lookupGenericAlias(baseName) {
                    return try LilaTypeEnv.expandGenericAlias(outer, args: resolvedArgs)
                }
                if let hit = visiting.first(where: { $0.name == baseName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(baseName)
                }
                let sym = try resolveSymbolName(baseName, originatingAlias: nil, allowUnappliedGeneric: true)
                switch sym {
                case .type(.custom(let resolvedBase)):
                    if raw.structs[resolvedBase] == nil && raw.objects[resolvedBase] == nil && raw.unions[resolvedBase] == nil &&
                       ctx.program.env.lookupStruct(resolvedBase) == nil && ctx.program.env.lookupObject(resolvedBase) == nil && ctx.program.env.lookupUnion(resolvedBase) == nil {
                        throw LilaCompileError.genericArgumentCountMismatch(name: resolvedBase, expected: 0, actual: args.count)
                    }
                    return .generic(name: resolvedBase, args: resolvedArgs)
                case .type(let other):
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: other.descriptionName,
                        expected: 0,
                        actual: args.count
                    )
                case .typespec(let tsName):
                    throw LilaCompileError.typespecUsedAsConcreteType(tsName)
                case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                    throw LilaCompileError.undefinedType(baseName)
                }

            case .associated(let base, let member):
                let resolvedBase = try resolveTypeInRaw(
                    base,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                )
                return .associated(base: resolvedBase, member: member)

            case .function(let params, let returnType, let effects, let isPure):
                return .function(
                    params: try params.map {
                        try resolveTypeInRaw($0, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                    },
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf),
                    effects: effects,
                    isPure: isPure
                )

            case .invocation(let returnType, let effects, let isPure):
                return .invocation(
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf),
                    effects: effects,
                    isPure: isPure
                )

            case .threadHandle(let returnType):
                return .threadHandle(
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                )

            case .reflectDescriptor, .inferred:
                return type
            }
        }

        /// Resolves a generic argument, additionally accepting a bare function name as a compile-time constant.
        func resolveGenericArgInRaw(
            _ arg: LilaType,
            typeParamNames: Set<String>,
            assocNames: Set<String>,
            allowSelf: Bool
        ) throws -> LilaType {
            if case .custom(let n) = arg,
               !typeParamNames.contains(n), !ctx.callable.activeTypeParams.keys.contains(n),
               !assocNames.contains(n), ctx.callable.associatedTypes[n] == nil,
               raw.genericAliases[n] == nil,
               let sym = try? resolveSymbolName(n, originatingAlias: nil) {
                switch sym {
                case .localRawFunction(let fname):
                    guard raw.funcs[fname]?.typeParams.isEmpty == true else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(fname))
                case .existingFunction(let sig):
                    guard sig.typeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(sig.canonicalName))
                case .pendingGenericFunctionAlias(let gfaName):
                    guard pendingGenericFunctionAliases[gfaName]?.aliasTypeParams.isEmpty == true else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(gfaName))
                case .existingGenericFunctionAlias(let gfa):
                    guard gfa.aliasTypeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(n))
                default:
                    break
                }
            }
            return try resolveTypeInRaw(arg, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
        }

        func resolveParameterizedOrSpecializedAlias(
            name: String,
            rawTypeParams: [LilaTypeParam],
            rawTarget: LilaType
        ) throws -> PendingGenericFunctionAlias? {
            let params = try resolveTypeParamsInRaw(rawTypeParams)
            let paramNames = Set(params.map(\.name))
            if case .generic(let baseName, let rawArgs) = rawTarget,
               !paramNames.contains(baseName),
               !ctx.callable.activeTypeParams.keys.contains(baseName),
               baseName != "__Buffer" {
                if let hit = visiting.first(where: { $0.name == baseName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(baseName)
                }
                let sym = try resolveSymbolName(baseName, originatingAlias: nil, allowUnappliedGeneric: true)
                switch sym {
                case .localRawFunction(let fname):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    let rawFn = raw.funcs[fname]!
                    guard resolvedArgs.count == rawFn.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: fname, expected: rawFn.typeParams.count, actual: resolvedArgs.count)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .localRaw(name: fname), targetTypeArgs: resolvedArgs)

                case .existingFunction(let sig):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    guard resolvedArgs.count == sig.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: sig.canonicalName, expected: sig.typeParams.count, actual: resolvedArgs.count)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .existing(sig), targetTypeArgs: resolvedArgs)

                case .pendingGenericFunctionAlias(let innerName):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    let inner = pendingGenericFunctionAliases[innerName]!
                    guard resolvedArgs.count == inner.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: innerName, expected: inner.aliasTypeParams.count, actual: resolvedArgs.count)
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(inner.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try inner.targetTypeArgs.map {
                        try substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: inner.target, targetTypeArgs: combinedArgs)

                case .existingGenericFunctionAlias(let gfa):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    guard resolvedArgs.count == gfa.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: gfa.canonicalName, expected: gfa.aliasTypeParams.count, actual: resolvedArgs.count)
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try gfa.targetTypeArgs.map {
                        try substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .existing(gfa.targetFunction), targetTypeArgs: combinedArgs)

                case .type, .typespec:
                    break
                }
            }
            return nil
        }

        @discardableResult
        func resolveRawGenericAlias(_ name: String) throws -> CheckedGenericAlias? {
            if let cached = resolvedGenericAliases[name] { return cached }
            if pendingGenericFunctionAliases[name] != nil { return nil }
            if visiting.contains(where: { $0.name == name }) {
                throw LilaCompileError.circularAlias(name)
            }
            let rawAlias = raw.genericAliases[name]!
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                name: name,
                rawTypeParams: rawAlias.typeParams,
                rawTarget: rawAlias.target
            ) {
                pendingGenericFunctionAliases[name] = pendingFnAlias
                return nil
            }
            let params = try resolveTypeParamsInRaw(rawAlias.typeParams)
            let target = try resolveTypeInRaw(rawAlias.target, typeParamNames: Set(params.map(\.name)))
            let def = CheckedGenericAlias(name: name, typeParams: params, target: target)
            resolvedGenericAliases[name] = def
            return def
        }

        func resolveTypespecNameInRaw(_ name: String) throws -> String {
            let sym: ResolvedScopeSymbol
            do {
                sym = try resolveSymbolName(name, originatingAlias: nil)
            } catch LilaCompileError.undefinedType(let missing) {
                throw LilaCompileError.undefinedTypespec(missing)
            }
            switch sym {
            case .typespec(let tsName):
                return tsName
            case .type(let t):
                throw LilaCompileError.expectedTypespec(t.descriptionName)
            case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                throw LilaCompileError.undefinedTypespec(name)
            }
        }

        func resolveTypespecExprInRaw(
            _ expr: LilaTypespecExpr,
            typeParamNames: Set<String>,
            allowBehavioral: Bool
        ) throws -> LilaTypespecExpr {
            switch expr {
            case .named(let name, let args):
                let resolvedName = try resolveTypespecNameInRaw(name)
                let resolvedArgs = try args.map {
                    try resolveTypeInRaw($0, typeParamNames: typeParamNames, allowSelf: true)
                }
                return .named(name: resolvedName, typeArgs: resolvedArgs)

            case .behavioral(let members):
                guard allowBehavioral else {
                    throw LilaCompileError.anonymousBehavioralConstraintNotAllowed
                }
                let assocNames = Set(members.compactMap { member -> String? in
                    if case .associatedType(let name, _) = member { return name }
                    return nil
                })
                var seenAssoc = Set<String>()
                var seenMembers = Set<String>()
                var seenOperators = Set<OperatorKey>()
                let resolvedMembers: [LilaTypespecMember] = try members.map { member in
                    switch member {
                    case .associatedType(let name, let constraint):
                        if seenAssoc.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenAssoc.insert(name)
                        let resC = try constraint.map {
                            try resolveTypespecExprInRaw($0, typeParamNames: typeParamNames, allowBehavioral: false)
                        }
                        return .associatedType(name: name, constraint: resC)

                    case .field(let isMutable, let name, let type):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        let resType = try resolveTypeInRaw(type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        if resType == .void {
                            throw LilaCompileError.voidVariable(name)
                        }
                        return .field(isMutable: isMutable, name: name, type: resType)

                    case .method(let annotations, let isMutating, let name, let params, let ret):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        try validateAnnotations(annotations, context: "typespec method '\(name)'", isMutating: isMutating, allowLifetime: true)
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveTypeInRaw(p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec method '\(name)'")
                            return LilaParam(name: p.name, type: pt, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
                        }
                        let resRet = try resolveTypeInRaw(ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        try forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec method '\(name)'")
                        return .method(annotations: annotations, isMutating: isMutating, name: name, params: resParams, returnType: resRet)

                    case .operatorReq(let annotations, let op, let params, let ret):
                        let opKey = OperatorKey(op: op, arity: params.count)
                        if seenOperators.contains(opKey) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: "operator \(op.rawValue)")
                        }
                        seenOperators.insert(opKey)
                        try validateAnnotations(annotations, context: "typespec operator '\(op.rawValue)'")
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveTypeInRaw(p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec operator '\(op.rawValue)'")
                            return LilaParam(name: p.name, type: pt)
                        }
                        if !resParams.contains(where: { $0.type == .selfType }) {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "at least one parameter of operator '\(op.rawValue)' in a typespec must have type 'Self'"
                            )
                        }
                        let resRet = try resolveTypeInRaw(ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        if resRet == .void {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "operator '\(op.rawValue)' cannot return 'Void'"
                            )
                        }
                        try forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec operator '\(op.rawValue)'")
                        return .operatorReq(annotations: annotations, op: op, params: resParams, returnType: resRet)
                    }
                }
                return .behavioral(members: resolvedMembers)

            case .intersection(let lhs, let rhs):
                return .intersection(
                    try resolveTypespecExprInRaw(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral),
                    try resolveTypespecExprInRaw(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral)
                )

            case .union(let lhs, let rhs):
                return .union(
                    try resolveTypespecExprInRaw(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral),
                    try resolveTypespecExprInRaw(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral)
                )
            }
        }

        func resolveTypeParamsInRaw(_ rawParams: [LilaTypeParam]) throws -> [LilaTypeParam] {
            var seen = Set<String>()
            let allNames = Set(rawParams.map(\.name)).union(ctx.callable.activeTypeParams.keys)
            return try rawParams.map { tp in
                if seen.contains(tp.name) {
                    throw LilaCompileError.duplicateTypeParameter(tp.name)
                }
                seen.insert(tp.name)
                switch tp.kind {
                case .type:
                    break
                case .comptimeValue(let declared):
                    let rt = try resolveTypeInRaw(declared, typeParamNames: allNames)
                    guard rt.isInteger || rt == .bool || rt == .string else {
                        throw LilaCompileError.invalidComptimeParameter(
                            name: tp.name,
                            reason: "compile-time value parameters must have an integer, Bool, or String type, found '\(rt.descriptionName)'"
                        )
                    }
                    return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
                case .comptimeFunction(let declared):
                    let rt = try resolveTypeInRaw(declared, typeParamNames: allNames)
                    return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
                }
                let resConstraint = try tp.constraint.map {
                    try resolveTypespecExprInRaw($0, typeParamNames: allNames, allowBehavioral: false)
                }
                return LilaTypeParam(name: tp.name, constraint: resConstraint)
            }
        }

        func resolveSymbolName(
            _ name: String,
            originatingAlias: String?,
            allowUnappliedGeneric: Bool = false
        ) throws -> ResolvedScopeSymbol {
            if let hit = visiting.first(where: { $0.name == name }) {
                switch hit.kind {
                case .newtype:
                    throw LilaCompileError.circularNewtype(name)
                case .alias:
                    throw LilaCompileError.circularAlias(name)
                case .typespec:
                    throw LilaCompileError.circularTypespec(name)
                }
            }

            if let ga = raw.genericAliases[name] {
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                if allowUnappliedGeneric || originatingAlias != nil {
                    if try resolveRawGenericAlias(name) == nil {
                        return .pendingGenericFunctionAlias(name: name)
                    }
                }
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
            }

            if let aliasTarget = raw.aliases[name] {
                if let cached = resolvedAliases[name] {
                    return cached
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveSymbolName(aliasTarget, originatingAlias: name, allowUnappliedGeneric: allowUnappliedGeneric)
                resolvedAliases[name] = resolved
                return resolved
            }

            if let rawAliasType = raw.aliasTypes[name] {
                if let cached = resolvedAliasTypes[name] {
                    return .type(cached)
                }
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                    name: name,
                    rawTypeParams: [],
                    rawTarget: rawAliasType
                ) {
                    pendingGenericFunctionAliases[name] = pendingFnAlias
                    return .pendingGenericFunctionAlias(name: name)
                }
                let resolved = try resolveTypeInRaw(rawAliasType)
                resolvedAliasTypes[name] = resolved
                return .type(resolved)
            }

            if let rawNt = raw.newtypes[name] {
                if resolvedNewtypes[name] != nil {
                    return .type(.custom(name))
                }
                visiting.append((name, .newtype))
                defer { visiting.removeLast() }
                let resolvedUnderlying: LilaType
                do {
                    resolvedUnderlying = try resolveTypeInRaw(rawNt.underlyingType)
                } catch LilaCompileError.unresolvedAliasTarget(_, let target) {
                    throw LilaCompileError.undefinedType(target)
                } catch LilaCompileError.invalidAliasTarget(_, let target, _) {
                    throw LilaCompileError.undefinedType(target)
                }
                let baseRuntime: LilaType
                if case .custom(let uName) = resolvedUnderlying {
                    if let innerNt = resolvedNewtypes[uName] {
                        baseRuntime = innerNt.baseRuntimeType
                    } else if let outerNt = ctx.program.env.lookupNewtype(uName) {
                        baseRuntime = outerNt.baseRuntimeType
                    } else {
                        baseRuntime = resolvedUnderlying
                    }
                } else {
                    baseRuntime = resolvedUnderlying
                }
                if resolvedUnderlying == .void || baseRuntime == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                resolvedNewtypes[name] = CheckedNewtypeDef(
                    name: name,
                    immediateUnderlying: resolvedUnderlying,
                    baseRuntimeType: baseRuntime,
                    conformances: rawNt.conformances
                )
                return .type(.custom(name))
            }

            if let rawSpec = raw.typespecs[name] {
                if resolvedTypespecs[name] != nil {
                    return .typespec(name)
                }
                visiting.append((name, .typespec))
                defer { visiting.removeLast() }

                let resolvedParams = try resolveTypeParamsInRaw(rawSpec.typeParams)
                let paramNames = Set(resolvedParams.map(\.name)).union(ctx.callable.activeTypeParams.keys)

                var resolvedPermitted: Set<String>? = nil
                if let permitted = rawSpec.permittedTypes {
                    var set = Set<String>()
                    for pName in permitted {
                        let resolvedPerm = try resolveTypeInRaw(LilaType(name: pName), allowUnappliedGeneric: true)
                        if let base = baseTypeName(of: resolvedPerm) {
                            set.insert(base)
                        } else {
                            set.insert(pName)
                        }
                    }
                    resolvedPermitted = set
                }

                let resolvedBody = try rawSpec.body.map {
                    try resolveTypespecExprInRaw($0, typeParamNames: paramNames, allowBehavioral: true)
                }
                resolvedTypespecs[name] = CheckedTypespecDef(
                    name: name,
                    isBuiltIn: false,
                    isSealed: rawSpec.isSealed,
                    typeParams: resolvedParams,
                    permittedTypes: resolvedPermitted,
                    body: resolvedBody
                )
                return .typespec(name)
            }

            if let st = raw.structs[name] {
                if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: st.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }
            if let obj = raw.objects[name] {
                if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: obj.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }
            if let u = raw.unions[name] {
                if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: u.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }

            if raw.funcs[name] != nil {
                return .localRawFunction(name: name)
            }

            if raw.varNames.contains(name) {
                if let aliasName = originatingAlias {
                    throw LilaCompileError.invalidAliasTarget(
                        alias: aliasName,
                        target: name,
                        reason: "variables and constants cannot be aliased"
                    )
                }
                throw LilaCompileError.undefinedType(name)
            }

            if ctx.callable.activeTypeParams.keys.contains(name) {
                if comptimeParamType(name, ctx: ctx) != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                return .type(.custom(name))
            }

            for scope in ctx.program.env.scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
                }
                if scope.variables[name] != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                if let typeAlias = scope.typeAliases[name] {
                    return .type(typeAlias)
                }
                if let specAlias = scope.typespecAliases[name] {
                    return .typespec(specAlias)
                }
                if scope.typespecs[name] != nil {
                    return .typespec(name)
                }
                if scope.newtypes[name] != nil {
                    return .type(.custom(name))
                }
                if let st = scope.structs[name] {
                    if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: st.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let obj = scope.objects[name] {
                    if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: obj.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let u = scope.unions[name] {
                    if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: u.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let gfa = scope.genericFunctionAliases[name] {
                    return .existingGenericFunctionAlias(gfa)
                }
                if let fn = scope.functions[name] {
                    return .existingFunction(fn)
                }
                if let fnAlias = scope.functionAliases[name] {
                    return .existingFunction(fnAlias)
                }
            }

            if LilaType.builtInTypespecNames.contains(name) {
                return .typespec(name)
            }

            if LilaType.builtInTypeNames.contains(name) {
                return .type(LilaType(name: name))
            }

            if let aliasName = originatingAlias {
                throw LilaCompileError.unresolvedAliasTarget(alias: aliasName, target: name)
            }
            throw LilaCompileError.undefinedType(name)
        }

        for tsName in raw.typespecOrder {
            _ = try resolveSymbolName(tsName, originatingAlias: nil)
        }
        for ntName in raw.newtypeOrder {
            _ = try resolveSymbolName(ntName, originatingAlias: nil)
        }
        for aliasName in raw.aliasOrder {
            _ = try resolveSymbolName(aliasName, originatingAlias: aliasName)
        }
        for aliasTypeName in raw.aliasTypeOrder {
            _ = try resolveSymbolName(aliasTypeName, originatingAlias: aliasTypeName)
        }
        for gaName in raw.genericAliasOrder {
            _ = try resolveRawGenericAlias(gaName)
        }

        // Commit resolved typespecs, newtypes, and aliases into current scope before Pass 3.
        var introducedLocalTypespec = !resolvedTypespecs.isEmpty
        for (name, tsDef) in resolvedTypespecs {
            ctx.program.env.scopes[scopeIdx].typespecs[name] = tsDef
        }
        for (name, ntDef) in resolvedNewtypes {
            ctx.program.env.scopes[scopeIdx].newtypes[name] = ntDef
        }
        for (name, gaDef) in resolvedGenericAliases {
            ctx.program.env.scopes[scopeIdx].genericAliases[name] = gaDef
        }
        let savedDeferFunctionConstants = ctx.program.deferFunctionConstants
        defer {
            ctx.program.deferFunctionConstants = savedDeferFunctionConstants
            if !isTopLevelProgram && !isInteractiveRoot && introducedLocalTypespec {
                ctx.program.capabilitiesCache.clear()
            }
        }
        ctx.program.deferFunctionConstants = true
        ctx.program.didDeferInstantiation = false
        var pendingLocalFunctionAliases: [(aliasName: String, targetName: String)] = []
        for aliasName in raw.aliasOrder {
            guard let resolved = resolvedAliases[aliasName] else { continue }
            switch resolved {
            case .type(let resolvedType):
                ctx.program.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
            case .typespec(let resolvedSpec):
                ctx.program.env.scopes[scopeIdx].typespecAliases[aliasName] = resolvedSpec
                introducedLocalTypespec = true
            case .localRawFunction(let targetName):
                pendingLocalFunctionAliases.append((aliasName, targetName))
            case .existingFunction(let sig):
                ctx.program.env.scopes[scopeIdx].functionAliases[aliasName] = sig
            case .pendingGenericFunctionAlias(let targetName):
                if let pending = pendingGenericFunctionAliases[targetName] {
                    pendingGenericFunctionAliases[aliasName] = PendingGenericFunctionAlias(
                        name: aliasName,
                        aliasTypeParams: pending.aliasTypeParams,
                        target: pending.target,
                        targetTypeArgs: pending.targetTypeArgs
                    )
                }
            case .existingGenericFunctionAlias(let gfa):
                let canonicalAliasName = (ctx.program.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                    ? ctx.program.env.freshCanonicalName(for: aliasName)
                    : aliasName
                ctx.program.env.scopes[scopeIdx].genericFunctionAliases[aliasName] = CheckedGenericFunctionAlias(
                    name: aliasName,
                    canonicalName: canonicalAliasName,
                    aliasTypeParams: gfa.aliasTypeParams,
                    targetFunction: gfa.targetFunction,
                    targetTypeArgs: gfa.targetTypeArgs
                )
            }
        }
        if introducedLocalTypespec {
            ctx.program.capabilitiesCache.clear()
        }
        for (aliasName, resolvedType) in resolvedAliasTypes {
            ctx.program.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
        }

        // Helper for Pass 3: resolve type while checking Self / activeTypeParams / currentAssociatedTypes
        func resolveTypeWithActiveContext(_ type: LilaType, allowSelf: Bool = false) throws -> LilaType {
            let resolved = try resolveTypeInRaw(
                type,
                typeParamNames: Set(ctx.callable.activeTypeParams.keys),
                assocNames: Set(ctx.callable.associatedTypes.keys),
                allowSelf: allowSelf
            )
            return try resolveAssociatedType(resolved, ctx: ctx)
        }

        func resolveConformancesInRaw(
            _ refs: [LilaTypespecRef],
            allowSelf: Bool
        ) throws -> [LilaTypespecRef] {
            try refs.map { ref in
                let resolvedSpecName = try resolveTypespecNameInRaw(ref.name)
                let resolvedArgs = try ref.typeArgs.map {
                    try resolveTypeWithActiveContext($0, allowSelf: allowSelf)
                }
                return LilaTypespecRef(name: resolvedSpecName, typeArgs: resolvedArgs)
            }
        }

        // Pass 3.1: Resolve struct headers.
        for structName in raw.structOrder {
            let rawStruct = raw.structs[structName]!
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawStruct.typeParams)
            let (resolvedFields, resolvedConformances) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                if ctx.program.env.stdlibCanonicalNames.contains(structName) {
                    ctx.callable.isInsideStdlib = true
                }
                for tp in resolvedTypeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                let selfType: LilaType = resolvedTypeParams.isEmpty
                    ? .custom(structName)
                    : .generic(name: structName, args: resolvedTypeParams.map { .custom($0.name) })
                ctx.callable.selfType = selfType

                var seenFields = Set<String>()
                let fields = try rawStruct.fields.map { field in
                    if seenFields.contains(field.name) {
                        throw LilaCompileError.duplicateMember(type: structName, member: field.name)
                    }
                    seenFields.insert(field.name)
                    let t = try resolveTypeWithActiveContext(field.type, allowSelf: false)
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(field.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "struct field '\(structName).\(field.name)'")
                    return LilaStructField(name: field.name, type: t)
                }
                let conformances = try resolveConformancesInRaw(rawStruct.conformances, allowSelf: true)
                return (fields, conformances)
            }()

            ctx.program.env.scopes[scopeIdx].structs[structName] = CheckedStructDef(
                isLocal: rawStruct.isLocal,
                name: structName,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                fields: resolvedFields,
                deinitBody: rawStruct.deinitBody,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.1b: Resolve union headers (associated types -> variants -> methods -> operators -> conformances).
        for unionName in raw.unionOrder {
            let rawUnion = raw.unions[unionName]!
            try validateAnnotations(rawUnion.annotations, context: "union '\(unionName)'")
            let unionDefault = rawUnion.annotations.effectiveEffects(default: .none)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawUnion.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            if ctx.program.env.stdlibCanonicalNames.contains(unionName) {
                ctx.callable.isInsideStdlib = true
            }
            for tp in resolvedTypeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(unionName)
                : .generic(name: unionName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.callable.selfType = selfType

            var assocMap: [String: LilaType] = [:]
            for binding in rawUnion.associatedTypes {
                if assocMap[binding.name] != nil {
                    throw LilaCompileError.duplicateMember(type: unionName, member: binding.name)
                }
                let resolvedAssoc = try resolveTypeInRaw(
                    binding.type,
                    typeParamNames: Set(ctx.callable.activeTypeParams.keys),
                    allowSelf: false
                )
                if resolvedAssoc == .void || ctx.program.env.eraseToRuntimeType(resolvedAssoc) == .void {
                    throw LilaCompileError.voidVariable(binding.name)
                }
                assocMap[binding.name] = resolvedAssoc
            }
            ctx.callable.associatedTypes = assocMap

            var seenVariants = Set<String>()
            let resolvedVariants = try rawUnion.variants.map { variant in
                if seenVariants.contains(variant.name) {
                    throw LilaCompileError.duplicateVariant(union: unionName, variant: variant.name)
                }
                seenVariants.insert(variant.name)
                var seenFields = Set<String>()
                let resolvedFields = try variant.fields.map { field in
                    if seenFields.contains(field.name) {
                        throw LilaCompileError.duplicateMember(type: "\(unionName).\(variant.name)", member: field.name)
                    }
                    seenFields.insert(field.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(field.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(field.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "union variant field '\(unionName).\(variant.name).\(field.name)'")
                    return LilaStructField(name: field.name, type: t)
                }
                return LilaUnionVariant(name: variant.name, fields: resolvedFields)
            }

            var seenMethods = Set<String>()
            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedRawMethods: [LilaObjectMethod] = []
            for method in rawUnion.methods {
                if seenVariants.contains(method.name) || seenMethods.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: unionName, member: method.name)
                }
                seenMethods.insert(method.name)
                if method.isMutating {
                    throw LilaCompileError.invalidOperatorDeclaration("mutating methods are not supported on union '\(unionName)'")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: method.annotations,
                    objectName: unionName,
                    memberName: method.name,
                    objectDefault: unionDefault,
                    objectIsPure: rawUnion.annotations.isPure,
                    isMutating: false,
                    allowLifetime: true
                )
                var seenParams = Set<String>()
                let resolvedParams = try method.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "method '\(unionName).\(method.name)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isMutable: param.isMutable)
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(method.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(unionName).\(method.name)'")
                let m = LilaObjectMethod(
                    annotations: method.annotations,
                    visibility: method.visibility,
                    isMutating: false,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body,
                    whereDecls: method.whereDecls
                )
                methodMap[method.name] = m
                resolvedRawMethods.append(m)
            }

            var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var resolvedRawOperators: [LilaOperatorDecl] = []
            for opDecl in rawUnion.operators {
                let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
                if operatorMap[key] != nil {
                    throw LilaCompileError.duplicateMember(type: unionName, member: "operator \(opDecl.op.rawValue)")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: opDecl.annotations,
                    objectName: unionName,
                    memberName: "operator \(opDecl.op.rawValue)",
                    objectDefault: unionDefault,
                    objectIsPure: rawUnion.annotations.isPure
                )
                var seenParams = Set<String>()
                let resolvedParams = try opDecl.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(unionName)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
                }
                if !resolvedParams.contains(where: { $0.type == selfType }) {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(unionName)' must have type 'Self'"
                    )
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                if resolvedRet == .void || ctx.program.env.eraseToRuntimeType(resolvedRet) == .void {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "operator '\(opDecl.op.rawValue)' cannot return 'Void'"
                    )
                }
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(unionName)'")
                let resolvedOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
                operatorMap[key] = resolvedOp
                resolvedRawOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawUnion.conformances, allowSelf: true)
            let uCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.program.env.freshCanonicalName(for: unionName)
                : unionName

            ctx.program.env.scopes[scopeIdx].unions[unionName] = CheckedUnionDef(
                annotations: rawUnion.annotations,
                name: unionName,
                callGraphID: uCallGraphID,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                variants: resolvedVariants,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedRawMethods,
                rawOperators: resolvedRawOperators,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.2: Resolve object headers (associated types -> fields -> init -> methods -> operators -> conformances).
        for objectName in raw.objectOrder {
            let rawObj = raw.objects[objectName]!
            try validateAnnotations(rawObj.annotations, context: "object '\(objectName)'")
            if rawObj.isSynchronized {
                if rawObj.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' must declare '@sideEffects(none)' and cannot be marked '@pure'"
                    )
                }
                guard let se = rawObj.annotations.sideEffects else {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' requires explicit '@sideEffects(none)' annotation"
                    )
                }
                guard se == .none else {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' must declare '@sideEffects(none)', found '@sideEffects(\(se.description))'"
                    )
                }
                if rawObj.deinitDecl != nil {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' cannot declare 'deinit'"
                    )
                }
                if !rawObj.operators.isEmpty {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' cannot declare custom operators"
                    )
                }
            }
            let objDefault = rawObj.annotations.effectiveEffects(default: .none)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawObj.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            if ctx.program.env.stdlibCanonicalNames.contains(objectName) {
                ctx.callable.isInsideStdlib = true
            }
            var pushedObjWhereScope = false
            var objWhereScopeIdx = -1
            if !rawObj.whereDecls.isEmpty {
                ctx.program.env.pushScope()
                pushedObjWhereScope = true
                objWhereScopeIdx = ctx.program.env.scopes.count - 1
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: objectName,
                    enclosingAllowedEffects: objDefault,
                    enclosingIsPure: rawObj.annotations.isPure
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: objWhereScopeIdx,
                    enclosingDisplayName: objectName
                )
                ctx.callable.activeTypeParams = [:]
                _ = try checkStatementListWithDeclarations(
                    rawObj.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    stopAfterSignatures: true,
                    ctx: &ctx
                )
                ctx.program.env.objectWhereScopes[objectName] = ctx.program.env.scopes[objWhereScopeIdx]
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
            }
            defer {
                if pushedObjWhereScope {
                    _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx)
                    ctx.popScope()
                }
            }
            for tp in resolvedTypeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(objectName)
                : .generic(name: objectName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.callable.selfType = selfType

            var assocMap: [String: LilaType] = [:]
            for binding in rawObj.associatedTypes {
                if assocMap[binding.name] != nil {
                    throw LilaCompileError.duplicateMember(type: objectName, member: binding.name)
                }
                let resolvedAssoc = try resolveTypeInRaw(
                    binding.type,
                    typeParamNames: Set(ctx.callable.activeTypeParams.keys),
                    allowSelf: false
                )
                if resolvedAssoc == .void || ctx.program.env.eraseToRuntimeType(resolvedAssoc) == .void {
                    throw LilaCompileError.voidVariable(binding.name)
                }
                assocMap[binding.name] = resolvedAssoc
            }
            ctx.callable.associatedTypes = assocMap

            var seenMembers = Set<String>()
            let resolvedFields = try rawObj.fields.map { field in
                if seenMembers.contains(field.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: field.name)
                }
                seenMembers.insert(field.name)
                if rawObj.isSynchronized && field.isMutable && field.visibility != .isolated {
                    throw LilaCompileError.synchronizedObjectError(
                        "mutable field '\(objectName).\(field.name)' in synchronized object must be 'isolated'"
                    )
                }
                if rawObj.isIsolated && field.visibility != .isolated {
                    throw LilaCompileError.isolationError(
                        "field '\(objectName).\(field.name)' in an 'isolated object' cannot be declared '\(field.visibility == .public ? "public" : "private")'; all fields share the object's isolation domain"
                    )
                }
                let t = try substituteType(
                    try resolveTypeWithActiveContext(field.type, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(field.name)
                }
                try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "object field '\(objectName).\(field.name)'")
                return LilaObjectField(
                    visibility: field.visibility,
                    isMutable: field.isMutable,
                    name: field.name,
                    type: t,
                    defaultValue: field.defaultValue
                )
            }

            let resolvedInit: LilaObjectInit?
            if let initDef = rawObj.initializer {
                if rawObj.isSynchronized && initDef.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "initializer of synchronized object '\(objectName)' cannot be marked '@pure'"
                    )
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: initDef.annotations,
                    objectName: objectName,
                    memberName: "init",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
                var seenParams = Set<String>()
                let resolvedParams = try initDef.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "initializer of '\(objectName)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
                }
                resolvedInit = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: resolvedParams,
                    body: initDef.body,
                    whereDecls: initDef.whereDecls
                )
            } else {
                resolvedInit = nil
            }
            if let deinitDef = rawObj.deinitDecl {
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: deinitDef.annotations,
                    objectName: objectName,
                    memberName: "deinit",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
            }

            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedRawMethods: [LilaObjectMethod] = []
            for method in rawObj.methods {
                if seenMembers.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: method.name)
                }
                seenMembers.insert(method.name)
                if rawObj.isSynchronized && method.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "method '\(objectName).\(method.name)' of synchronized object cannot be marked '@pure'"
                    )
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: method.annotations,
                    objectName: objectName,
                    memberName: method.name,
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure,
                    isMutating: method.isMutating,
                    allowLifetime: true
                )
                var seenParams = Set<String>()
                let resolvedParams = try method.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "method '\(objectName).\(method.name)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isMutable: param.isMutable)
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(method.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(objectName).\(method.name)'")
                let m = LilaObjectMethod(
                    annotations: method.annotations,
                    visibility: method.visibility,
                    isMutating: method.isMutating,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body,
                    whereDecls: method.whereDecls
                )
                methodMap[method.name] = m
                resolvedRawMethods.append(m)
            }

            var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var resolvedRawOperators: [LilaOperatorDecl] = []
            for opDecl in rawObj.operators {
                let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
                if operatorMap[key] != nil {
                    throw LilaCompileError.duplicateMember(type: objectName, member: "operator \(opDecl.op.rawValue)")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: opDecl.annotations,
                    objectName: objectName,
                    memberName: "operator \(opDecl.op.rawValue)",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
                var seenParams = Set<String>()
                let resolvedParams = try opDecl.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(objectName)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
                }
                if !resolvedParams.contains(where: { $0.type == selfType }) {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(objectName)' must have type 'Self'"
                    )
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                if resolvedRet == .void || ctx.program.env.eraseToRuntimeType(resolvedRet) == .void {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "operator '\(opDecl.op.rawValue)' cannot return 'Void'"
                    )
                }
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(objectName)'")
                let resolvedOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
                operatorMap[key] = resolvedOp
                resolvedRawOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawObj.conformances, allowSelf: true)
            let objCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.program.env.freshCanonicalName(for: objectName)
                : objectName

            ctx.program.env.scopes[scopeIdx].objects[objectName] = CheckedObjectDef(
                annotations: rawObj.annotations,
                isLocal: rawObj.isLocal,
                isSynchronized: rawObj.isSynchronized,
                isIsolated: rawObj.isIsolated,
                name: objectName,
                callGraphID: objCallGraphID,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                fields: resolvedFields,
                initializer: resolvedInit,
                deinitDecl: rawObj.deinitDecl,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedRawMethods,
                rawOperators: resolvedRawOperators,
                whereDecls: rawObj.whereDecls,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.2b: Reject directly or mutually recursive non-union value types (structs/objects/newtypes).
        var provenAcyclicValueTypes = Set<LilaType>()
        func checkValueTypeAcyclic(
            _ type: LilaType,
            visiting: inout Set<LilaType>,
            depth: Int,
            rootName: String,
            opaqueParams: Set<String>
        ) throws {
            let resolved: LilaType
            if case .custom(let n) = type, !opaqueParams.contains(n), let nt = ctx.program.env.lookupNewtype(n) {
                resolved = nt.baseRuntimeType
            } else {
                resolved = type
            }
            if opaqueParams.isEmpty && provenAcyclicValueTypes.contains(resolved) {
                return
            }
            let typeName: String
            let typeArgs: [LilaType]
            switch resolved {
            case .custom(let n):
                if opaqueParams.contains(n) {
                    return
                }
                typeName = n
                typeArgs = []
            case .generic(let n, let args):
                typeName = n
                typeArgs = args
            default:
                return
            }
            if ctx.program.env.lookupUnion(typeName) != nil {
                return
            }
            let rawFieldTypes: [LilaType]
            let typeParams: [LilaTypeParam]
            if let st = ctx.program.env.lookupStruct(typeName) {
                rawFieldTypes = st.fields.map(\.type)
                typeParams = st.typeParams
            } else if let obj = ctx.program.env.lookupObject(typeName) {
                if obj.isSynchronized { return }
                rawFieldTypes = obj.fields.map(\.type)
                typeParams = obj.typeParams
            } else {
                return
            }
            if visiting.contains(resolved) || depth >= 64 {
                throw LilaCompileError.recursiveValueType(depth >= 64 ? rootName : typeName)
            }
            visiting.insert(resolved)
            defer { visiting.remove(resolved) }

            let subMap: [String: LilaType]?
            if !typeParams.isEmpty && typeArgs.count == typeParams.count {
                var map: [String: LilaType] = [:]
                for (tp, arg) in zip(typeParams, typeArgs) {
                    map[tp.name] = arg
                }
                subMap = map
            } else {
                subMap = nil
            }
            for rawFieldType in rawFieldTypes {
                let fieldType = subMap.map { substituteTypeRaw(rawFieldType, map: $0, selfType: resolved) } ?? rawFieldType
                try checkValueTypeAcyclic(
                    fieldType,
                    visiting: &visiting,
                    depth: depth + 1,
                    rootName: rootName,
                    opaqueParams: opaqueParams
                )
            }
            if opaqueParams.isEmpty && visiting.count == 1 {
                provenAcyclicValueTypes.insert(resolved)
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.program.env.scopes[scopeIdx].structs[structName] {
                let startType: LilaType = st.typeParams.isEmpty
                    ? .custom(structName)
                    : .generic(name: structName, args: st.typeParams.map { .custom($0.name) })
                let opaque = Set(ctx.callable.activeTypeParams.keys).union(st.typeParams.map(\.name))
                var visiting = Set<LilaType>()
                try checkValueTypeAcyclic(startType, visiting: &visiting, depth: 0, rootName: structName, opaqueParams: opaque)
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.program.env.scopes[scopeIdx].objects[objectName] {
                let startType: LilaType = obj.typeParams.isEmpty
                    ? .custom(objectName)
                    : .generic(name: objectName, args: obj.typeParams.map { .custom($0.name) })
                let opaque = Set(ctx.callable.activeTypeParams.keys).union(obj.typeParams.map(\.name))
                var visiting = Set<LilaType>()
                try checkValueTypeAcyclic(startType, visiting: &visiting, depth: 0, rootName: objectName, opaqueParams: opaque)
            }
        }

        // Pass 3.3: Resolve newtype conformances.
        for ntName in raw.newtypeOrder {
            guard let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] else { continue }
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            ctx.callable.selfType = .custom(ntName)
            let resolvedConformances = try resolveConformancesInRaw(nt.conformances, allowSelf: true)
            ctx.program.env.scopes[scopeIdx].newtypes[ntName] = CheckedNewtypeDef(
                name: nt.name,
                immediateUnderlying: nt.immediateUnderlying,
                baseRuntimeType: nt.baseRuntimeType,
                conformances: resolvedConformances
            )
        }

        // Pass 3.5: Validate generic type applications across typespecs/aliases/newtypes/structs/objects,
        // and verify ALL typespec conformances.
        for (_, tsDef) in resolvedTypespecs {
            let paramMap = Dictionary(uniqueKeysWithValues: tsDef.typeParams.map { ($0.name, $0.activeEntry) })
            for tp in tsDef.typeParams {
                if let c = tp.constraint {
                    try validateTypespecExprGenerics(c, activeTypeParams: paramMap, ctx: &ctx)
                }
            }
            if let body = tsDef.body {
                try validateTypespecExprGenerics(body, activeTypeParams: paramMap, ctx: &ctx)
            }
        }
        for (_, aliasType) in resolvedAliasTypes {
            try ensureTypeReady(aliasType, ctx: &ctx)
        }
        for gaName in raw.genericAliasOrder {
            if let ga = ctx.program.env.scopes[scopeIdx].genericAliases[gaName] {
                try ctx.withSavedState { ctx in
                    for tp in ga.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    try ensureTypeReady(ga.target, ctx: &ctx)
                }
            }
        }
        for ntName in raw.newtypeOrder {
            if let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] {
                if containsLocalType(nt.immediateUnderlying, env: ctx.program.env) {
                    throw LilaCompileError.pointerError("newtype '\(ntName)' cannot wrap local type '\(nt.immediateUnderlying.descriptionName)'"
                    )
                }
                try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.program.env.scopes[scopeIdx].structs[structName] {
                try ctx.withSavedState { ctx in
                    for tp in st.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    for f in st.fields {
                        let pos: PointerTypePosition = st.isLocal
                            ? .localField(owner: structName, name: f.name)
                            : .field(owner: structName, name: f.name)
                        try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                        if let syncHit = containsSyncPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined struct '\(structName)' cannot store '\(syncHit)' in field '\(f.name)'"
                            )
                        }
                        if st.deinitBody != nil {
                            try forbidIsolatedPtrEverywhere(f.type, contextDesc: "struct '\(structName)' with 'deinit'", ctx: ctx)
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
            }
        }
        for unionName in raw.unionOrder {
            if let u = ctx.program.env.scopes[scopeIdx].unions[unionName] {
                try ctx.withSavedState { ctx in
                    for tp in u.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    for (_, assocT) in u.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for v in u.variants {
                        for f in v.fields {
                            try validatePointerType(f.type, position: .field(owner: "\(unionName).\(v.name)", name: f.name), isTake: false, ctx: ctx)
                            if !u.isBuiltIn,
                               let syncHit = containsSyncPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                                throw LilaCompileError.pointerError(
                                    "user-defined union '\(unionName)' cannot store '\(syncHit)' in variant '\(v.name).\(f.name)'"
                                )
                            }
                            try ensureTypeReady(f.type, ctx: &ctx)
                        }
                    }
                    for m in u.rawMethods {
                        for p in m.params {
                            try validatePointerType(p.type, position: .param(callable: "\(unionName).\(m.name)", name: p.name), isTake: p.isTake, isMutable: p.isMutable, ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validateLifetimeAnnotation(
                            m.annotations,
                            params: m.params,
                            isMethod: true,
                            isMutating: m.isMutating,
                            returnType: m.returnType,
                            callableName: "\(unionName).\(m.name)",
                            ctx: ctx
                        )
                        let hasLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.program.env,
                            activeTypeParams: ctx.callable.activeTypeParams
                        ) != nil
                        try validatePointerType(
                            m.returnType,
                            position: hasLifetime ? .returnTypeWithLifetime(callable: "\(unionName).\(m.name)") : .returnType(callable: "\(unionName).\(m.name)"),
                            isTake: false,
                            ctx: ctx
                        )
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in u.rawOperators {
                        for p in op.params {
                            try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(op.op.rawValue)' on '\(unionName)'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
                        try forbidIsolatedPtrEverywhere(op.returnType, contextDesc: "operator '\(op.op.rawValue)' on '\(unionName)'", ctx: ctx)
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.program.env.scopes[scopeIdx].objects[objectName] {
                try ctx.withSavedState { ctx in
                    var pushedObjWhere = false
                    if let ws = ctx.program.env.objectWhereScopes[objectName] {
                        ctx.program.env.scopes.append(ws)
                        pushedObjWhere = true
                        let privateWhereTypes = Set(ws.structs.keys)
                            .union(ws.unions.keys)
                            .union(ws.objects.keys)
                            .union(ws.newtypes.keys)
                            .union(ws.typeAliases.keys)
                            .union(ws.genericAliases.keys)
                        if !privateWhereTypes.isEmpty {
                            func checkPublicSigType(_ t: LilaType, memberDesc: String) throws {
                                var v = Set<LilaType>()
                                if let hit = typeMentionsAny(t, names: privateWhereTypes, visited: &v) {
                                    throw LilaCompileError.pointerError(
                                        "public signature '\(memberDesc)' of object '\(objectName)' cannot expose private type '\(hit)' declared in 'where'"
                                    )
                                }
                            }
                            for f in obj.fields where f.visibility == .public {
                                try checkPublicSigType(f.type, memberDesc: "field \(f.name)")
                            }
                            if let initDef = obj.initializer, initDef.visibility == .public {
                                for p in initDef.params {
                                    try checkPublicSigType(p.type, memberDesc: "init(\(p.name))")
                                }
                            }
                            for m in obj.rawMethods where m.visibility == .public {
                                for p in m.params {
                                    try checkPublicSigType(p.type, memberDesc: "fn \(m.name)(\(p.name))")
                                }
                                try checkPublicSigType(m.returnType, memberDesc: "fn \(m.name) return type")
                            }
                            for op in obj.rawOperators where op.visibility == .public {
                                for p in op.params {
                                    try checkPublicSigType(p.type, memberDesc: "operator \(op.op.rawValue)(\(p.name))")
                                }
                                try checkPublicSigType(op.returnType, memberDesc: "operator \(op.op.rawValue) return type")
                            }
                        }
                    }
                    defer {
                        if pushedObjWhere {
                            ctx.popScope()
                        }
                    }
                    for tp in obj.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    for (_, assocT) in obj.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for f in obj.fields {
                        let pos: PointerTypePosition = obj.isLocal
                            ? .localField(owner: objectName, name: f.name)
                            : .field(owner: objectName, name: f.name)
                        try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                        if ![LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(objectName),
                           let syncHit = containsSyncPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined object '\(objectName)' cannot store '\(syncHit)' in field '\(f.name)'"
                            )
                        }
                        if !obj.isIsolated {
                            try forbidIsolatedPtrEverywhere(f.type, contextDesc: "non-isolated object field '\(objectName).\(f.name)'", ctx: ctx)
                        }
                        if f.visibility == .isolated {
                            try validateIsolatedFieldType(f.type, objectName: objectName, fieldName: f.name, ctx: ctx)
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                    if obj.isSynchronized {
                        try validateSynchronizedObjectFields(objectName: objectName, fields: obj.fields, ctx: ctx)
                    }
                    if let initDef = obj.initializer {
                        for p in initDef.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).init", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "initializer '\(objectName).init'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                    }
                    for m in obj.rawMethods {
                        for p in m.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).\(m.name)", name: p.name), isTake: p.isTake, isMutable: p.isMutable, ctx: ctx)
                            if !obj.isIsolated || m.visibility == .public {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "method '\(objectName).\(m.name)'", ctx: ctx)
                            }
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validateLifetimeAnnotation(
                            m.annotations,
                            params: m.params,
                            isMethod: true,
                            isMutating: m.isMutating,
                            selfIsLocal: obj.isLocal,
                            returnType: m.returnType,
                            callableName: "\(objectName).\(m.name)",
                            ctx: ctx
                        )
                        let hasLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.program.env,
                            activeTypeParams: ctx.callable.activeTypeParams
                        ) != nil
                        try validatePointerType(
                            m.returnType,
                            position: hasLifetime ? .returnTypeWithLifetime(callable: "\(objectName).\(m.name)") : .returnType(callable: "\(objectName).\(m.name)"),
                            isTake: false,
                            ctx: ctx
                        )
                        if !obj.isIsolated || m.visibility == .public {
                            try forbidIsolatedPtrEverywhere(m.returnType, contextDesc: "method '\(objectName).\(m.name)'", ctx: ctx)
                        }
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in obj.rawOperators {
                        for p in op.params {
                            try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(op.op.rawValue)' on '\(objectName)'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
                        try forbidIsolatedPtrEverywhere(op.returnType, contextDesc: "operator '\(op.op.rawValue)' on '\(objectName)'", ctx: ctx)
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
        }
        // Verify all declared conformances & uniqueness rules
        try verifyAllConformances(
            newtypeNames: raw.newtypeOrder,
            structNames: raw.structOrder,
            unionNames: raw.unionOrder,
            objectNames: raw.objectOrder,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )

        // Pass 3.6: Resolve function signatures.
        for funcName in raw.funcOrder {
            let rawFn = raw.funcs[funcName]!
            try validateAnnotations(rawFn.annotations, context: "fn '\(funcName)'", isComptime: rawFn.isComptime, allowLifetime: true)
            var effectiveAnnotations = rawFn.annotations
            if let wCtx = ctx.whereCheckContext {
                if rawFn.isComptime {
                    // comptime functions remain effect-free
                } else if rawFn.annotations.isPure {
                    // @pure restricts any enclosing bound
                } else if let declared = rawFn.annotations.sideEffects {
                    if !declared.isSubset(of: wCtx.enclosingAllowedEffects) || (wCtx.enclosingIsPure && !declared.isEmpty) {
                        throw LilaCompileError.whereExceedsEnclosingEffects(
                            funcName: funcName,
                            enclosing: wCtx.enclosingDisplayName,
                            declared: declared.description,
                            allowed: wCtx.enclosingIsPure ? "none (@pure)" : wCtx.enclosingAllowedEffects.description
                        )
                    }
                } else {
                    effectiveAnnotations = LilaAnnotations(
                        sideEffects: wCtx.enclosingAllowedEffects,
                        isPure: wCtx.enclosingIsPure,
                        lifetime: rawFn.annotations.lifetime,
                        rawNames: rawFn.annotations.rawNames
                    )
                }
            }
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawFn.typeParams)
            let allowInferredHere = (ctx.whereCheckContext != nil && resolvedTypeParams.isEmpty)
            let allowWhereSelf = (ctx.whereCheckContext != nil && ctx.callable.selfType != nil)
            let (resolvedParams, resolvedRet) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                if ctx.program.env.stdlibCanonicalNames.contains(funcName) {
                    ctx.callable.isInsideStdlib = true
                }
                for tp in resolvedTypeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }

                var seenParams = Set(resolvedTypeParams.filter(\.isComptime).map(\.name))
                let params = try rawFn.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    if param.type == .inferred && allowInferredHere {
                        return LilaParam(name: param.name, type: .inferred, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable)
                    }
                    let t = try resolveSelfTypeIfValid(
                        try resolveTypeWithActiveContext(param.type, allowSelf: allowWhereSelf),
                        ctx: ctx
                    )
                    if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                    try validatePointerType(t, position: .param(callable: funcName, name: param.name), isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable, ctx: ctx)
                    if ctx.whereCheckContext == nil {
                        try forbidIsolatedPtrEverywhere(t, contextDesc: "function '\(funcName)'", ctx: ctx)
                    }
                    try ensureTypeReady(t, ctx: &ctx)
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable)
                }
                let ret: LilaType
                if rawFn.returnType == .inferred && allowInferredHere {
                    ret = .inferred
                } else {
                    let resolvedR = try resolveSelfTypeIfValid(
                        try resolveTypeWithActiveContext(rawFn.returnType, allowSelf: allowWhereSelf),
                        ctx: ctx
                    )
                    try forbidComptimeOnlyTypeAtRuntime(resolvedR, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                    try validateLifetimeAnnotation(
                        effectiveAnnotations,
                        params: params,
                        isMethod: false,
                        isMutating: false,
                        returnType: resolvedR,
                        callableName: funcName,
                        ctx: ctx
                    )
                    let hasLifetime = effectiveLifetimeSources(
                        explicit: effectiveAnnotations.lifetime,
                        isMethod: false,
                        isMutatingMethod: false,
                        returnType: resolvedR,
                        env: ctx.program.env,
                        activeTypeParams: ctx.callable.activeTypeParams
                    ) != nil
                    try validatePointerType(
                        resolvedR,
                        position: hasLifetime ? .returnTypeWithLifetime(callable: funcName) : .returnType(callable: funcName),
                        isTake: false,
                        ctx: ctx
                    )
                    if ctx.whereCheckContext == nil {
                        try forbidIsolatedPtrEverywhere(resolvedR, contextDesc: "function '\(funcName)'", ctx: ctx)
                    }
                    try ensureTypeReady(resolvedR, ctx: &ctx)
                    ret = resolvedR
                }
                return (params, ret)
            }()

            let canonicalName: String
            if ctx.program.env.currentDepth > 0 && ctx.program.env.hasFunctionInAnyOuterScope(funcName) && ctx.whereCheckContext == nil {
                canonicalName = ctx.program.env.freshCanonicalName(for: funcName)
            } else {
                canonicalName = funcName
            }
            let fnCallGraphID = (ctx.program.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                ? ctx.program.env.freshCanonicalName(for: funcName)
                : canonicalName
            let needsSpecialization = !resolvedTypeParams.isEmpty || resolvedParams.contains(where: \.isComptime)
            ctx.program.env.scopes[scopeIdx].functions[funcName] = CheckedFunctionSig(
                annotations: effectiveAnnotations,
                isComptime: rawFn.isComptime,
                canonicalName: canonicalName,
                callGraphID: fnCallGraphID,
                typeParams: resolvedTypeParams,
                params: resolvedParams,
                returnType: resolvedRet,
                rawBody: needsSpecialization ? rawFn.body : nil,
                rawWhereDecls: needsSpecialization ? rawFn.whereDecls : nil,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.7: Resolve local function aliases and generic function aliases.
        for entry in pendingLocalFunctionAliases {
            guard let sig = ctx.program.env.scopes[scopeIdx].functions[entry.targetName] else {
                throw LilaCompileError.unresolvedAliasTarget(alias: entry.aliasName, target: entry.targetName)
            }
            ctx.program.env.scopes[scopeIdx].functionAliases[entry.aliasName] = sig
        }
        for gaName in raw.aliasTypeOrder + raw.genericAliasOrder + raw.aliasOrder {
            guard let pending = pendingGenericFunctionAliases[gaName] else { continue }
            let targetSig: CheckedFunctionSig
            switch pending.target {
            case .localRaw(let fname):
                guard let sig = ctx.program.env.scopes[scopeIdx].functions[fname] else {
                    throw LilaCompileError.unresolvedAliasTarget(alias: gaName, target: fname)
                }
                targetSig = sig
            case .existing(let sig):
                targetSig = sig
            }
            let canonicalAliasName = (ctx.program.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                ? ctx.program.env.freshCanonicalName(for: gaName)
                : gaName
            ctx.program.env.scopes[scopeIdx].genericFunctionAliases[gaName] = CheckedGenericFunctionAlias(
                name: gaName,
                canonicalName: canonicalAliasName,
                aliasTypeParams: pending.aliasTypeParams,
                targetFunction: targetSig,
                targetTypeArgs: pending.targetTypeArgs
            )
        }

        // Function constants are now resolvable; complete any instantiation postponed above.
        ctx.program.deferFunctionConstants = savedDeferFunctionConstants

        func resolveComptimeAliasArg(
            _ type: LilaType,
            visiting: inout Set<String>,
            ctx: inout CheckContext
        ) throws -> LilaType {
            switch type {
            case .constant(.function(let fnName)):
                if let inner = ctx.program.env.lookupGenericFunctionAlias(fnName) {
                    guard !visiting.contains(fnName) else {
                        throw LilaCompileError.circularAlias(fnName)
                    }
                    guard inner.aliasTypeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(
                            param: fnName,
                            expected: "a non-generic function",
                            actual: "generic function '\(fnName)'"
                        )
                    }
                    visiting.insert(fnName)
                    let resolvedInnerArgs = try inner.targetTypeArgs.map {
                        try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
                    }
                    let (monoName, _) = try specializeFunctionValue(
                        sig: inner.targetFunction,
                        typeArgs: resolvedInnerArgs,
                        callName: fnName,
                        ctx: &ctx
                    )
                    visiting.remove(fnName)
                    return .constant(.function(monoName))
                }
                return type
            case .generic(let base, let args):
                return .generic(name: base, args: try args.map {
                    try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
                })
            case .function(let params, let ret, let effects, let isPure):
                return .function(
                    params: try params.map { try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx) },
                    returnType: try resolveComptimeAliasArg(ret, visiting: &visiting, ctx: &ctx),
                    effects: effects,
                    isPure: isPure
                )
            default:
                return type
            }
        }

        for gaName in raw.aliasTypeOrder + raw.genericAliasOrder + raw.aliasOrder {
            guard var checkedAlias = ctx.program.env.scopes[scopeIdx].genericFunctionAliases[gaName] else { continue }
            var visiting: Set<String> = [gaName]
            let resolvedArgs = try checkedAlias.targetTypeArgs.map {
                try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
            }
            checkedAlias = CheckedGenericFunctionAlias(
                name: checkedAlias.name,
                canonicalName: checkedAlias.canonicalName,
                aliasTypeParams: checkedAlias.aliasTypeParams,
                targetFunction: checkedAlias.targetFunction,
                targetTypeArgs: resolvedArgs
            )
            ctx.program.env.scopes[scopeIdx].genericFunctionAliases[gaName] = checkedAlias
            try registerComptimeFunctions(in: resolvedArgs, ctx: &ctx)
            if checkedAlias.aliasTypeParams.isEmpty {
                let allowVoidParams = Set(checkedAlias.targetFunction.typeParams.filter {
                    typeParamAllowsVoid($0.name, in: checkedAlias.targetFunction)
                }.map(\.name))
                try verifyTypeArgsAgainstParams(
                    name: checkedAlias.targetFunction.canonicalName,
                    typeParams: checkedAlias.targetFunction.typeParams,
                    args: resolvedArgs,
                    selfType: nil,
                    allowVoidForParams: allowVoidParams,
                    ctx: ctx
                )
            }
        }
        if ctx.program.didDeferInstantiation {
            ctx.program.didDeferInstantiation = false
            for funcName in raw.funcOrder {
                guard let sig = ctx.program.env.scopes[scopeIdx].functions[funcName] else { continue }
                try ctx.withSavedState { ctx in
                    for tp in sig.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    for p in sig.params where p.type != .inferred { try ensureTypeReady(p.type, ctx: &ctx) }
                    if sig.returnType != .inferred {
                        try ensureTypeReady(sig.returnType, ctx: &ctx)
                    }
                }
            }
            for structName in raw.structOrder {
                if let st = ctx.program.env.scopes[scopeIdx].structs[structName] {
                    try ctx.withSavedState { ctx in
                        for tp in st.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                        for f in st.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    }
                }
            }
            for unionName in raw.unionOrder {
                if let u = ctx.program.env.scopes[scopeIdx].unions[unionName] {
                    try ctx.withSavedState { ctx in
                        for tp in u.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                        for (_, assocT) in u.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                        for v in u.variants {
                            for f in v.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                        }
                        for m in u.rawMethods {
                            for p in m.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                        }
                        for op in u.rawOperators {
                            for p in op.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(op.returnType, ctx: &ctx)
                        }
                    }
                }
            }
            for objectName in raw.objectOrder {
                if let obj = ctx.program.env.scopes[scopeIdx].objects[objectName] {
                    try ctx.withSavedState { ctx in
                        for tp in obj.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                        for (_, assocT) in obj.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                        for f in obj.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                        if let initDef = obj.initializer {
                            for p in initDef.params { try ensureTypeReady(p.type, ctx: &ctx) }
                        }
                        for m in obj.rawMethods {
                            for p in m.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                        }
                        for op in obj.rawOperators {
                            for p in op.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(op.returnType, ctx: &ctx)
                        }
                    }
                }
            }
            for ntName in raw.newtypeOrder {
                if let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] {
                    try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
                }
            }
            for gaName in raw.genericAliasOrder {
                if let ga = ctx.program.env.scopes[scopeIdx].genericAliases[gaName] {
                    try ctx.withSavedState { ctx in
                        for tp in ga.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                        try ensureTypeReady(ga.target, ctx: &ctx)
                    }
                }
            }
            for (_, aliasType) in resolvedAliasTypes {
                try ensureTypeReady(aliasType, ctx: &ctx)
            }
        }

        if let afterPass3_7 {
            try afterPass3_7(&mutableStatements, &ctx)
        }
        if stopAfterSignatures {
            return []
        }

        // Pass 4: Type-check and lower statements.
        if isTopLevelProgram {
            var loweredModuleConsts: [LilaStmt] = []
            var loweredEntryGlobals: [LilaStmt] = []
            let savedTopStrictness = ctx.callable.strictness
            for stmt in mutableStatements {
                switch stmt {
                case .letDecl(_, let name, _, _):
                    let isModuleConst: Bool
                    if let tree = ctx.program.env.moduleTree, let info = tree.declVisibilityMap[name] {
                        isModuleConst = (info.ownerModule != tree.entryModuleID)
                    } else {
                        isModuleConst = false
                    }
                    ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.program.entryStrictness
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        if isModuleConst {
                            loweredModuleConsts.append(lowered)
                        } else {
                            loweredEntryGlobals.append(lowered)
                        }
                    }
                case .varDecl(let name, _, _):
                    ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.program.entryStrictness
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredEntryGlobals.append(lowered)
                    }
                default:
                    break
                }
            }
            ctx.callable.strictness = savedTopStrictness
            var loweredDecls: [LilaStmt] = []
            var loweredComptimeBlocks: [LilaStmt] = []
            for (stmtIdx, stmt) in mutableStatements.enumerated() {
                switch stmt {
                case .letDecl, .varDecl:
                    continue
                case .comptimeBlock:
                    let prevStrictness = ctx.callable.strictness
                    ctx.callable.strictness = ctx.program.topLevelComptimeStrictness[stmtIdx] ?? ctx.program.entryStrictness
                    defer { ctx.callable.strictness = prevStrictness }
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredComptimeBlocks.append(lowered)
                    }
                default:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredDecls.append(lowered)
                    }
                }
            }
            let topMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
            var monoTypesAndFuncs: [LilaStmt] = []
            var monoLets: [LilaStmt] = []
            var monoComptimes: [LilaStmt] = []
            for m in topMonos {
                switch m {
                case .letDecl: monoLets.append(m)
                case .comptimeBlock: monoComptimes.append(m)
                default: monoTypesAndFuncs.append(m)
                }
            }
            return loweredDecls + monoTypesAndFuncs + monoLets + loweredModuleConsts + monoComptimes + loweredComptimeBlocks + loweredEntryGlobals
        }

        var loweredStatements: [LilaStmt] = []
        for (stmtIdx, stmt) in mutableStatements.enumerated() {
            let prevStrictness = ctx.callable.strictness
            if isInteractiveRoot, case .comptimeBlock = stmt {
                ctx.callable.strictness = ctx.program.topLevelComptimeStrictness[stmtIdx] ?? ctx.program.entryStrictness
            }
            defer { ctx.callable.strictness = prevStrictness }
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                if !isInteractiveRoot, let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
                loweredStatements.append(lowered)
            } else {
                if !isInteractiveRoot, let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
            }
        }
        let remainingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        if isInteractiveRoot {
            var monoTypesAndFuncs: [LilaStmt] = []
            var monoLets: [LilaStmt] = []
            var monoComptimes: [LilaStmt] = []
            for m in remainingMonos {
                switch m {
                case .letDecl: monoLets.append(m)
                case .comptimeBlock: monoComptimes.append(m)
                default: monoTypesAndFuncs.append(m)
                }
            }
            return monoTypesAndFuncs + monoLets + monoComptimes + loweredStatements
        }
        return loweredStatements + remainingMonos
    }

    static func validateTypespecExprGenerics(
        _ expr: LilaTypespecExpr,
        activeTypeParams: [String: LilaTypespecExpr?],
        ctx: inout CheckContext
    ) throws {
        switch expr {
        case .named(let name, let args):
            if let def = ctx.program.env.lookupTypespec(name) {
                guard args.count == def.typeParams.count else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name,
                        expected: def.typeParams.count,
                        actual: args.count
                    )
                }
                try ctx.withSavedState { ctx in
                    for (k, v) in activeTypeParams { ctx.callable.activeTypeParams[k] = v }
                    for arg in args { try ensureTypeReady(arg, ctx: &ctx) }
                }
            }
        case .behavioral(let members):
            try ctx.withSavedState { ctx in
                for (k, v) in activeTypeParams { ctx.callable.activeTypeParams[k] = v }
                for m in members {
                    switch m {
                    case .associatedType(_, let constraint):
                        if let c = constraint {
                            try validateTypespecExprGenerics(c, activeTypeParams: activeTypeParams, ctx: &ctx)
                        }
                    case .field(_, _, let t):
                        try ensureTypeReady(t, ctx: &ctx)
                    case .method(_, _, _, let params, let ret):
                        for p in params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(ret, ctx: &ctx)
                    case .operatorReq(_, _, let params, let ret):
                        for p in params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(ret, ctx: &ctx)
                    }
                }
            }
        case .intersection(let l, let r), .union(let l, let r):
            try validateTypespecExprGenerics(l, activeTypeParams: activeTypeParams, ctx: &ctx)
            try validateTypespecExprGenerics(r, activeTypeParams: activeTypeParams, ctx: &ctx)
        }
    }

}
