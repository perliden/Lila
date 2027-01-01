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
        let isSingleExprBody: Bool
        let body: [LilaStmt]
        let whereDecls: [LilaStmt]
    }

    struct RawScopeDecls {
        // `*Order` arrays mirror insertion into the dictionaries; passes that emit diagnostics
        // or monomorphizations iterate these arrays because dictionaries have no stable order.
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

    static func enforceDefiniteReturn(
        body: [LilaStmt],
        returnType: LilaType,
        callableName: String
    ) throws {
        try DefiniteReturnAudit.enforceDefiniteReturn(
            body: body,
            returnType: returnType,
            callableName: callableName
        )
    }

    static func checkStatementList(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool = false,
        isInteractiveRoot: Bool = false,
        statementSpans: [SourceSpan?] = [],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        if !isTopLevelProgram && !isInteractiveRoot {
            let hasDecls = statements.contains { stmtIsLocalDeclaration($0) }
            if !hasDecls {
                return try checkExecutableStatementsOnly(statements, ctx: &ctx)
            }
        }
        return try checkStatementListWithDeclarations(
            statements,
            isTopLevelProgram: isTopLevelProgram,
            isInteractiveRoot: isInteractiveRoot,
            statementSpans: statementSpans,
            ctx: &ctx
        )
    }

    private static func stmtIsLocalDeclaration(_ stmt: LilaStmt) -> Bool {
        switch stmt {
        case .typespecDecl, .structDecl, .unionDecl, .objectDecl, .funcDecl,
             .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl:
            return true
        case .allowWarnings(let payload):
            return stmtIsLocalDeclaration(payload.stmt)
        case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
             .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
             .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
             .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
             .returnStmt, .block, .matchStmt, .comptimeBlock, .comptimeIf, .comptimeMatch, .closureDecl,
             .stmtWithWhere, .expr:
            return false
        }
    }

    static func checkExecutableStatementsOnly(
        _ statements: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        let scopeIdx = ctx.program.env.scopes.count - 1
        var loweredStatements: [LilaStmt] = []
        for stmt in statements {
            let lowered = try checkStatement(stmt, ctx: &ctx)
            if let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                loweredStatements.append(contentsOf: pendingMonos)
            }
            if !ctx.emittedStatementWhereStmts.isEmpty {
                loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
            }
            if let lowered {
                loweredStatements.append(lowered)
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
        statementSpans: [SourceSpan?] = [],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        var mutableStatements = statements
        ctx.program.typeQueryGeneration &+= 1
        ctx.program.typeQueryMemo.clear()
        // Pass 1: Collect raw declarations in the current scope.
        let scopeIdx = ctx.program.env.scopes.count - 1
        let currentScope = ctx.program.env.scopes[scopeIdx]
        let raw = try collectRawScopeDeclarations(statements, currentScope: currentScope, ctx: ctx)

        // Pass 2: Resolve newtypes, aliases, aliasTypes, and typespecs with cycle detection.
        let rawLookup = RawDeclLookup(raw: raw)

        for tsName in raw.typespecOrder {
            try withDeclarationSyntaxContext(name: tsName, kind: "typespec", ctx: &ctx) { ctx in
                _ = try rawLookup.resolveSymbolName(tsName, originatingAlias: nil, ctx: ctx)
            }
        }
        for ntName in raw.newtypeOrder {
            try withDeclarationSyntaxContext(
                name: ntName,
                kind: "newtype",
                anchorType: raw.newtypes[ntName]?.underlyingType,
                ctx: &ctx
            ) { ctx in
                _ = try rawLookup.resolveSymbolName(ntName, originatingAlias: nil, ctx: ctx)
            }
        }
        for aliasName in raw.aliasOrder {
            try withDeclarationSyntaxContext(name: aliasName, kind: "alias", ctx: &ctx) { ctx in
                _ = try rawLookup.resolveSymbolName(aliasName, originatingAlias: aliasName, ctx: ctx)
            }
        }
        for aliasTypeName in raw.aliasTypeOrder {
            try withDeclarationSyntaxContext(
                name: aliasTypeName,
                kind: "alias",
                anchorType: raw.aliasTypes[aliasTypeName],
                ctx: &ctx
            ) { ctx in
                _ = try rawLookup.resolveSymbolName(aliasTypeName, originatingAlias: aliasTypeName, ctx: ctx)
            }
        }
        for gaName in raw.genericAliasOrder {
            try withDeclarationSyntaxContext(
                name: gaName,
                kind: "alias",
                anchorType: raw.genericAliases[gaName]?.target,
                ctx: &ctx
            ) { ctx in
                _ = try rawLookup.resolveRawGenericAlias(gaName, ctx: ctx)
            }
        }

        // Commit resolved typespecs, newtypes, and aliases into current scope before Pass 3.
        var introducedLocalTypespec = !rawLookup.resolvedTypespecs.isEmpty
        for (name, tsDef) in rawLookup.resolvedTypespecs {
            ctx.program.env.scopes[scopeIdx].typespecs[name] = tsDef
        }
        for (name, ntDef) in rawLookup.resolvedNewtypes {
            ctx.program.env.scopes[scopeIdx].newtypes[name] = ntDef
        }
        for (name, gaDef) in rawLookup.resolvedGenericAliases {
            ctx.program.env.scopes[scopeIdx].genericAliases[name] = gaDef
        }
        ctx.program.typeQueryGeneration &+= 1
        ctx.program.typeQueryMemo.clear()
        let savedDeferFunctionConstants = ctx.program.deferFunctionConstants
        let savedDidDeferInstantiation = ctx.program.didDeferInstantiation
        defer {
            ctx.program.deferFunctionConstants = savedDeferFunctionConstants
            ctx.program.didDeferInstantiation = savedDidDeferInstantiation
            if !isTopLevelProgram && !isInteractiveRoot && introducedLocalTypespec {
                ctx.program.capabilitiesCache.clear()
            }
        }
        ctx.program.deferFunctionConstants = true
        ctx.program.didDeferInstantiation = false
        var pendingLocalFunctionAliases: [(aliasName: String, targetName: String)] = []
        for aliasName in raw.aliasOrder {
            guard let resolved = rawLookup.resolvedAliases[aliasName] else { continue }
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
                if let pending = rawLookup.pendingGenericFunctionAliases[targetName] {
                    rawLookup.pendingGenericFunctionAliases[aliasName] = PendingGenericFunctionAlias(
                        name: aliasName,
                        aliasTypeParams: pending.aliasTypeParams,
                        target: pending.target,
                        targetTypeArgs: pending.targetTypeArgs
                    )
                }
            case .existingGenericFunctionAlias(let gfa):
                let canonicalAliasName = (ctx.program.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                    ? ctx.freshSyntheticName(for: aliasName)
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
            // Clear entries computed before the new typespec/alias entries were visible;
            // local scopes clear again on exit so capabilities tied to them do not leak outward.
            ctx.program.capabilitiesCache.clear()
        }
        for (aliasName, resolvedType) in rawLookup.resolvedAliasTypes {
            ctx.program.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
        }

        // Pass 3.1: Resolve struct headers.
        for structName in raw.structOrder {
            guard let rawStruct = raw.structs[structName] else {
                throw LilaCompileError.invalidControlFlow("missing raw struct declaration '\(structName)'")
            }
            try withDeclarationSyntaxContext(name: structName, kind: "struct", ctx: &ctx) { ctx in
                let resolvedTypeParams = try rawLookup.resolveTypeParams(rawStruct.typeParams, ctx: ctx)
                let (resolvedFields, resolvedConformances) = try ctx.withSavedState { ctx -> ([LilaStructField], [LilaTypespecRef]) in
                    if ctx.program.env.stdlibCanonicalNames.contains(structName) {
                        ctx.callable.isInsideStdlib = true
                    }
                    ctx.bindTypeParams(resolvedTypeParams)
                    let selfType: LilaType = resolvedTypeParams.isEmpty
                        ? .custom(structName)
                        : .generic(name: structName, args: resolvedTypeParams.map { .custom($0.name) })
                    ctx.callable.selfType = selfType

                    var seenFields = Set<String>()
                    var fields: [LilaStructField] = []
                    fields.reserveCapacity(rawStruct.fields.count)
                    for (fieldIndex, field) in rawStruct.fields.enumerated() {
                        let fieldContainer = ctx.syntaxContext?.fieldSpan(index: fieldIndex, name: field.name)
                        if seenFields.contains(field.name) {
                            try withHeaderSpanContext(
                                containerSpan: fieldContainer,
                                anchorType: nil,
                                ctx: &ctx
                            ) { ctx in
                                _ = ctx
                                throw LilaCompileError.duplicateMember(type: structName, member: field.name)
                            }
                        }
                        seenFields.insert(field.name)
                        let resolvedField = try withHeaderSpanContext(
                            containerSpan: fieldContainer,
                            anchorType: field.type,
                            ctx: &ctx
                        ) { ctx -> LilaStructField in
                            let t = try rawLookup.resolveTypeWithActiveContext(field.type, allowSelf: false, ctx: ctx)
                            if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                                throw LilaCompileError.voidVariable(field.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "struct field '\(structName).\(field.name)'")
                            return LilaStructField(name: field.name, type: t)
                        }
                        fields.append(resolvedField)
                    }
                    let conformances = try rawLookup.resolveConformances(rawStruct.conformances, allowSelf: true, ctx: ctx)
                    return (fields, conformances)
                }

                ctx.program.env.scopes[scopeIdx].structs[structName] = CheckedStructDef(
                    isLocal: rawStruct.isLocal,
                    name: structName,
                    typeParams: resolvedTypeParams,
                    conformances: resolvedConformances,
                    fields: resolvedFields,
                    deinitBody: rawStruct.deinitBody,
                    definingScopeDepth: scopeIdx,
                    isIsolatedWhereType: ctx.whereCheckContext?.isInsideIsolatedObject ?? false
                )
            }
        }

        // Pass 3.1b: Resolve union headers (associated types -> variants -> methods -> operators -> conformances).
        for unionName in raw.unionOrder {
            guard let rawUnion = raw.unions[unionName] else {
                throw LilaCompileError.invalidControlFlow("missing raw union declaration '\(unionName)'")
            }
            try withDeclarationSyntaxContext(name: unionName, kind: "union", ctx: &ctx) { ctx in
                try resolveUnionHeader(
                    unionName: unionName,
                    rawUnion: rawUnion,
                    rawLookup: rawLookup,
                    scopeIdx: scopeIdx,
                    ctx: &ctx
                )
            }
        }

        // Pass 3.2: Resolve object headers (associated types -> fields -> init -> methods -> operators -> conformances).
        for objectName in raw.objectOrder {
            guard let rawObj = raw.objects[objectName] else {
                throw LilaCompileError.invalidControlFlow("missing raw object declaration '\(objectName)'")
            }
            try withDeclarationSyntaxContext(name: objectName, kind: "object", ctx: &ctx) { ctx in
                try resolveObjectHeader(
                    objectName: objectName,
                    rawObj: rawObj,
                    rawLookup: rawLookup,
                    scopeIdx: scopeIdx,
                    ctx: &ctx
                )
            }
        }

        // Pass 3.2b: Reject directly or mutually recursive non-union value types (structs/objects/newtypes).
        try validateValueTypeAcyclicity(raw: raw, scopeIdx: scopeIdx, ctx: &ctx)

        // Pass 3.2c: Reject recursive unions that declare `<local? T>` or carry local payloads.
        for unionName in raw.unionOrder {
            if let u = ctx.program.env.scopes[scopeIdx].unions[unionName],
               isUnionRecursive(unionName, env: ctx.program.env) {
                if let localTP = u.typeParams.first(where: \.allowsLocal) {
                    throw LilaCompileError.pointerError(
                        "recursive union '\(unionName)' cannot declare '<local? \(localTP.name)>' type parameter; recursive unions require heap indirection"
                    )
                }
                for v in u.variants {
                    for f in v.fields {
                        if containsLocalType(f.type, env: ctx.program.env) {
                            throw LilaCompileError.pointerError(
                                "recursive union '\(unionName)' cannot contain local type '\(f.type.descriptionName)' in variant '\(v.name).\(f.name)'"
                            )
                        }
                    }
                }
            }
        }

        // Pass 3.3: Resolve newtype conformances.
        for ntName in raw.newtypeOrder {
            guard let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] else { continue }
            try withDeclarationSyntaxContext(name: ntName, kind: "newtype", ctx: &ctx) { ctx in
                try ctx.withSavedState { ctx in
                    ctx.callable.selfType = .custom(ntName)
                    let resolvedConformances = try rawLookup.resolveConformances(nt.conformances, allowSelf: true, ctx: ctx)
                    ctx.program.env.scopes[scopeIdx].newtypes[ntName] = CheckedNewtypeDef(
                        name: nt.name,
                        immediateUnderlying: nt.immediateUnderlying,
                        baseRuntimeType: nt.baseRuntimeType,
                        conformances: resolvedConformances
                    )
                }
            }
        }

        // Pass 3.5: Validate generic type applications across typespecs/aliases/newtypes/structs/objects,
        // and verify ALL typespec conformances.
        try validateResolvedTypeDeclarations(
            raw: raw,
            rawLookup: rawLookup,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )

        // Pass 3.6: Resolve function signatures.
        try resolveFunctionSignatures(
            raw: raw,
            rawLookup: rawLookup,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )

        // Pass 3.7: Resolve local function aliases and generic function aliases.
        try commitPendingFunctionAliases(
            raw: raw,
            pendingLocalFunctionAliases: pendingLocalFunctionAliases,
            rawLookup: rawLookup,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )
        // All local function signatures are committed; stop deferring function-constant instantiation.
        ctx.program.deferFunctionConstants = savedDeferFunctionConstants
        try finalizeGenericFunctionAliasComptimeArgs(raw: raw, scopeIdx: scopeIdx, ctx: &ctx)
        let preloadedStdlibGroups: PreloadedStdlibSignatureGroups? =
            (isTopLevelProgram && ctx.program.preloadedStdlibHeaders && !stopAfterSignatures)
            ? collectPreloadedStdlibSignatureGroups(statements, ctx: ctx)
            : nil
        if ctx.program.didDeferInstantiation || preloadedStdlibGroups != nil {
            ctx.program.didDeferInstantiation = false
            // Function constants are now resolvable; complete any instantiation postponed above.
            try retryDeferredInstantiations(
                raw: raw,
                rawLookup: rawLookup,
                scopeIdx: scopeIdx,
                preloadedStdlibGroups: preloadedStdlibGroups,
                ctx: &ctx
            )
        }

        ctx.program.typeQueryGeneration &+= 1
        ctx.program.typeQueryMemo.clear()
        if let afterPass3_7 {
            try afterPass3_7(&mutableStatements, &ctx)
        }
        if stopAfterSignatures {
            return []
        }

        // Pass 4: Type-check and lower statements.
        if isTopLevelProgram {
            return try lowerTopLevelStatements(
                mutableStatements,
                scopeIdx: scopeIdx,
                statementSpans: statementSpans,
                ctx: &ctx
            )
        }
        return try lowerNestedStatements(
            mutableStatements,
            scopeIdx: scopeIdx,
            isInteractiveRoot: isInteractiveRoot,
            statementSpans: isInteractiveRoot ? statementSpans : [],
            ctx: &ctx
        )
    }

    private static func firstPatternBindingName(_ pattern: LilaPattern) -> String? {
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            return name
        case .tuple(let subs), .variant(_, _, let subs):
            for sub in subs {
                if let found = firstPatternBindingName(sub) { return found }
            }
            return nil
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            return nil
        }
    }

    private static func collectPatternBindingNames(_ pattern: LilaPattern, into names: inout [String]) {
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            names.append(name)
        case .tuple(let subs):
            for sub in subs { collectPatternBindingNames(sub, into: &names) }
        case .variant(_, _, let subs):
            for sub in subs { collectPatternBindingNames(sub, into: &names) }
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private static func collectRawScopeDeclarations(
        _ statements: [LilaStmt],
        currentScope: LilaTypeScope,
        ctx: CheckContext
    ) throws -> RawScopeDecls {
        var raw = RawScopeDecls()
        var declaredSymbols = Set<String>()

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
            let rawStmt = stmt.unwrappingAllow.stmt
            if ctx.program.preloadedStdlibHeaders,
               ctx.program.env.scopes.count == 1,
               let preloadedName = emittedDeclarationName(rawStmt),
               ctx.program.env.stdlibCanonicalNames.contains(preloadedName) {
                continue
            }
            let syntaxContext = syntaxDiagnosticContext(
                forRawStatement: rawStmt,
                in: ctx.program.env.moduleTree
            ) ?? ctx.syntaxContext
            do {
            switch rawStmt {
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

            case .funcDecl(_, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
                try registerSymbol(name)
                raw.funcs[name] = RawFuncDecl(
                    annotations: annotations,
                    isComptime: isComptime,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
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
                // Duplicate variable-vs-variable bindings are left to Pass 4 (`duplicateVariable`);
                // this pass only rejects collisions with declarations in the same list or scope.
                if declaredSymbols.contains(name) || currentScope.hasDeclarationNamed(name) {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                raw.varNames.insert(name)

            case .letDestructure(_, let pattern, _, _):
                var names: [String] = []
                collectPatternBindingNames(pattern, into: &names)
                for name in names {
                    if declaredSymbols.contains(name) || currentScope.hasDeclarationNamed(name) {
                        throw LilaCompileError.duplicateDeclaration(name)
                    }
                    raw.varNames.insert(name)
                }

            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
                 .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
                 .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
                 .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
                 .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                break
            }
            } catch let error as LilaCompileError {
                throw attachParserDiagnosticSpanIfNeeded(error, context: syntaxContext)
            }
        }
        return raw
    }

    private static func resolveMemberParam(
        _ param: LilaParam,
        seenParams: inout Set<String>,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        contextDesc: String,
        includeMutable: Bool,
        ctx: CheckContext
    ) throws -> LilaParam {
        if seenParams.contains(param.name) {
            throw LilaCompileError.duplicateParameter(param.name)
        }
        seenParams.insert(param.name)
        let t = try substituteType(
            try rawLookup.resolveTypeWithActiveContext(param.type, allowSelf: true, ctx: ctx),
            map: [:],
            selfType: selfType,
            ctx: ctx
        )
        if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
            throw LilaCompileError.voidVariable(param.name)
        }
        try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: contextDesc)
        return LilaParam(
            name: param.name,
            type: t,
            isTake: param.isTake,
            isComptime: param.isComptime,
            isMutable: includeMutable && param.isMutable,
            defaultValue: param.defaultValue
        )
    }

    private static func resolveAssociatedTypes(
        _ bindings: [LilaAssociatedTypeBinding],
        typeName: String,
        rawLookup: RawDeclLookup,
        ctx: inout CheckContext
    ) throws -> [String: LilaType] {
        var assocMap: [String: LilaType] = [:]
        for binding in bindings {
            if assocMap[binding.name] != nil {
                throw LilaCompileError.duplicateMember(type: typeName, member: binding.name)
            }
            let resolvedAssoc = try rawLookup.resolveType(
                binding.type,
                typeParamNames: Set(ctx.callable.activeTypeParams.keys),
                allowSelf: false,
                ctx: ctx
            )
            if resolvedAssoc == .void || ctx.program.env.eraseToRuntimeType(resolvedAssoc) == .void {
                throw LilaCompileError.voidVariable(binding.name)
            }
            assocMap[binding.name] = resolvedAssoc
        }
        return assocMap
    }

    private static func resolveUnionHeader(
        unionName: String,
        rawUnion: RawUnionDecl,
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        try validateAnnotations(rawUnion.annotations, context: "union '\(unionName)'", allowForbidSideEffects: true)
        let unionDefault = rawUnion.annotations.effectiveEffects(default: .unannotatedDefault)
        let resolvedTypeParams = try rawLookup.resolveTypeParams(rawUnion.typeParams, ctx: ctx)
        try ctx.withSavedState { ctx in
            if ctx.program.env.stdlibCanonicalNames.contains(unionName) {
                ctx.callable.isInsideStdlib = true
            }
            ctx.bindTypeParams(resolvedTypeParams)
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(unionName)
                : .generic(name: unionName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.callable.selfType = selfType

            let outerAssociatedTypes = ctx.callable.associatedTypes
            let assocMap = try resolveAssociatedTypes(
                rawUnion.associatedTypes,
                typeName: unionName,
                rawLookup: rawLookup,
                ctx: &ctx
            )
            ctx.callable.associatedTypes = outerAssociatedTypes.merging(assocMap) { _, own in own }
            let resolvedVariants = try resolveUnionVariants(
                rawUnion: rawUnion,
                unionName: unionName,
                rawLookup: rawLookup,
                selfType: selfType,
                ctx: &ctx
            )
            let variantNames = Set(rawUnion.variants.map(\.name))
            let resolvedMethods = try resolveUnionMethods(
                rawUnion: rawUnion,
                unionName: unionName,
                unionDefault: unionDefault,
                rawLookup: rawLookup,
                selfType: selfType,
                variantNames: variantNames,
                ctx: &ctx
            )
            let resolvedOperators = try resolveUnionOperators(
                rawUnion: rawUnion,
                unionName: unionName,
                unionDefault: unionDefault,
                rawLookup: rawLookup,
                selfType: selfType,
                ctx: &ctx
            )

            let resolvedConformances = try rawLookup.resolveConformances(rawUnion.conformances, allowSelf: true, ctx: ctx)
            let uCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.freshSyntheticName(for: unionName)
                : unionName

            ctx.program.env.scopes[scopeIdx].unions[unionName] = CheckedUnionDef(
                annotations: rawUnion.annotations,
                name: unionName,
                callGraphID: uCallGraphID,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                variants: resolvedVariants,
                methods: resolvedMethods.byName,
                staticMethods: resolvedMethods.staticByName,
                operators: resolvedOperators.byKey,
                rawMethods: resolvedMethods.rawMethods,
                rawOperators: resolvedOperators.rawOperators,
                definingScopeDepth: scopeIdx,
                isIsolatedWhereType: ctx.whereCheckContext?.isInsideIsolatedObject ?? false
            )
            registerStaticFunctionSignatures(
                ownerCallGraphID: unionName,
                ownerName: unionName,
                ownerTypeParams: resolvedTypeParams,
                methods: resolvedMethods.staticByName,
                scopeIndex: scopeIdx,
                ctx: &ctx
            )
        }
    }

    private static func resolveUnionVariants(
        rawUnion: RawUnionDecl,
        unionName: String,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        ctx: inout CheckContext
    ) throws -> [LilaUnionVariant] {
        var seenVariants = Set<String>()
        return try rawUnion.variants.map { variant in
            if seenVariants.contains(variant.name) {
                throw LilaCompileError.duplicateVariant(union: unionName, variant: variant.name)
            }
            seenVariants.insert(variant.name)
            var seenFields = Set<String>()
            var resolvedFields: [LilaStructField] = []
            resolvedFields.reserveCapacity(variant.fields.count)
            for (fieldIndex, field) in variant.fields.enumerated() {
                let fieldContainer = ctx.syntaxContext?.fieldSpan(index: fieldIndex, name: field.name)
                if seenFields.contains(field.name) {
                    try withHeaderSpanContext(containerSpan: fieldContainer, anchorType: nil, ctx: &ctx) { ctx in
                        _ = ctx
                        throw LilaCompileError.duplicateMember(type: "\(unionName).\(variant.name)", member: field.name)
                    }
                }
                seenFields.insert(field.name)
                let resolvedField = try withHeaderSpanContext(
                    containerSpan: fieldContainer,
                    anchorType: field.type,
                    ctx: &ctx
                ) { ctx -> LilaStructField in
                    let t = try substituteType(
                        try rawLookup.resolveTypeWithActiveContext(field.type, allowSelf: true, ctx: ctx),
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
                resolvedFields.append(resolvedField)
            }
            return LilaUnionVariant(name: variant.name, fields: resolvedFields)
        }
    }

    private static func resolveUnionMethods(
        rawUnion: RawUnionDecl,
        unionName: String,
        unionDefault: LilaEffectSet,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        variantNames: Set<String>,
        ctx: inout CheckContext
    ) throws -> (byName: [String: LilaObjectMethod], staticByName: [String: LilaObjectMethod], rawMethods: [LilaObjectMethod]) {
        var seenMethods = Set<String>()
        var methodMap: [String: LilaObjectMethod] = [:]
        var staticMap: [String: LilaObjectMethod] = [:]
        var resolvedRawMethods: [LilaObjectMethod] = []
        for method in rawUnion.methods {
            if variantNames.contains(method.name) || seenMethods.contains(method.name) {
                throw LilaCompileError.duplicateMember(type: unionName, member: method.name)
            }
            seenMethods.insert(method.name)
            if method.isMutating {
                throw LilaCompileError.invalidOperatorDeclaration("mutating methods are not supported on union '\(unionName)'")
            }
            if method.isStatic && method.isConsuming {
                throw LilaCompileError.invalidOperatorDeclaration("static function '\(unionName).\(method.name)' cannot be consuming")
            }
            _ = try validateAndResolveObjectMemberEffects(
                annotations: method.annotations,
                objectName: unionName,
                memberName: method.name,
                objectDefault: unionDefault,
                objectIsPure: rawUnion.annotations.isPure,
                isMutating: false,
                allowLifetime: true,
                allowAdapts: !rawUnion.typeParams.isEmpty || !method.typeParams.isEmpty
            )
            let resolvedMethodTypeParams = try rawLookup.resolveTypeParams(method.typeParams, ctx: ctx)
            try validateLocalTypeParamConstraints(resolvedMethodTypeParams, env: ctx.program.env)
            try validateTypeParamBounds(resolvedMethodTypeParams, ctx: &ctx)
            let savedStaticTypeParams = ctx.callable.activeTypeParams
            let savedStaticLocalTypeParams = ctx.callable.localTypeParams
            if !resolvedMethodTypeParams.isEmpty { ctx.bindTypeParams(resolvedMethodTypeParams) }
            defer {
                ctx.callable.activeTypeParams = savedStaticTypeParams
                ctx.callable.localTypeParams = savedStaticLocalTypeParams
            }
            var seenParams = Set(resolvedMethodTypeParams.filter(\.isComptime).map(\.name))
            let resolvedParams = try method.params.map { param in
                try resolveMemberParam(
                    param,
                    seenParams: &seenParams,
                    rawLookup: rawLookup,
                    selfType: selfType,
                    contextDesc: "method '\(unionName).\(method.name)'",
                    includeMutable: true,
                    ctx: ctx
                )
            }
            let resolvedRet = try substituteType(
                try rawLookup.resolveTypeWithActiveContext(method.returnType, allowSelf: true, ctx: ctx),
                map: [:],
                selfType: selfType,
                ctx: ctx
            )
            try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(unionName).\(method.name)'")
            let m = LilaObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                receiverKind: method.isConsuming ? .consuming : .readOnly,
                name: method.name,
                params: resolvedParams,
                returnType: resolvedRet,
                isSingleExprBody: method.isSingleExprBody,
                body: method.body,
                whereDecls: method.whereDecls,
                docComment: method.docComment,
                isStatic: method.isStatic,
                isStaticConstant: method.isStaticConstant,
                typeParams: resolvedMethodTypeParams
            )
            if method.isStatic { staticMap[method.name] = m } else { methodMap[method.name] = m }
            resolvedRawMethods.append(m)
        }
        return (byName: methodMap, staticByName: staticMap, rawMethods: resolvedRawMethods)
    }

    private static func resolveUnionOperators(
        rawUnion: RawUnionDecl,
        unionName: String,
        unionDefault: LilaEffectSet,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        ctx: inout CheckContext
    ) throws -> (byKey: [OperatorKey: LilaOperatorDecl], rawOperators: [LilaOperatorDecl]) {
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
                objectIsPure: rawUnion.annotations.isPure,
                allowLifetime: true,
                allowAdapts: !rawUnion.typeParams.isEmpty
            )
            for param in opDecl.params where param.isTake {
                throw LilaCompileError.pointerError(
                    "operator '\(opDecl.op.rawValue)' on '\(unionName)' cannot declare 'take' parameter '\(param.name)'; operator application cannot express explicit consumption"
                )
            }
            var seenParams = Set<String>()
            let resolvedParams = try opDecl.params.map { param in
                try resolveMemberParam(
                    param,
                    seenParams: &seenParams,
                    rawLookup: rawLookup,
                    selfType: selfType,
                    contextDesc: "operator '\(opDecl.op.rawValue)' on '\(unionName)'",
                    includeMutable: true,
                    ctx: ctx
                )
            }
            if !resolvedParams.contains(where: { $0.type == selfType }) {
                throw LilaCompileError.invalidOperatorDeclaration(
                    "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(unionName)' must have type 'Self'"
                )
            }
            let resolvedRet = try substituteType(
                try rawLookup.resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true, ctx: ctx),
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
                isSingleExprBody: opDecl.isSingleExprBody,
                body: opDecl.body,
                whereDecls: opDecl.whereDecls
            )
            operatorMap[key] = resolvedOp
            resolvedRawOperators.append(resolvedOp)
        }
        return (byKey: operatorMap, rawOperators: resolvedRawOperators)
    }

    private static func validateSynchronizedObjectEffects(
        annotations: LilaAnnotations,
        subject: String
    ) throws {
        guard let se = annotations.sideEffects,
              se.violatesForbiddenMask(.synchronizedObjectForbidden) else {
            return
        }
        let offending = se.intersection(.synchronizedObjectForbidden).canonicalString
        if annotations.isForbidSideEffects {
            throw LilaCompileError.synchronizedObjectError(
                "\(subject) cannot allow '\(offending)' side effects; effective set is '@effects(\(se.canonicalString))'"
            )
        }
        throw LilaCompileError.synchronizedObjectError(
            "\(subject) cannot declare '\(offending)' side effects, found '@effects(\(se.canonicalString))'"
        )
    }

    private static func validateSynchronizedObjectHeader(
        objectName: String,
        rawObj: RawObjectDecl
    ) throws {
        guard rawObj.isSynchronized else { return }
        if rawObj.annotations.isPure {
            throw LilaCompileError.synchronizedObjectError(
                "synchronized object '\(objectName)' cannot be marked '@effects(Pure)'"
            )
        }
        try validateSynchronizedObjectEffects(
            annotations: rawObj.annotations,
            subject: "synchronized object '\(objectName)'"
        )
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

    private static func resolveObjectHeader(
        objectName: String,
        rawObj: RawObjectDecl,
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        try validateAnnotations(rawObj.annotations, context: "object '\(objectName)'", allowForbidSideEffects: true)
        try validateSynchronizedObjectHeader(objectName: objectName, rawObj: rawObj)
        let objDefault = rawObj.annotations.effectiveEffects(default: rawObj.isSynchronized ? .contained : .unannotatedDefault)
        let resolvedTypeParams = try rawLookup.resolveTypeParams(rawObj.typeParams, ctx: ctx)
        try ctx.withSavedState { ctx in
            // Keep any pushed where-scope alive through object member resolution, and always
            // pop it even if where-signature checking or validation throws.
            var objWhereScopeIdx: Int?
            defer {
                if let idx = objWhereScopeIdx {
                    _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: idx)
                    ctx.popScope()
                }
            }
            if ctx.program.env.stdlibCanonicalNames.contains(objectName) {
                ctx.callable.isInsideStdlib = true
            }
            if !rawObj.whereDecls.isEmpty {
                ctx.program.env.pushScope()
                let whereScopeIdx = ctx.program.env.scopes.count - 1
                objWhereScopeIdx = whereScopeIdx
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: objectName,
                    enclosingAllowedEffects: objDefault,
                    isInsideIsolatedObject: rawObj.isIsolated
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: whereScopeIdx,
                    enclosingDisplayName: objectName
                )
                ctx.bindTypeParams([], clearExisting: true)
                _ = try checkStatementListWithDeclarations(
                    rawObj.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    stopAfterSignatures: true,
                    ctx: &ctx
                )
                ctx.program.env.objectWhereScopes[objectName] = ctx.program.env.scopes[whereScopeIdx]
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
                let rawPrivateWhereTypes = privateWhereTypeNames(in: ctx.program.env.scopes[whereScopeIdx])
                try validateObjectWhereVisibilityAndInitRules(
                    objectName: objectName,
                    privateWhereTypes: rawPrivateWhereTypes,
                    associatedTypes: rawObj.associatedTypes.map { ($0.name, $0.type) },
                    fields: rawObj.fields,
                    initializer: rawObj.initializer,
                    methods: rawObj.methods,
                    operators: rawObj.operators
                )
            }
            ctx.bindTypeParams(resolvedTypeParams)
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(objectName)
                : .generic(name: objectName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.callable.selfType = selfType

            let outerAssociatedTypes = ctx.callable.associatedTypes
            let assocMap = try resolveAssociatedTypes(
                rawObj.associatedTypes,
                typeName: objectName,
                rawLookup: rawLookup,
                ctx: &ctx
            )
            ctx.callable.associatedTypes = outerAssociatedTypes.merging(assocMap) { _, own in own }

            var seenMembers = Set<String>()
            let resolvedFields = try resolveObjectFields(
                rawObj: rawObj,
                objectName: objectName,
                rawLookup: rawLookup,
                selfType: selfType,
                seenMembers: &seenMembers,
                ctx: &ctx
            )
            let resolvedInit = try resolveObjectInitializer(
                rawObj: rawObj,
                objectName: objectName,
                objDefault: objDefault,
                rawLookup: rawLookup,
                selfType: selfType,
                ctx: &ctx
            )
            if let deinitDef = rawObj.deinitDecl {
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: deinitDef.annotations,
                    objectName: objectName,
                    memberName: "deinit",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
            }
            let resolvedMethods = try resolveObjectMethods(
                rawObj: rawObj,
                objectName: objectName,
                objDefault: objDefault,
                rawLookup: rawLookup,
                selfType: selfType,
                seenMembers: &seenMembers,
                ctx: &ctx
            )
            let resolvedOperators = try resolveObjectOperators(
                rawObj: rawObj,
                objectName: objectName,
                objDefault: objDefault,
                rawLookup: rawLookup,
                selfType: selfType,
                ctx: &ctx
            )
            let resolvedConformances = try rawLookup.resolveConformances(rawObj.conformances, allowSelf: true, ctx: ctx)
            let objCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.freshSyntheticName(for: objectName)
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
                methods: resolvedMethods.byName,
                staticMethods: resolvedMethods.staticByName,
                operators: resolvedOperators.byKey,
                rawMethods: resolvedMethods.rawMethods,
                rawOperators: resolvedOperators.rawOperators,
                whereDecls: rawObj.whereDecls,
                definingScopeDepth: scopeIdx
            )
            registerStaticFunctionSignatures(
                ownerCallGraphID: objectName,
                ownerName: objectName,
                ownerTypeParams: resolvedTypeParams,
                methods: resolvedMethods.staticByName,
                scopeIndex: scopeIdx,
                ctx: &ctx
            )
        }
    }

    private static func resolveObjectFields(
        rawObj: RawObjectDecl,
        objectName: String,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        seenMembers: inout Set<String>,
        ctx: inout CheckContext
    ) throws -> [LilaObjectField] {
        var resolvedFields: [LilaObjectField] = []
        resolvedFields.reserveCapacity(rawObj.fields.count)
        for (fieldIndex, field) in rawObj.fields.enumerated() {
            let fieldContainer = ctx.syntaxContext?.fieldSpan(index: fieldIndex, name: field.name)
            if seenMembers.contains(field.name) {
                try withHeaderSpanContext(containerSpan: fieldContainer, anchorType: nil, ctx: &ctx) { ctx in
                    _ = ctx
                    throw LilaCompileError.duplicateMember(type: objectName, member: field.name)
                }
            }
            seenMembers.insert(field.name)
            let resolvedField = try withHeaderSpanContext(
                containerSpan: fieldContainer,
                anchorType: field.type,
                ctx: &ctx
            ) { ctx -> LilaObjectField in
                try validateRestrictedObjectMemberVisibility(
                    objectName: objectName,
                    isIsolated: rawObj.isIsolated,
                    isSynchronized: rawObj.isSynchronized,
                    memberDesc: "field '\(field.name)'",
                    visibility: field.visibility,
                    allowedVisibilities: field.isMutable ? [.isolated] : [.isolated, .public],
                    reason: field.isMutable
                        ? "mutable fields must be 'isolated'"
                        : "fields must be 'isolated' or 'public let'"
                )
                let t = try substituteType(
                    try rawLookup.resolveTypeWithActiveContext(field.type, allowSelf: true, ctx: ctx),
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
                    defaultValue: field.defaultValue,
                    allowedWarnings: field.allowedWarnings
                )
            }
            resolvedFields.append(resolvedField)
        }
        return resolvedFields
    }

    private static func resolveObjectInitializer(
        rawObj: RawObjectDecl,
        objectName: String,
        objDefault: LilaEffectSet,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaObjectInit? {
        guard let initDef = rawObj.initializer else { return nil }
        try validateRestrictedObjectMemberVisibility(
            objectName: objectName,
            isIsolated: rawObj.isIsolated,
            isSynchronized: rawObj.isSynchronized,
            memberDesc: "initializer 'init'",
            visibility: initDef.visibility,
            allowedVisibilities: [.public],
            reason: "initializers must be 'public'"
        )
        if rawObj.isSynchronized && initDef.annotations.isPure {
            throw LilaCompileError.synchronizedObjectError(
                "initializer of synchronized object '\(objectName)' cannot be marked '@effects(Pure)'"
            )
        }
        if rawObj.isSynchronized {
            try validateSynchronizedObjectEffects(
                annotations: initDef.annotations,
                subject: "initializer of synchronized object '\(objectName)'"
            )
        }
        _ = try validateAndResolveObjectMemberEffects(
            annotations: initDef.annotations,
            objectName: objectName,
            memberName: "init",
            objectDefault: objDefault,
            objectIsPure: rawObj.annotations.isPure,
            allowAdapts: !rawObj.typeParams.isEmpty && !rawObj.isSynchronized
        )
        var seenParams = Set<String>()
        let resolvedParams = try initDef.params.enumerated().map { paramIndex, param in
            let paramContainer = ctx.syntaxContext?.parameterSpan(index: paramIndex, name: param.name)
            return try withHeaderSpanContext(
                containerSpan: paramContainer,
                anchorType: param.type,
                ctx: &ctx
            ) { ctx in
                try resolveMemberParam(
                    param,
                    seenParams: &seenParams,
                    rawLookup: rawLookup,
                    selfType: selfType,
                    contextDesc: "initializer of '\(objectName)'",
                    includeMutable: false,
                    ctx: ctx
                )
            }
        }
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: resolvedParams,
            body: initDef.body,
            whereDecls: initDef.whereDecls
        )
    }

    private static func resolveObjectMethods(
        rawObj: RawObjectDecl,
        objectName: String,
        objDefault: LilaEffectSet,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        seenMembers: inout Set<String>,
        ctx: inout CheckContext
    ) throws -> (byName: [String: LilaObjectMethod], staticByName: [String: LilaObjectMethod], rawMethods: [LilaObjectMethod]) {
        var methodMap: [String: LilaObjectMethod] = [:]
        var staticMap: [String: LilaObjectMethod] = [:]
        var resolvedRawMethods: [LilaObjectMethod] = []
        for method in rawObj.methods {
            if seenMembers.contains(method.name) {
                throw LilaCompileError.duplicateMember(type: objectName, member: method.name)
            }
            seenMembers.insert(method.name)
            if method.isStatic {
                if method.isMutating || method.isConsuming {
                    throw LilaCompileError.invalidOperatorDeclaration("static function '\(objectName).\(method.name)' cannot be mutating or consuming")
                }
                if method.visibility == .isolated || method.visibility == .fileprivate {
                    throw LilaCompileError.invalidOperatorDeclaration("static member '\(objectName).\(method.name)' must be 'public' or 'private'")
                }
            } else {
                try validateRestrictedObjectMemberVisibility(
                    objectName: objectName,
                    isIsolated: rawObj.isIsolated,
                    isSynchronized: rawObj.isSynchronized,
                    memberDesc: "method '\(method.name)'",
                    visibility: method.visibility,
                    allowedVisibilities: [.isolated, .public],
                    reason: "methods must be 'isolated' or 'public'"
                )
                if rawObj.isSynchronized && method.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "method '\(objectName).\(method.name)' of synchronized object cannot be marked '@effects(Pure)'"
                    )
                }
                if rawObj.isSynchronized {
                    try validateSynchronizedObjectEffects(
                        annotations: method.annotations,
                        subject: "method '\(objectName).\(method.name)' of synchronized object"
                    )
                }
                if rawObj.isSynchronized && method.annotations.lifetime != nil {
                    throw LilaCompileError.synchronizedObjectError(
                        "method '\(objectName).\(method.name)' of synchronized object cannot declare '@lifetime(...)'"
                    )
                }
            }
            _ = try validateAndResolveObjectMemberEffects(
                annotations: method.annotations,
                objectName: objectName,
                memberName: method.name,
                objectDefault: objDefault,
                objectIsPure: rawObj.annotations.isPure,
                isMutating: method.isMutating,
                allowLifetime: true,
                allowAdapts: !rawObj.isSynchronized && (!rawObj.typeParams.isEmpty || !method.typeParams.isEmpty)
            )
            let resolvedMethodTypeParams = try rawLookup.resolveTypeParams(method.typeParams, ctx: ctx)
            try validateLocalTypeParamConstraints(resolvedMethodTypeParams, env: ctx.program.env)
            try validateTypeParamBounds(resolvedMethodTypeParams, ctx: &ctx)
            let savedStaticTypeParams = ctx.callable.activeTypeParams
            let savedStaticLocalTypeParams = ctx.callable.localTypeParams
            if !resolvedMethodTypeParams.isEmpty { ctx.bindTypeParams(resolvedMethodTypeParams) }
            defer {
                ctx.callable.activeTypeParams = savedStaticTypeParams
                ctx.callable.localTypeParams = savedStaticLocalTypeParams
            }
            var seenParams = Set(resolvedMethodTypeParams.filter(\.isComptime).map(\.name))
            let resolvedParams = try method.params.map { param in
                try resolveMemberParam(
                    param,
                    seenParams: &seenParams,
                    rawLookup: rawLookup,
                    selfType: selfType,
                    contextDesc: "method '\(objectName).\(method.name)'",
                    includeMutable: true,
                    ctx: ctx
                )
            }
            let resolvedRet = try substituteType(
                try rawLookup.resolveTypeWithActiveContext(method.returnType, allowSelf: true, ctx: ctx),
                map: [:],
                selfType: selfType,
                ctx: ctx
            )
            try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(objectName).\(method.name)'")
            let m = LilaObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                receiverKind: method.receiverKind,
                name: method.name,
                params: resolvedParams,
                returnType: resolvedRet,
                isSingleExprBody: method.isSingleExprBody,
                body: method.body,
                whereDecls: method.whereDecls,
                docComment: method.docComment,
                isStatic: method.isStatic,
                isStaticConstant: method.isStaticConstant,
                typeParams: resolvedMethodTypeParams
            )
            if method.isStatic { staticMap[method.name] = m } else { methodMap[method.name] = m }
            resolvedRawMethods.append(m)
        }
        return (byName: methodMap, staticByName: staticMap, rawMethods: resolvedRawMethods)
    }

    private static func resolveObjectOperators(
        rawObj: RawObjectDecl,
        objectName: String,
        objDefault: LilaEffectSet,
        rawLookup: RawDeclLookup,
        selfType: LilaType,
        ctx: inout CheckContext
    ) throws -> (byKey: [OperatorKey: LilaOperatorDecl], rawOperators: [LilaOperatorDecl]) {
        var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
        var resolvedRawOperators: [LilaOperatorDecl] = []
        for opDecl in rawObj.operators {
            try validateRestrictedObjectMemberVisibility(
                objectName: objectName,
                isIsolated: rawObj.isIsolated,
                isSynchronized: rawObj.isSynchronized,
                memberDesc: "operator '\(opDecl.op.rawValue)'",
                visibility: opDecl.visibility,
                allowedVisibilities: [.public],
                reason: "custom operators must be 'public'"
            )
            let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
            if operatorMap[key] != nil {
                throw LilaCompileError.duplicateMember(type: objectName, member: "operator \(opDecl.op.rawValue)")
            }
            _ = try validateAndResolveObjectMemberEffects(
                annotations: opDecl.annotations,
                objectName: objectName,
                memberName: "operator \(opDecl.op.rawValue)",
                objectDefault: objDefault,
                objectIsPure: rawObj.annotations.isPure,
                allowLifetime: !rawObj.isSynchronized,
                allowAdapts: !rawObj.typeParams.isEmpty && !rawObj.isSynchronized
            )
            for param in opDecl.params where param.isTake {
                throw LilaCompileError.pointerError(
                    "operator '\(opDecl.op.rawValue)' on '\(objectName)' cannot declare 'take' parameter '\(param.name)'; operator application cannot express explicit consumption"
                )
            }
            var seenParams = Set<String>()
            let resolvedParams = try opDecl.params.map { param in
                try resolveMemberParam(
                    param,
                    seenParams: &seenParams,
                    rawLookup: rawLookup,
                    selfType: selfType,
                    contextDesc: "operator '\(opDecl.op.rawValue)' on '\(objectName)'",
                    includeMutable: true,
                    ctx: ctx
                )
            }
            if !resolvedParams.contains(where: { $0.type == selfType }) {
                throw LilaCompileError.invalidOperatorDeclaration(
                    "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(objectName)' must have type 'Self'"
                )
            }
            let resolvedRet = try substituteType(
                try rawLookup.resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true, ctx: ctx),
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
                isSingleExprBody: opDecl.isSingleExprBody,
                body: opDecl.body,
                whereDecls: opDecl.whereDecls
            )
            operatorMap[key] = resolvedOp
            resolvedRawOperators.append(resolvedOp)
        }
        return (byKey: operatorMap, rawOperators: resolvedRawOperators)
    }

    private static func validateValueTypeAcyclicity(
        raw: RawScopeDecls,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        var provenAcyclicValueTypes = Set<LilaType>()
        let depthLimit = 64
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
            if case .tuple(let elements) = resolved {
                for element in elements {
                    try checkValueTypeAcyclic(
                        element,
                        visiting: &visiting,
                        depth: depth + 1,
                        rootName: rootName,
                        opaqueParams: opaqueParams
                    )
                }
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
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .selfType, .buffer, .moveRoot,
                 .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
                 .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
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
            if visiting.contains(resolved) || depth >= depthLimit {
                throw LilaCompileError.recursiveValueType(depth >= depthLimit ? rootName : typeName)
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
    }

    private static func validateResolvedMethodReturn(
        annotations: LilaAnnotations,
        isMutating: Bool,
        returnType: LilaType,
        callableName: String,
        ctx: inout CheckContext
    ) throws {
        let hasLifetime = effectiveLifetimeSources(
            explicit: annotations.lifetime,
            isMethod: true,
            isMutatingMethod: isMutating,
            returnType: returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) != nil
        try validatePointerType(
            returnType,
            position: hasLifetime ? .returnTypeWithLifetime(callable: callableName) : .returnType(callable: callableName),
            isTake: false,
            ctx: ctx
        )
        try ensureTypeReady(returnType, ctx: &ctx)
    }

    private static func checkTypespecRedundantSideEffects(
        in expr: LilaTypespecExpr,
        level: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings,
        ctx: inout CheckContext
    ) {
        switch expr {
        case .named:
            return
        case .callable(_, let annotations, _, _):
            ctx.program.strictness.checkRedundantSideEffects(
                annotations: annotations,
                level: level,
                suppress: ctx.callable.isInsideStdlib,
                allowedWarnings: ownerAllowedWarnings.union(annotations.allowedWarnings)
            )
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            checkTypespecRedundantSideEffects(in: lhs, level: level, ownerAllowedWarnings: ownerAllowedWarnings, ctx: &ctx)
            checkTypespecRedundantSideEffects(in: rhs, level: level, ownerAllowedWarnings: ownerAllowedWarnings, ctx: &ctx)
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(let annotations, _, _, _, _, _, _, _), .operatorReq(let annotations, _, _, _, _), .staticMethod(let annotations, _, _, _, _, _):
                    ctx.program.strictness.checkRedundantSideEffects(
                        annotations: annotations,
                        level: level,
                        suppress: ctx.callable.isInsideStdlib,
                        allowedWarnings: ownerAllowedWarnings.union(annotations.allowedWarnings)
                    )
                case .associatedType, .field, .staticConstant:
                    break
                }
            }
        }
    }

    private static func validateResolvedTypeDeclarations(
        raw: RawScopeDecls,
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        for tsName in raw.typespecOrder {
            guard let tsDef = rawLookup.resolvedTypespecs[tsName] else { continue }
            try withDeclarationSyntaxContext(name: tsName, kind: "typespec", ctx: &ctx) { ctx in
                try validateLocalTypeParamConstraints(tsDef.typeParams, env: ctx.program.env)
                let paramMap = Dictionary(uniqueKeysWithValues: tsDef.typeParams.map { ($0.name, $0.activeEntry) })
                for tp in tsDef.typeParams {
                    if let c = tp.constraint {
                        try validateTypespecExprGenerics(c, activeTypeParams: paramMap, ctx: &ctx)
                    }
                }
                if let body = tsDef.body {
                    try validateTypespecExprGenerics(body, activeTypeParams: paramMap, ctx: &ctx)
                    let level = ctx.program.declStrictness[tsName] ?? ctx.callable.strictness
                    let allow = ctx.program.declAllowedWarnings[tsName] ?? ctx.callable.allowedWarnings
                    checkTypespecRedundantSideEffects(in: body, level: level, ownerAllowedWarnings: allow, ctx: &ctx)
                }
            }
        }
        for aliasTypeName in raw.aliasTypeOrder {
            guard let aliasType = rawLookup.resolvedAliasTypes[aliasTypeName] else { continue }
            try withDeclarationSyntaxContext(
                name: aliasTypeName,
                kind: "alias",
                anchorType: aliasType,
                ctx: &ctx
            ) { ctx in
                try ctx.withSavedState { ctx in
                    ctx.callable.allowLinkInCurrentTypeDecl = ctx.whereCheckContext?.isInsideIsolatedObject ?? false
                    try ensureTypeReady(aliasType, ctx: &ctx)
                }
            }
        }
        for gaName in raw.genericAliasOrder {
            if let ga = ctx.program.env.scopes[scopeIdx].genericAliases[gaName] {
                try withDeclarationSyntaxContext(
                    name: gaName,
                    kind: "alias",
                    anchorType: ga.target,
                    ctx: &ctx
                ) { ctx in
                    try ctx.withSavedState { ctx in
                        ctx.callable.allowLinkInCurrentTypeDecl = ctx.whereCheckContext?.isInsideIsolatedObject ?? false
                        ctx.bindTypeParams(ga.typeParams)
                        try validateLocalTypeParamConstraints(ga.typeParams, env: ctx.program.env)
                        try validatePointerType(ga.target, position: .localGenericArg(container: gaName, param: gaName), isTake: false, ctx: ctx)
                        try ensureTypeReady(ga.target, ctx: &ctx)
                    }
                }
            }
        }
        for ntName in raw.newtypeOrder {
            if let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] {
                try withDeclarationSyntaxContext(
                    name: ntName,
                    kind: "newtype",
                    anchorType: nt.immediateUnderlying,
                    ctx: &ctx
                ) { ctx in
                    if containsLocalType(nt.immediateUnderlying, env: ctx.program.env) {
                        throw DiagnosticBuilder.newtypeCannotWrapLocal(
                            newtypeName: ntName,
                            underlying: nt.immediateUnderlying
                        )
                    }
                    if let linkHit = containsLinkPtr(nt.immediateUnderlying, env: ctx.program.env) {
                        throw LilaCompileError.pointerError(
                            "newtype '\(ntName)' cannot wrap link-bearing type '\(nt.immediateUnderlying.descriptionName)' (contains '\(linkHit)')"
                        )
                    }
                    if let syncHit = containsSyncPtr(nt.immediateUnderlying, ctx: ctx) {
                        throw LilaCompileError.pointerError(
                            "newtype '\(ntName)' cannot wrap type containing '\(syncHit)' ('\(nt.immediateUnderlying.descriptionName)')"
                        )
                    }
                    try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
                }
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.program.env.scopes[scopeIdx].structs[structName] {
                try withDeclarationSyntaxContext(name: structName, kind: "struct", ctx: &ctx) { ctx in
                    try ctx.withSavedState { ctx in
                        ctx.callable.allowLinkInCurrentTypeDecl = st.isIsolatedWhereType
                        ctx.bindTypeParams(st.typeParams)
                        try validateLocalTypeParamConstraints(st.typeParams, env: ctx.program.env)
                        try validateTypeParamBounds(st.typeParams, ctx: &ctx)
                        for f in st.fields {
                            let pos: PointerTypePosition = st.isLocal
                                ? .localField(owner: structName, name: f.name)
                                : .field(owner: structName, name: f.name)
                            try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                            try ensureTypeReady(f.type, ctx: &ctx)
                        }
                    }
                }
            }
        }
        for unionName in raw.unionOrder {
            if let u = ctx.program.env.scopes[scopeIdx].unions[unionName] {
                try withDeclarationSyntaxContext(name: unionName, kind: "union", ctx: &ctx) { ctx in
                    try ctx.withSavedState { ctx in
                        try validateResolvedUnionDecl(unionName: unionName, u: u, ctx: &ctx)
                    }
                }
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.program.env.scopes[scopeIdx].objects[objectName] {
                try withDeclarationSyntaxContext(name: objectName, kind: "object", ctx: &ctx) { ctx in
                    try ctx.withSavedState { ctx in
                        try validateResolvedObjectDecl(objectName: objectName, obj: obj, ctx: &ctx)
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
    }

    private static func validateResolvedUnionDecl(
        unionName: String,
        u: CheckedUnionDef,
        ctx: inout CheckContext
    ) throws {
        ctx.bindTypeParams(u.typeParams)
        let unionSelfType: LilaType = u.typeParams.isEmpty
            ? .custom(unionName)
            : .generic(name: unionName, args: u.typeParams.map { .custom($0.name) })
        ctx.callable.selfType = unionSelfType
        let unionContainsSync = containsSyncPtr(unionSelfType, ctx: ctx) != nil
        try validateLocalTypeParamConstraints(u.typeParams, env: ctx.program.env)
        try validateTypeParamBounds(u.typeParams, ctx: &ctx)
        for (_, assocT) in u.associatedTypes.sorted(by: { $0.key < $1.key }) {
            try ensureTypeReady(assocT, ctx: &ctx)
        }
        for v in u.variants {
            let savedAllowLink = ctx.callable.allowLinkInCurrentTypeDecl
            ctx.callable.allowLinkInCurrentTypeDecl = u.isIsolatedWhereType
            defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLink }
            for f in v.fields {
                try validatePointerType(f.type, position: .field(owner: "\(unionName).\(v.name)", name: f.name), isTake: false, ctx: ctx)
                try ensureTypeReady(f.type, ctx: &ctx)
            }
        }
        for m in u.rawMethods {
            try validateResolvedUnionMethod(unionName, m, unionContainsSync: unionContainsSync, ctx: &ctx)
        }
        for op in u.rawOperators {
            for p in op.params {
                try validatePointerType(
                    p.type,
                    position: .param(callable: "operator \(op.op.rawValue)", name: p.name),
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable,
                    ctx: ctx
                )
                try ensureTypeReady(p.type, ctx: &ctx)
            }
            try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
            try ensureTypeReady(op.returnType, ctx: &ctx)
            try validateLifetimeAnnotation(
                op.annotations,
                params: op.params,
                isMethod: false,
                isMutating: false,
                returnType: op.returnType,
                callableName: "\(unionName).operator \(op.op.rawValue)",
                ctx: ctx
            )
        }
    }

    private static func validateResolvedObjectDecl(
        objectName: String,
        obj: CheckedObjectDef,
        ctx: inout CheckContext
    ) throws {
        var pushedObjWhere = false
        defer {
            if pushedObjWhere {
                ctx.popScope()
            }
        }
        if let ws = ctx.program.env.objectWhereScopes[objectName] {
            ctx.program.env.scopes.append(ws)
            pushedObjWhere = true
            let privateWhereTypes = privateWhereTypeNames(in: ws)
            try validateObjectWhereVisibilityAndInitRules(
                objectName: objectName,
                privateWhereTypes: privateWhereTypes,
                associatedTypes: obj.associatedTypes.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) },
                fields: obj.fields,
                initializer: obj.initializer,
                methods: obj.rawMethods,
                operators: obj.rawOperators
            )
        }
        ctx.callable.isInsideIsolatedObject = obj.isIsolated
        ctx.bindTypeParams(obj.typeParams)
        ctx.callable.selfType = obj.typeParams.isEmpty
            ? .custom(objectName)
            : .generic(name: objectName, args: obj.typeParams.map { .custom($0.name) })
        try validateLocalTypeParamConstraints(obj.typeParams, env: ctx.program.env)
        try validateTypeParamBounds(obj.typeParams, ctx: &ctx)
        for (_, assocT) in obj.associatedTypes.sorted(by: { $0.key < $1.key }) {
            try ensureTypeReady(assocT, ctx: &ctx)
        }
        for f in obj.fields {
            let savedAllowLink = ctx.callable.allowLinkInCurrentTypeDecl
            ctx.callable.allowLinkInCurrentTypeDecl = obj.isIsolated
            defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLink }
            let pos: PointerTypePosition = obj.isLocal
                ? .localField(owner: objectName, name: f.name)
                : .field(owner: objectName, name: f.name)
            try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
            if objectName != LilaStdlibNames.array && objectName != LilaStdlibNames.fixedArray,
               let syncHit = containsSyncPtr(f.type, ctx: ctx) {
                throw DiagnosticBuilder.cannotStoreSyncPtr(
                    kind: "object",
                    typeName: objectName,
                    memberKind: "field",
                    memberName: f.name,
                    syncHit: syncHit
                )
            }
            if f.visibility == .isolated {
                try validateIsolatedFieldType(f.type, objectName: objectName, fieldName: f.name, isIsolatedObject: obj.isIsolated, ctx: ctx)
            }
            try ensureTypeReady(f.type, ctx: &ctx)
        }
        if obj.isSynchronized {
            try validateSynchronizedObjectFields(objectName: objectName, fields: obj.fields, ctx: ctx)
        } else if obj.isIsolated {
            try validateIsolatedObjectLinkRules(
                objectName: objectName,
                fields: obj.fields,
                initializer: obj.initializer,
                methods: obj.rawMethods,
                operators: obj.rawOperators,
                associatedTypes: obj.associatedTypes.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) },
                ctx: ctx
            )
            try validateRestrictedObjectPublicLetFields(
                objectName: objectName,
                isIsolated: true,
                isSynchronized: false,
                fields: obj.fields,
                ctx: ctx
            )
        }
        if let initDef = obj.initializer {
            for p in initDef.params {
                try validateDefaultParamPosition(p, isTopLevelEntryMain: false)
                try validatePointerType(p.type, position: .param(callable: "\(objectName).init", name: p.name), isTake: p.isTake, ctx: ctx)
                try ensureTypeReady(p.type, ctx: &ctx)
            }
        }
        for m in obj.rawMethods {
            try validateResolvedObjectMethod(objectName, m, obj: obj, ctx: &ctx)
        }
        for op in obj.rawOperators {
            for p in op.params {
                try validatePointerType(
                    p.type,
                    position: .param(callable: "operator \(op.op.rawValue)", name: p.name),
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable,
                    ctx: ctx
                )
                try ensureTypeReady(p.type, ctx: &ctx)
            }
            try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
            try ensureTypeReady(op.returnType, ctx: &ctx)
            try validateLifetimeAnnotation(
                op.annotations,
                params: op.params,
                isMethod: false,
                isMutating: false,
                returnType: op.returnType,
                callableName: "\(objectName).operator \(op.op.rawValue)",
                ctx: ctx
            )
        }
    }

    private static func validateResolvedUnionMethod(
        _ unionName: String,
        _ m: LilaObjectMethod,
        unionContainsSync: Bool,
        ctx: inout CheckContext
    ) throws {
        let savedActive = ctx.callable.activeTypeParams
        let savedLocal = ctx.callable.localTypeParams
        if !m.typeParams.isEmpty { ctx.bindTypeParams(m.typeParams) }
        defer {
            ctx.callable.activeTypeParams = savedActive
            ctx.callable.localTypeParams = savedLocal
        }
        if unionContainsSync {
            let sources = effectiveLifetimeSources(
                explicit: m.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: m.isMutating,
                returnType: m.returnType,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            )
            if sources?.contains(where: { $0.paramName == "self" }) == true {
                throw LilaCompileError.pointerError(
                    "union method '\(unionName).\(m.name)' with sync-bearing union cannot declare or derive '@lifetime(self)'"
                )
            }
        }
        for p in m.params {
            try validateDefaultParamPosition(p, isTopLevelEntryMain: false)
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
        try validateResolvedMethodReturn(
            annotations: m.annotations,
            isMutating: m.isMutating,
            returnType: m.returnType,
            callableName: "\(unionName).\(m.name)",
            ctx: &ctx
        )
    }

    private static func validateResolvedObjectMethod(
        _ objectName: String,
        _ m: LilaObjectMethod,
        obj: CheckedObjectDef,
        ctx: inout CheckContext
    ) throws {
        let savedActive = ctx.callable.activeTypeParams
        let savedLocal = ctx.callable.localTypeParams
        if !m.typeParams.isEmpty { ctx.bindTypeParams(m.typeParams) }
        defer {
            ctx.callable.activeTypeParams = savedActive
            ctx.callable.localTypeParams = savedLocal
        }
        let savedAllowLink = ctx.callable.allowLinkInCurrentTypeDecl
        ctx.callable.allowLinkInCurrentTypeDecl = obj.isIsolated && m.visibility == .isolated
        defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLink }
        for p in m.params {
            try validateDefaultParamPosition(p, isTopLevelEntryMain: false)
            try validatePointerType(p.type, position: .param(callable: "\(objectName).\(m.name)", name: p.name), isTake: p.isTake, isMutable: p.isMutable, ctx: ctx)
            try ensureTypeReady(p.type, ctx: &ctx)
        }
        if obj.isSynchronized {
            try validateSynchronizedMethodNoBorrows(objectName: objectName, method: m, ctx: ctx)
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
        try validateResolvedMethodReturn(
            annotations: m.annotations,
            isMutating: m.isMutating,
            returnType: m.returnType,
            callableName: "\(objectName).\(m.name)",
            ctx: &ctx
        )
    }

    private static func resolveFunctionSignatures(
        raw: RawScopeDecls,
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        for funcName in raw.funcOrder {
            guard let rawFn = raw.funcs[funcName] else {
                throw LilaCompileError.invalidControlFlow("missing raw function declaration '\(funcName)'")
            }
            try withDeclarationSyntaxContext(name: funcName, kind: "func", ctx: &ctx) { ctx in
                let isTopLevelEntryMain = (funcName == "main" && scopeIdx == 0 && !rawFn.isComptime && ctx.whereCheckContext == nil)
                let allowAdapts = !rawFn.typeParams.isEmpty && !rawFn.isComptime && funcName != "main" && !isTopLevelEntryMain
                try validateAnnotations(
                    rawFn.annotations,
                    context: "fn '\(funcName)'",
                    isComptime: rawFn.isComptime,
                    allowLifetime: true,
                    allowForbidSideEffects: isTopLevelEntryMain,
                    allowAdapts: allowAdapts
                )
                var effectiveAnnotations = rawFn.annotations
                var isUnannotatedWhereHelper = false
                // comptime functions remain effect-free; @effects(Pure) restricts any enclosing bound.
                if let wCtx = ctx.whereCheckContext, !rawFn.isComptime, !rawFn.annotations.isPure {
                    if let declared = rawFn.annotations.sideEffects {
                        if !declared.isSubset(of: wCtx.enclosingAllowedEffects) {
                            throw LilaCompileError.whereExceedsEnclosingEffects(
                                funcName: funcName,
                                enclosing: wCtx.enclosingDisplayName,
                                declared: declared.description,
                                allowed: wCtx.enclosingAllowedEffects.description
                            )
                        }
                    } else {
                        isUnannotatedWhereHelper = true
                        effectiveAnnotations = LilaAnnotations(
                            sideEffects: wCtx.enclosingAllowedEffects,
                            lifetime: rawFn.annotations.lifetime,
                            rawNames: rawFn.annotations.rawNames
                        )
                    }
                }
                let resolvedTypeParams = try rawLookup.resolveTypeParams(rawFn.typeParams, ctx: ctx)
                try validateLocalTypeParamConstraints(resolvedTypeParams, env: ctx.program.env)
                try validateTypeParamBounds(resolvedTypeParams, ctx: &ctx)
                let allowInferredHere = (ctx.whereCheckContext != nil && resolvedTypeParams.isEmpty)
                let allowWhereSelf = (ctx.whereCheckContext != nil && ctx.callable.selfType != nil)
                let (resolvedParams, resolvedRet) = try ctx.withSavedState { ctx -> ([LilaParam], LilaType) in
                    if ctx.program.env.stdlibCanonicalNames.contains(funcName) {
                        ctx.callable.isInsideStdlib = true
                    }
                    ctx.bindTypeParams(resolvedTypeParams)

                    var seenParams = Set(resolvedTypeParams.filter(\.isComptime).map(\.name))
                    let paramSyntaxContext = ctx.syntaxContext
                    let params = try rawFn.params.enumerated().map { paramIndex, param in
                        let paramContainer = paramSyntaxContext?.parameterSpan(index: paramIndex, name: param.name)
                        return try withHeaderSpanContext(
                            containerSpan: paramContainer,
                            anchorType: param.type,
                            ctx: &ctx
                        ) { ctx in
                            if seenParams.contains(param.name) {
                                throw LilaCompileError.duplicateParameter(param.name)
                            }
                            seenParams.insert(param.name)
                            if param.type == .inferred && allowInferredHere {
                                let resolvedParam = LilaParam(
                                    name: param.name,
                                    type: .inferred,
                                    isTake: param.isTake,
                                    isComptime: param.isComptime,
                                    isMutable: param.isMutable,
                                    defaultValue: param.defaultValue
                                )
                                try validateDefaultParamPosition(resolvedParam, isTopLevelEntryMain: isTopLevelEntryMain)
                                return resolvedParam
                            }
                            let t = try resolveSelfTypeIfValid(
                                try rawLookup.resolveTypeWithActiveContext(param.type, allowSelf: allowWhereSelf, ctx: ctx),
                                ctx: ctx
                            )
                            if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                                throw LilaCompileError.voidVariable(param.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                            try validatePointerType(t, position: .param(callable: funcName, name: param.name), isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable, ctx: ctx)
                            try ensureTypeReady(t, ctx: &ctx)
                            let resolvedParam = LilaParam(
                                name: param.name,
                                type: t,
                                isTake: param.isTake,
                                isComptime: param.isComptime,
                                isMutable: param.isMutable,
                                defaultValue: param.defaultValue
                            )
                            try validateDefaultParamPosition(resolvedParam, isTopLevelEntryMain: isTopLevelEntryMain)
                            return resolvedParam
                        }
                    }
                    let ret: LilaType
                    if rawFn.returnType == .inferred && allowInferredHere {
                        ret = .inferred
                    } else {
                        let returnContainer = paramSyntaxContext?.typeUseSpan(
                            label: "return",
                            type: rawFn.returnType,
                            within: paramSyntaxContext?.rootSpan
                        )
                        ret = try withHeaderSpanContext(
                            containerSpan: returnContainer,
                            anchorType: rawFn.returnType,
                            ctx: &ctx
                        ) { ctx in
                            let resolvedR = try resolveSelfTypeIfValid(
                                try rawLookup.resolveTypeWithActiveContext(rawFn.returnType, allowSelf: allowWhereSelf, ctx: ctx),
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
                                activeTypeParams: ctx.callable.activeTypeParams,
                                localTypeParams: ctx.callable.localTypeParams
                            ) != nil
                            try validatePointerType(
                                resolvedR,
                                position: hasLifetime ? .returnTypeWithLifetime(callable: funcName) : .returnType(callable: funcName),
                                isTake: false,
                                ctx: ctx
                            )
                            try ensureTypeReady(resolvedR, ctx: &ctx)
                            return resolvedR
                        }
                    }
                    return (params, ret)
                }

                let canonicalName: String
                if ctx.program.env.currentDepth > 0 && ctx.program.env.hasFunctionInAnyOuterScope(funcName) && ctx.whereCheckContext == nil {
                    canonicalName = ctx.freshSyntheticName(for: funcName)
                } else {
                    canonicalName = funcName
                }
                let fnCallGraphID = (ctx.program.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                    ? ctx.freshSyntheticName(for: funcName)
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
                    isSingleExprBody: rawFn.isSingleExprBody,
                    isUnannotatedWhereHelper: isUnannotatedWhereHelper,
                    rawBody: needsSpecialization ? rawFn.body : nil,
                    rawWhereDecls: needsSpecialization ? rawFn.whereDecls : nil,
                    definingScopeDepth: scopeIdx
                )
            }
        }
    }

    private static func commitPendingFunctionAliases(
        raw: RawScopeDecls,
        pendingLocalFunctionAliases: [(aliasName: String, targetName: String)],
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        for entry in pendingLocalFunctionAliases {
            guard let sig = ctx.program.env.scopes[scopeIdx].functions[entry.targetName] else {
                throw LilaCompileError.unresolvedAliasTarget(alias: entry.aliasName, target: entry.targetName)
            }
            ctx.program.env.scopes[scopeIdx].functionAliases[entry.aliasName] = sig
        }
        for gaName in raw.aliasTypeOrder + raw.genericAliasOrder + raw.aliasOrder {
            guard let pending = rawLookup.pendingGenericFunctionAliases[gaName] else { continue }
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
                ? ctx.freshSyntheticName(for: gaName)
                : gaName
            ctx.program.env.scopes[scopeIdx].genericFunctionAliases[gaName] = CheckedGenericFunctionAlias(
                name: gaName,
                canonicalName: canonicalAliasName,
                aliasTypeParams: pending.aliasTypeParams,
                targetFunction: targetSig,
                targetTypeArgs: pending.targetTypeArgs
            )
        }
    }

    private static func resolveComptimeAliasArg(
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
                defer { visiting.remove(fnName) }
                let resolvedInnerArgs = try inner.targetTypeArgs.map {
                    try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
                }
                let (monoName, _) = try specializeFunctionValue(
                    sig: inner.targetFunction,
                    typeArgs: resolvedInnerArgs,
                    callName: fnName,
                    ctx: &ctx
                )
                return .constant(.function(monoName))
            }
            return type
        case .generic(let base, let args):
            return .generic(name: base, args: try args.map {
                try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
            })
        case .tuple(let elements):
            return .tuple(try elements.map {
                try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
            })
        case .moveRoot(let elem):
            return .moveRoot(try resolveComptimeAliasArg(elem, visiting: &visiting, ctx: &ctx))
        case .channelHandle(let elem):
            return .channelHandle(try resolveComptimeAliasArg(elem, visiting: &visiting, ctx: &ctx))
        case .function(let params, let ret, let effects):
            return .function(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolveComptimeAliasArg($0.type, visiting: &visiting, ctx: &ctx),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolveComptimeAliasArg(ret, visiting: &visiting, ctx: &ctx),
                effects: effects
            )
        case .erasedClosure(let params, let ret, let effects):
            return .erasedClosure(
                params: try params.map {
                    LilaFunctionParam(
                        type: try resolveComptimeAliasArg($0.type, visiting: &visiting, ctx: &ctx),
                        isTake: $0.isTake
                    )
                },
                returnType: try resolveComptimeAliasArg(ret, visiting: &visiting, ctx: &ctx),
                effects: effects
            )
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType, .custom,
             .buffer, .pointer, .associated, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .pipeControlHandle, .pendingHandle:
            return type
        }
    }

    private static func finalizeGenericFunctionAliasComptimeArgs(
        raw: RawScopeDecls,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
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
    }

    private static func retryDeferredInstantiations(
        raw: RawScopeDecls,
        rawLookup: RawDeclLookup,
        scopeIdx: Int,
        preloadedStdlibGroups: PreloadedStdlibSignatureGroups? = nil,
        ctx: inout CheckContext
    ) throws {
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.funcs, ctx: &ctx)
        }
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
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.structs, ctx: &ctx)
        }
        for structName in raw.structOrder {
            if let st = ctx.program.env.scopes[scopeIdx].structs[structName] {
                try ctx.withSavedState { ctx in
                    for tp in st.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    for f in st.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                }
            }
        }
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.unions, ctx: &ctx)
        }
        for unionName in raw.unionOrder {
            if let u = ctx.program.env.scopes[scopeIdx].unions[unionName] {
                try ctx.withSavedState { ctx in
                    for tp in u.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    for (_, assocT) in u.associatedTypes.sorted(by: { $0.key < $1.key }) {
                        try ensureTypeReady(assocT, ctx: &ctx)
                    }
                    for v in u.variants {
                        for f in v.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    }
                    for m in u.rawMethods {
                        let savedActive = ctx.callable.activeTypeParams
                        let savedLocal = ctx.callable.localTypeParams
                        if !m.typeParams.isEmpty { ctx.bindTypeParams(m.typeParams) }
                        defer {
                            ctx.callable.activeTypeParams = savedActive
                            ctx.callable.localTypeParams = savedLocal
                        }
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
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.objects, ctx: &ctx)
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.program.env.scopes[scopeIdx].objects[objectName] {
                try ctx.withSavedState { ctx in
                    for tp in obj.typeParams { ctx.callable.activeTypeParams[tp.name] = tp.activeEntry }
                    for (_, assocT) in obj.associatedTypes.sorted(by: { $0.key < $1.key }) {
                        try ensureTypeReady(assocT, ctx: &ctx)
                    }
                    for f in obj.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    if let initDef = obj.initializer {
                        for p in initDef.params { try ensureTypeReady(p.type, ctx: &ctx) }
                    }
                    for m in obj.rawMethods {
                        let savedActive = ctx.callable.activeTypeParams
                        let savedLocal = ctx.callable.localTypeParams
                        if !m.typeParams.isEmpty { ctx.bindTypeParams(m.typeParams) }
                        defer {
                            ctx.callable.activeTypeParams = savedActive
                            ctx.callable.localTypeParams = savedLocal
                        }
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
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.newtypes, ctx: &ctx)
        }
        for ntName in raw.newtypeOrder {
            if let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] {
                try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
            }
        }
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.genericAliases, ctx: &ctx)
        }
        for gaName in raw.genericAliasOrder {
            if let ga = ctx.program.env.scopes[scopeIdx].genericAliases[gaName] {
                try ctx.withSavedState { ctx in
                    for tp in ga.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    try ensureTypeReady(ga.target, ctx: &ctx)
                }
            }
        }
        if let g = preloadedStdlibGroups {
            try ensurePreloadedStdlibSignatureGroupReady(g.aliasTypes, ctx: &ctx)
        }
        for aliasTypeName in raw.aliasTypeOrder {
            if let aliasType = rawLookup.resolvedAliasTypes[aliasTypeName] {
                try ensureTypeReady(aliasType, ctx: &ctx)
            }
        }
    }

    private struct MonoDeclBuckets {
        var typesAndFuncs: [LilaStmt] = []
        var lets: [LilaStmt] = []
        var comptimes: [LilaStmt] = []
    }

    private static func partitionEmittedMonoDecls(_ monos: [LilaStmt]) -> MonoDeclBuckets {
        var buckets = MonoDeclBuckets()
        for m in monos {
            switch m.unwrappingAllow.stmt {
            case .letDecl, .letDestructure:
                buckets.lets.append(m)
            case .comptimeBlock:
                buckets.comptimes.append(m)
            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
                 .varDecl, .assignment, .memberAssignment, .subscriptAssignment, .ifElse,
                 .whileLoop, .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
                 .breakStmt, .continueStmt, .funcDecl, .returnStmt, .block, .structDecl,
                 .unionDecl, .matchStmt, .objectDecl, .newtypeDecl, .aliasDecl,
                 .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .closureDecl,
                 .stmtWithWhere, .comptimeIf, .comptimeMatch, .expr:
                buckets.typesAndFuncs.append(m)
            }
        }
        return buckets
    }

    private static func lowerTopLevelStatements(
        _ statements: [LilaStmt],
        scopeIdx: Int,
        statementSpans: [SourceSpan?],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        var loweredModuleConsts: [LilaStmt] = []
        var loweredEntryGlobals: [LilaStmt] = []
        let savedTopStrictness = ctx.callable.strictness
        let savedTopAllowedWarnings = ctx.callable.allowedWarnings
        let savedRegion = ctx.currentRegionSpan
        let savedSearchStart = ctx.diagnosticSearchStartOffset
        defer {
            ctx.callable.strictness = savedTopStrictness
            ctx.callable.allowedWarnings = savedTopAllowedWarnings
            ctx.currentRegionSpan = savedRegion
            ctx.diagnosticSearchStartOffset = savedSearchStart
        }
        // Pre-populate raw top-level callable and type declarations so on-demand
        // comptime elaboration can check forward-declared helpers before their loop turn.
        for (stmtIdx, stmt) in statements.enumerated() {
            let span = statementSpans.indices.contains(stmtIdx) ? statementSpans[stmtIdx] : nil
            switch stmt {
            case .funcDecl(_, _, _, let name, _, _, _, _, _, _):
                ctx.program.rawTopLevelFuncStmts[name] = (stmt: stmt, span: span)
            case .structDecl(_, _, let name, _, _, _, _):
                ctx.program.rawTopLevelTypeStmts[name] = (stmt: stmt, span: span)
            case .unionDecl(_, _, let name, _, _, _, _, _, _):
                ctx.program.rawTopLevelTypeStmts[name] = (stmt: stmt, span: span)
            case .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                ctx.program.rawTopLevelTypeStmts[name] = (stmt: stmt, span: span)
            default:
                break
            }
        }
        for (stmtIdx, stmt) in statements.enumerated() {
            if statementSpans.indices.contains(stmtIdx) {
                let span = statementSpans[stmtIdx]
                ctx.currentRegionSpan = span
                ctx.diagnosticSearchStartOffset = span?.utf8Offset
                if let span {
                    ctx.syntaxContext = makeSyntaxContext(for: span, ctx: ctx)
                }
            }
            switch stmt {
            case .letDecl(_, let name, _, _):
                let isModuleConst: Bool
                if let tree = ctx.program.env.moduleTree,
                   let info = ctx.program.env.symbolIndex?.visibility(forCanonical: name) ?? tree.declVisibilityMap[name] {
                    isModuleConst = (info.ownerModule != tree.entryModuleID)
                } else {
                    isModuleConst = false
                }
                ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.program.entryStrictness
                ctx.callable.allowedWarnings = ctx.program.declAllowedWarnings[name] ?? .empty
                if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: name, ctx: &ctx) {
                    if isModuleConst {
                        loweredModuleConsts.append(lowered)
                    } else {
                        loweredEntryGlobals.append(lowered)
                    }
                }
            case .letDestructure(_, let pattern, _, _):
                let firstName = firstPatternBindingName(pattern) ?? ""
                let isModuleConst: Bool
                if let tree = ctx.program.env.moduleTree,
                   let info = ctx.program.env.symbolIndex?.visibility(forCanonical: firstName) ?? tree.declVisibilityMap[firstName] {
                    isModuleConst = (info.ownerModule != tree.entryModuleID)
                } else {
                    isModuleConst = false
                }
                ctx.callable.strictness = ctx.program.declStrictness[firstName] ?? ctx.program.entryStrictness
                ctx.callable.allowedWarnings = ctx.program.declAllowedWarnings[firstName] ?? .empty
                if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: firstName, ctx: &ctx) {
                    if isModuleConst {
                        loweredModuleConsts.append(lowered)
                    } else {
                        loweredEntryGlobals.append(lowered)
                    }
                }
            case .varDecl(let name, _, _):
                ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.program.entryStrictness
                ctx.callable.allowedWarnings = ctx.program.declAllowedWarnings[name] ?? .empty
                if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: name, ctx: &ctx) {
                    loweredEntryGlobals.append(lowered)
                }
            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
                 .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
                 .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
                 .breakStmt, .continueStmt, .funcDecl, .returnStmt, .block, .structDecl,
                 .unionDecl, .matchStmt, .objectDecl, .newtypeDecl, .aliasDecl,
                 .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .comptimeBlock,
                 .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                break
            }
        }
        ctx.callable.strictness = savedTopStrictness
        ctx.callable.allowedWarnings = savedTopAllowedWarnings
        var loweredDecls: [LilaStmt] = []
        var loweredComptimeBlocks: [LilaStmt] = []
        // Lower top-level structs first so every non-generic struct's `deinitEffects`
        // is computed before functions/objects/unions run drop-site effect checks.
        for (stmtIdx, stmt) in statements.enumerated() {
            guard case .structDecl = stmt else { continue }
            if statementSpans.indices.contains(stmtIdx) {
                let span = statementSpans[stmtIdx]
                ctx.currentRegionSpan = span
                ctx.diagnosticSearchStartOffset = span?.utf8Offset
                if let span {
                    ctx.syntaxContext = makeSyntaxContext(for: span, ctx: ctx)
                }
            }
            if case .structDecl(_, _, let name, _, _, _, _) = stmt,
               let cached = ctx.program.loweredTypeDeclsByCanonical[name] {
                loweredDecls.append(cached)
            } else if let lowered = try checkTopLevelStdlibDeclCached(
                stmt,
                name: emittedDeclarationName(stmt),
                ctx: &ctx
            ) {
                if case .structDecl(_, _, let name, _, _, _, _) = stmt {
                    ctx.program.loweredTypeDeclsByCanonical[name] = lowered
                }
                loweredDecls.append(lowered)
            }
        }
        for (stmtIdx, stmt) in statements.enumerated() {
            if statementSpans.indices.contains(stmtIdx) {
                let span = statementSpans[stmtIdx]
                ctx.currentRegionSpan = span
                ctx.diagnosticSearchStartOffset = span?.utf8Offset
                if let span {
                    ctx.syntaxContext = makeSyntaxContext(for: span, ctx: ctx)
                }
            }
            switch stmt {
            case .letDecl, .letDestructure, .varDecl, .structDecl:
                continue
            case .comptimeBlock:
                let prevStrictness = ctx.callable.strictness
                ctx.callable.strictness = ctx.program.topLevelComptimeStrictness[stmtIdx] ?? ctx.program.entryStrictness
                defer { ctx.callable.strictness = prevStrictness }
                if let lowered = try checkStatement(stmt, ctx: &ctx) {
                    loweredComptimeBlocks.append(lowered)
                }
            case .funcDecl(_, _, let isComptime, let name, _, _, _, _, _, _):
                if isComptime && ctx.program.env.comptimeFunctions[name]?.comptimeBody != nil {
                    continue
                }
                if let cached = ctx.program.loweredFuncDeclsByCanonical[name] {
                    loweredDecls.append(cached)
                } else if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: name, ctx: &ctx) {
                    loweredDecls.append(lowered)
                }
            case .unionDecl(_, _, let name, _, _, _, _, _, _):
                if let cached = ctx.program.loweredTypeDeclsByCanonical[name] {
                    loweredDecls.append(cached)
                } else if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: name, ctx: &ctx) {
                    loweredDecls.append(lowered)
                }
            case .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                if let cached = ctx.program.loweredTypeDeclsByCanonical[name] {
                    loweredDecls.append(cached)
                } else if let lowered = try checkTopLevelStdlibDeclCached(stmt, name: name, ctx: &ctx) {
                    loweredDecls.append(lowered)
                }
            case .allowWarnings(let payload):
                if case .comptimeBlock = payload.stmt.unwrappingAllow.stmt {
                    let prevStrictness = ctx.callable.strictness
                    ctx.callable.strictness = ctx.program.topLevelComptimeStrictness[stmtIdx] ?? ctx.program.entryStrictness
                    defer { ctx.callable.strictness = prevStrictness }
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredComptimeBlocks.append(lowered)
                    }
                } else if let lowered = try checkStatement(stmt, ctx: &ctx) {
                    loweredDecls.append(lowered)
                }
            case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
                 .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
                 .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
                 .breakStmt, .continueStmt, .returnStmt, .block,
                 .matchStmt, .newtypeDecl, .aliasDecl,
                 .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .comptimeIf, .comptimeMatch,
                 .closureDecl, .stmtWithWhere, .expr:
                if let lowered = try checkStatement(stmt, ctx: &ctx) {
                    loweredDecls.append(lowered)
                }
            }
        }
        let topMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        let monoBuckets = partitionEmittedMonoDecls(topMonos)
        return loweredDecls + monoBuckets.typesAndFuncs + monoBuckets.lets + loweredModuleConsts
            + monoBuckets.comptimes + loweredComptimeBlocks + loweredEntryGlobals
    }

    private static func lowerNestedStatements(
        _ statements: [LilaStmt],
        scopeIdx: Int,
        isInteractiveRoot: Bool,
        statementSpans: [SourceSpan?] = [],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        var loweredStatements: [LilaStmt] = []
        let savedRegion = ctx.currentRegionSpan
        let savedSearchStart = ctx.diagnosticSearchStartOffset
        defer {
            ctx.currentRegionSpan = savedRegion
            ctx.diagnosticSearchStartOffset = savedSearchStart
        }
        for (stmtIdx, stmt) in statements.enumerated() {
            let prevStrictness = ctx.callable.strictness
            if statementSpans.indices.contains(stmtIdx) {
                let span = statementSpans[stmtIdx]
                ctx.currentRegionSpan = span
                ctx.diagnosticSearchStartOffset = span?.utf8Offset
                if let span {
                    ctx.syntaxContext = makeSyntaxContext(for: span, ctx: ctx)
                }
            }
            if isInteractiveRoot, case .comptimeBlock = stmt.unwrappingAllow.stmt {
                ctx.callable.strictness = ctx.program.topLevelComptimeStrictness[stmtIdx] ?? ctx.program.entryStrictness
            }
            defer { ctx.callable.strictness = prevStrictness }
            let lowered = try checkStatement(stmt, ctx: &ctx)
            if !isInteractiveRoot, let pendingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                loweredStatements.append(contentsOf: pendingMonos)
            }
            if !ctx.emittedStatementWhereStmts.isEmpty {
                loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
            }
            if let lowered {
                loweredStatements.append(lowered)
            }
        }
        let remainingMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        if isInteractiveRoot {
            let monoBuckets = partitionEmittedMonoDecls(remainingMonos)
            return monoBuckets.typesAndFuncs + monoBuckets.lets + monoBuckets.comptimes + loweredStatements
        }
        return loweredStatements + remainingMonos
    }

    private static func validateTypespecRequirementMethodGenerics(
        annotations: LilaAnnotations,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isStatic: Bool,
        isMutating: Bool,
        ctx: inout CheckContext
    ) throws {
        let savedActive = ctx.callable.activeTypeParams
        let savedLocal = ctx.callable.localTypeParams
        defer {
            ctx.callable.activeTypeParams = savedActive
            ctx.callable.localTypeParams = savedLocal
        }
        try validateLocalTypeParamConstraints(typeParams, env: ctx.program.env)
        if !typeParams.isEmpty {
            ctx.bindTypeParams(typeParams)
            try validateTypeParamBounds(typeParams, ctx: &ctx)
        }
        let kind = isStatic ? "static method" : "method"
        let display = "typespec \(kind) '\(name)'"
        for p in params {
            try validatePointerType(
                p.type,
                position: .param(callable: display, name: p.name),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                ctx: ctx
            )
            try ensureTypeReady(p.type, ctx: &ctx)
        }
        let hasLifetime = effectiveLifetimeSources(
            explicit: annotations.lifetime,
            isMethod: !isStatic,
            isMutatingMethod: isMutating,
            returnType: returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) != nil
        try validatePointerType(
            returnType,
            position: hasLifetime
                ? .returnTypeWithLifetime(callable: display)
                : .returnType(callable: display),
            isTake: false,
            ctx: ctx
        )
        try ensureTypeReady(returnType, ctx: &ctx)
    }

    static func validateTypeParamBounds(
        _ typeParams: [LilaTypeParam],
        ctx: inout CheckContext
    ) throws {
        let paramMap = Dictionary(uniqueKeysWithValues: typeParams.map { ($0.name, $0.activeEntry) })
        let savedLocal = ctx.callable.localTypeParams
        let savedActive = ctx.callable.activeTypeParams
        for tp in typeParams {
            ctx.callable.activeTypeParams[tp.name] = tp.activeEntry
            if tp.allowsLocal { ctx.callable.localTypeParams.insert(tp.name) }
        }
        defer {
            ctx.callable.localTypeParams = savedLocal
            ctx.callable.activeTypeParams = savedActive
        }
        for tp in typeParams {
            if let constraint = tp.constraint {
                try validateTypespecExprGenerics(constraint, activeTypeParams: paramMap, ctx: &ctx)
            }
        }
    }

    static func validateTypespecExprGenerics(
        _ expr: LilaTypespecExpr,
        activeTypeParams: [String: LilaTypespecExpr?],
        ctx: inout CheckContext
    ) throws {
        switch expr {
        case .named(let name, let args):
            if name == "Callable" {
                throw LilaCompileError.invalidAnnotation(
                    "'Callable' requires a function signature: 'Callable(P1, ...) -> R'"
                )
            }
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
                    case .method(let annotations, let isMutating, _, let name, let typeParams, let params, let ret, _):
                        try validateTypespecRequirementMethodGenerics(
                            annotations: annotations,
                            name: name,
                            typeParams: typeParams,
                            params: params,
                            returnType: ret,
                            isStatic: false,
                            isMutating: isMutating,
                            ctx: &ctx
                        )
                    case .operatorReq(_, _, let params, let ret, _):
                        for p in params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(ret, ctx: &ctx)
                    case .staticConstant(_, let type):
                        try ensureTypeReady(type, ctx: &ctx)
                    case .staticMethod(let annotations, let name, let typeParams, let params, let ret, _):
                        try validateTypespecRequirementMethodGenerics(
                            annotations: annotations,
                            name: name,
                            typeParams: typeParams,
                            params: params,
                            returnType: ret,
                            isStatic: true,
                            isMutating: false,
                            ctx: &ctx
                        )
                    }
                }
            }
        case .callable(let tier, let annotations, let params, let returnType):
            if let badAnnotation = annotations.rawNames.first(where: { $0 != "effects" && $0 != "banEffects" }) {
                throw LilaCompileError.invalidAnnotation(
                    "unsupported annotation '@\(badAnnotation)' on '\(tier.displayName)' typespec; only '@effects(...)' and '@banEffects(...)' are allowed"
                )
            }
            try ctx.withSavedState { ctx in
                for (k, v) in activeTypeParams { ctx.callable.activeTypeParams[k] = v }
                for p in params {
                    if p.type == .void || ctx.program.env.eraseToRuntimeType(p.type) == .void {
                        throw LilaCompileError.voidVariable("parameter")
                    }
                    try validatePointerType(p.type, position: .functionTypeParam, isTake: p.isTake, ctx: ctx)
                    try ensureTypeReady(p.type, ctx: &ctx)
                    if p.isTake && !containsAbstractTypeParam(p.type, ctx: ctx)
                        && satisfiesCopyable(
                            p.type,
                            env: ctx.program.env,
                            activeTypeParams: ctx.callable.activeTypeParams,
                            localTypeParams: ctx.callable.localTypeParams
                        ) {
                        throw LilaCompileError.pointerError(
                            "'take' cannot be used on Copyable parameter type '\(p.type.descriptionName)' in '\(tier.displayName)'"
                        )
                    }
                }
                if returnType != .void {
                    try validatePointerType(returnType, position: .other(context: "\(tier.displayName) return type"), isTake: false, ctx: ctx)
                    try ensureTypeReady(returnType, ctx: &ctx)
                    if containsLocalType(returnType, ctx: ctx) {
                        throw LilaCompileError.pointerError(
                            "'\(tier.displayName)' return type '\(returnType.descriptionName)' must satisfy 'Escapable'"
                        )
                    }
                }
            }
        case .intersection(let l, let r):
            try validateTypespecExprGenerics(l, activeTypeParams: activeTypeParams, ctx: &ctx)
            try validateTypespecExprGenerics(r, activeTypeParams: activeTypeParams, ctx: &ctx)
            try validateIntersectionGenericMethodConflicts(l, r, ctx: ctx)
            var leftSigs: [(tier: CallableTier, params: [LilaFunctionParam], returnType: LilaType)] = []
            var rightSigs: [(tier: CallableTier, params: [LilaFunctionParam], returnType: LilaType)] = []
            collectCallableSignatures(in: l, env: ctx.program.env, into: &leftSigs)
            collectCallableSignatures(in: r, env: ctx.program.env, into: &rightSigs)
            for ls in leftSigs {
                for rs in rightSigs {
                    guard ls.params == rs.params && ls.returnType == rs.returnType else {
                        throw LilaCompileError.conflictingConformance(
                            type: "<Callable bound>",
                            typespec: "Callable",
                            reason: "cannot intersect conflicting callable signatures '\(ls.tier.displayName)(\(ls.params.map(\.descriptionName).joined(separator: ", "))) -> \(ls.returnType.descriptionName)' and '\(rs.tier.displayName)(\(rs.params.map(\.descriptionName).joined(separator: ", "))) -> \(rs.returnType.descriptionName)'"
                        )
                    }
                }
            }
        case .union(let l, let r):
            if typespecContainsCallable(l, env: ctx.program.env) || typespecContainsCallable(r, env: ctx.program.env) {
                throw LilaCompileError.invalidAnnotation(
                    "'Callable', 'CallableMut', and 'CallableOnce' cannot be used inside a typespec union ('|')"
                )
            }
            try validateTypespecExprGenerics(l, activeTypeParams: activeTypeParams, ctx: &ctx)
            try validateTypespecExprGenerics(r, activeTypeParams: activeTypeParams, ctx: &ctx)
        }
    }

    private static func collectCallableSignatures(
        in expr: LilaTypespecExpr,
        env: LilaTypeEnv,
        visited: Set<String> = [],
        into out: inout [(tier: CallableTier, params: [LilaFunctionParam], returnType: LilaType)]
    ) {
        switch expr {
        case .callable(let tier, _, let params, let ret):
            out.append((tier: tier, params: params, returnType: ret))
        case .intersection(let l, let r), .union(let l, let r):
            collectCallableSignatures(in: l, env: env, visited: visited, into: &out)
            collectCallableSignatures(in: r, env: env, visited: visited, into: &out)
        case .named(let name, let args):
            guard !visited.contains(name),
                  let def = env.lookupTypespec(name),
                  let body = def.body else { return }
            let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
            let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: nil)
            var next = visited
            next.insert(name)
            collectCallableSignatures(in: subBody, env: env, visited: next, into: &out)
        case .behavioral:
            break
        }
    }

}
