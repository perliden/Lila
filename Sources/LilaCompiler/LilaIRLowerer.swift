// LilaIRLowerer.swift
//
// Lowers type-checked, monomorphized LILA AST into typed CFG IR (LilaIR).
// Handles:
// - Struct, union, object, global, and function layout registration
// - Option 4A closure capture analysis and capture-cell lowering
// - Explicit move flags (`take`), deterministic cleanup (`deinit`/reverse scope drops), and temp flushing
// - In-place mutable references (`Ref`) for `mut` args, `mutating` methods, and member assignments
// - `try` early-return unwinding, `synchronized object` monitor lock/unlock, `match`, and loops
// - Incremental lowering for REPL turns and comptime thunk lowering

import Foundation

public enum LilaIRLowererError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedConstruct(String)
    case invalidState(String)

    public var description: String {
        switch self {
        case .unsupportedConstruct(let msg):
            return "IR lowering error: \(msg)"
        case .invalidState(let msg):
            return "IR lowering internal error: \(msg)"
        }
    }
}

public final class LilaIRLowerer {
    public internal(set) var module: IRModule
    var exprTypes = CheckedExprTypeTable()
    var exprSpans = CheckedExprSpanTable()
    var nextExprID: Int = 0

    // Pending type definitions collected during skeleton scan and populated before lowering bodies
    private struct PendingStructDef {
        let id: IRTypeID
        let name: String
        let fields: [LilaStructField]
        let deinitBody: [LoweredStmt]?
        let isTuple: Bool

        init(
            id: IRTypeID,
            name: String,
            fields: [LilaStructField],
            deinitBody: [LoweredStmt]?,
            isTuple: Bool = false
        ) {
            self.id = id
            self.name = name
            self.fields = fields
            self.deinitBody = deinitBody
            self.isTuple = isTuple
        }
    }

    private struct PendingUnionDef {
        let id: IRTypeID
        let name: String
        let variants: [LilaUnionVariant]
        let methods: [LoweredObjectMethod]
    }

    private struct PendingObjectDef {
        let id: IRTypeID
        let name: String
        let isSynchronized: Bool
        let isIsolated: Bool
        let fields: [LoweredObjectField]
        let initializer: LoweredObjectInit?
        let deinitBody: [LoweredStmt]?
        let methods: [LoweredObjectMethod]
    }

    private enum PendingInit {
        case global(id: IRGlobalID, name: String, type: LilaType, expr: LoweredExpr)
        case fieldDefault(funcID: IRFuncID, type: LilaType, expr: LoweredExpr)
        case destructure(
            groupID: Int,
            pattern: LilaPattern,
            sourceType: LilaType,
            expr: LoweredExpr,
            bindingGlobalIDs: [String: IRGlobalID],
            bindingTypes: [String: LilaType]
        )
    }

    private struct PendingFuncBody {
        let funcID: IRFuncID
        let params: [LilaParam]
        let body: [LoweredStmt]
        let selfContext: SelfContext?
        let comptimeInvParams: [String: InvocationDescriptor]
    }

    // Pending definitions/bodies to lower after all type skeletons are registered
    private var pendingStructDefs: [PendingStructDef] = []
    private var pendingUnionDefs: [PendingUnionDef] = []
    private var pendingObjectDefs: [PendingObjectDef] = []
    private var pendingFuncBodies: [PendingFuncBody] = []
    private var pendingGlobalInits: [PendingInit] = []

    // Declaration-level portable IR chunk integration state. Empty for
    // interactive/comptime lowering paths that do not use chunk caching.
    struct ChunkUnitRuntime {
        let plan: LilaPlannedIRChunkUnit
        var hitChunk: PortableIRChunk?
        var hitIsUsable: Bool = false
        var hitAttempted: Bool = false
    }

    struct BodyGroupRecord {
        let kind: PortableIRBodyGroupKind
        let functionIDs: [IRFuncID]
    }

    var chunkUnits: [ChunkUnitRuntime] = []
    var chunkUnitIndexByStatementIndex: [Int: Int] = [:]
    var chunkingActive: Bool = false
    var currentChunkUnitID: Int? = nil
    var typeOwnerUnitIDByName: [String: Int] = [:]
    var funcOwnerUnitIDByID: [IRFuncID: Int] = [:]
    var globalOwnerUnitIDByID: [IRGlobalID: Int] = [:]
    var bodyGroupRecordsByUnit: [Int: [BodyGroupRecord]] = [:]

    // Comptime-only metadata (when lowering for comptime VM)
    private let specializedInvocationParams: [String: [String: InvocationDescriptor]]
    let comptimeInvocationLiterals: [String: InvocationDescriptor]

    public init(
        existingModule: IRModule = IRModule(),
        specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:],
        comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    ) {
        self.module = existingModule
        self.specializedInvocationParams = specializedInvocationParams
        self.comptimeInvocationLiterals = comptimeInvocationLiterals
        registerBuiltInReflectUnions()
    }

    private func registerBuiltInReflectUnions() {
        for union in BuiltinReflectUnionKind.allCases {
            registerReflectUnionIfNeeded(name: union.name, variants: union.variantNames)
        }
    }

    private func registerReflectUnionIfNeeded(name: String, variants: [String]) {
        guard module.unionIDByName[name] == nil else { return }
        let id = module.unions.count
        var layout = IRUnionLayout(
            id: id,
            name: name,
            variants: variants.map { IRUnionVariantLayout(name: $0, fields: []) },
            needsDrop: false,
            methods: []
        )
        IRLayoutSpecialClassifier.classify(union: &layout)
        module.unions.append(layout)
        module.unionIDByName[name] = id
    }

    private func registerBuiltInReflectArrayLayouts(declaredNominalNames: Set<String>) throws {
        let reflectArrayElementTypes: [LilaType] = [
            .string,
            .custom("ReflectSideEffect"),
            .reflectDescriptor(.fieldInfo),
            .reflectDescriptor(.variantInfo),
            .reflectDescriptor(.paramInfo),
        ]
        for elemType in reflectArrayElementTypes {
            let typeName = LilaType.generic(name: LilaStdlibNames.array, args: [elemType]).mangledName
            guard module.objectIDByName[typeName] == nil,
                  !declaredNominalNames.contains(typeName) else { continue }
            let id = module.objects.count
            let elemIR = try module.lowerType(elemType)
            let fields = [
                IRObjectFieldLayout(name: "storage", type: .buffer(IRTypeDescriptor(elemType)), irType: .buffer(elemIR), isMutable: true, visibility: .private),
                IRObjectFieldLayout(name: "len", type: .int64, irType: .int64, isMutable: true, visibility: .private),
                IRObjectFieldLayout(name: "cap", type: .int64, irType: .int64, isMutable: true, visibility: .private),
            ]
            var layout = IRObjectLayout(id: id, name: typeName, isSynchronized: false, fields: fields)
            IRLayoutSpecialClassifier.classify(object: &layout)
            module.objects.append(layout)
            module.objectIDByName[typeName] = id
        }
    }

    /// Snapshot of the incremental lowering state used for REPL rollback.
    /// Pending type/body queues are intentionally omitted because every public mutation
    /// entry point drains them before returning; `restore(_:)` clears them so a failed
    /// turn cannot leave partially lowered work queued.
    struct Snapshot {
        let module: IRModule
        let exprTypes: CheckedExprTypeTable
        let exprSpans: CheckedExprSpanTable
        let nextExprID: Int
    }

    func snapshot() -> Snapshot {
        Snapshot(
            module: module,
            exprTypes: exprTypes,
            exprSpans: exprSpans,
            nextExprID: nextExprID
        )
    }

    func restore(_ snap: Snapshot) {
        self.module = snap.module
        self.exprTypes = snap.exprTypes
        self.exprSpans = snap.exprSpans
        self.nextExprID = snap.nextExprID
        self.pendingStructDefs.removeAll()
        self.pendingUnionDefs.removeAll()
        self.pendingObjectDefs.removeAll()
        self.pendingFuncBodies.removeAll()
        self.pendingGlobalInits.removeAll()
    }

    private func mergeExprTypes(_ table: CheckedExprTypeTable) {
        self.exprTypes.merge(table)
        self.nextExprID = max(self.nextExprID, table.maxID + 1)
    }

    func mergeExprSpans(_ table: CheckedExprSpanTable) {
        self.exprSpans.merge(table)
    }

    func sourceSpan(for id: LoweredExprID) -> SourceSpan? {
        exprSpans[id]
    }

    // MARK: - Top-Level Entry Points

    /// Lowers a strictly lowered `LoweredProgram` (with `CheckedExprTypeTable`) into an `IRModule`.
    public static func lowerProgram(
        _ program: LoweredProgram,
        precomputedContentIdentity: String? = nil,
        specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:],
        comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    ) throws -> IRModule {
        let canUseModuleCache = specializedInvocationParams.isEmpty
            && comptimeInvocationLiterals.isEmpty
            && LilaCompilationCache.shared.isEnabled
        let irCacheKey: String? = {
            guard canUseModuleCache, let key = program.cacheKey else { return nil }
            let contentIdentity = precomputedContentIdentity
                ?? program.cacheIdentity
                ?? LilaLoweredProgramIdentity.compute(program)
            return "ir|\(key)|content=\(contentIdentity)"
        }()
        if let irCacheKey, let cached = LilaCompilationCache.shared.lookupIRModule(key: irCacheKey) {
            return cached
        }
        let lowerer = LilaIRLowerer(
            specializedInvocationParams: specializedInvocationParams,
            comptimeInvocationLiterals: comptimeInvocationLiterals
        )
        if canUseModuleCache {
            LilaPerformanceProfiler.shared.measure(.chunkPlan) {
                lowerer.configureChunkUnits(for: program)
            }
        }
        lowerer.mergeExprTypes(program.exprTypes)
        lowerer.mergeExprSpans(program.exprSpans)
        try LilaPerformanceProfiler.shared.measure(.irLower) {
            try lowerer.registerTopLevelAndNestedTypes(in: program.statements, includeTopLevelFunctions: true)
            lowerer.resolveCallableStructTargets(program.callableStructTargets)
            try lowerer.lowerAllPending()
            if let mainName = program.mainName, let fid = lowerer.module.funcIDByName[mainName] {
                lowerer.module.mainFuncID = fid
            }
        }
        if canUseModuleCache {
            LilaPerformanceProfiler.shared.measure(.chunkPlan) {
                lowerer.storeChunkCacheResults()
            }
        }
        if let irCacheKey {
            LilaCompilationCache.shared.storeIRModule(key: irCacheKey, module: lowerer.module)
        }
        return lowerer.module
    }

    func resolveCallableStructTargets(_ targets: [String: LoweredCallableStructTarget]) {
        guard !targets.isEmpty else { return }
        for sid in module.structs.indices {
            let sName = module.structs[sid].name
            if let target = targets[sName],
               let fid = module.funcIDByName[target.funcName] {
                module.structs[sid].callableTarget = IRCallableStructTarget(
                    funcID: fid,
                    takesSelf: target.takesSelf,
                    tier: target.tier
                )
            }
        }
    }

    /// Lowers a complete checked program AST into an `IRModule` (convenience wrapper over `LoweredASTBuilder`).
    public static func lowerProgram(
        statements: [LilaStmt],
        mainName: String?,
        specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:],
        comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    ) throws -> IRModule {
        let lowered = try LoweredASTBuilder.lowerProgram(
            statements: statements,
            mainName: mainName,
            allowComptimeNodes: false
        )
        return try lowerProgram(
            lowered,
            specializedInvocationParams: specializedInvocationParams,
            comptimeInvocationLiterals: comptimeInvocationLiterals
        )
    }

    /// Incrementally lowers a batch of REPL statements into an existing `IRModule`,
    /// returning the new module and an optional turn entry function ID plus whether its last statement is an expression value to print.
    func lowerInteractiveTurn(
        statements: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        callableStructTargets: [String: LoweredCallableStructTarget] = [:]
    ) throws -> (module: IRModule, entryFuncID: IRFuncID?, printsLastExpr: Bool) {
        mergeExprTypes(exprTypes)

        var declStmts: [LoweredStmt] = []
        var execStmts: [LoweredStmt] = []
        for stmt in statements {
            switch stmt {
            case .structDecl, .unionDecl, .objectDecl, .funcDecl, .letDecl, .letDestructure, .varDecl:
                declStmts.append(stmt)
            case .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
                 .breakStmt, .continueStmt, .returnStmt, .block, .matchStmt,
                 .comptimeBlock, .expr:
                execStmts.append(stmt)
            }
        }

        let prevGlobalCount = module.globals.count
        try registerTopLevelAndNestedTypes(in: declStmts + execStmts, includeTopLevelFunctions: true)
        if !callableStructTargets.isEmpty {
            resolveCallableStructTargets(callableStructTargets)
        }
        try lowerAllPending()

        let newGlobalIDs = Array(prevGlobalCount..<module.globals.count)
        var entryFuncID: IRFuncID? = nil
        var printsLastExpr = false

        if !newGlobalIDs.isEmpty || !execStmts.isEmpty {
            let entryName = "__repl_turn_\(module.functions.count)"
            let entryReturnIRType: IRType
            if case .expr(let lastExpr) = execStmts.last {
                printsLastExpr = true
                if let recorded = exprTypes[lastExpr.id] {
                    entryReturnIRType = try module.lowerType(recorded)
                } else {
                    entryReturnIRType = .void
                }
            } else {
                entryReturnIRType = .void
            }

            let funcID = allocateFunctionStub(
                name: entryName,
                displayName: entryName,
                params: [],
                returnType: .void,
                returnIRType: entryReturnIRType,
                effects: .all
            )
            let builder = FunctionLowerer(
                lowerer: self,
                funcID: funcID,
                params: [],
                returnType: .void,
                selfContext: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            try builder.lowerInteractiveBody(execStmts, initGlobalIDs: newGlobalIDs)
            entryFuncID = funcID
        }
        try module.finalizeABI()

        return (module, entryFuncID, printsLastExpr)
    }

    func lowerInteractiveTurn(
        statements: [LilaStmt]
    ) throws -> (module: IRModule, entryFuncID: IRFuncID?, printsLastExpr: Bool) {
        let converted = try LoweredASTBuilder.lowerStatements(
            statements,
            existingModule: module,
            allowComptimeNodes: false,
            startingExprID: nextExprID
        )
        return try lowerInteractiveTurn(statements: converted.statements, exprTypes: converted.exprTypes)
    }

    /// Collects every nominal declaration name in the statement tree so synthetic
    /// reflect-array layouts never shadow a real monomorphized declaration.
    private struct DeclaredNominalNameScanner: LoweredASTVisitor {
        var names = Set<String>()

        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .structDecl(_, _, let name, _, _):
                names.insert(name)
            case .unionDecl(_, _, let name, _, _):
                names.insert(name)
            case .objectDecl(_, _, _, _, _, let name, _, _, _, _):
                names.insert(name)
            case .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment, .ifElse, .whileLoop,
                 .forRangeLoop, .breakStmt, .continueStmt, .funcDecl, .returnStmt,
                 .block, .matchStmt, .comptimeBlock, .expr:
                break
            }
            return true
        }
    }

    private func declaredNominalNames(in declarations: [LoweredStmt]) throws -> Set<String> {
        var scanner = DeclaredNominalNameScanner()
        try scanner.walk(declarations)
        return scanner.names
    }

    /// Builds deterministic `.funcDecl` nodes for comptime functions in canonical-name order.
    static func comptimeFunctionDecls(from comptimeFunctions: [String: CheckedFunctionSig]) -> [LilaStmt] {
        var decls: [LilaStmt] = []
        for (canonical, sig) in comptimeFunctions.sorted(by: { $0.key < $1.key }) {
            if let body = sig.comptimeBody {
                decls.append(.funcDecl(
                    visibility: .private,
                    annotations: sig.annotations,
                    isComptime: true,
                    name: canonical,
                    typeParams: [],
                    params: sig.params,
                    returnType: sig.returnType,
                    isSingleExprBody: sig.isSingleExprBody,
                    body: body,
                    whereDecls: []
                ))
            }
        }
        return decls
    }

    /// Registers comptime declarations/functions from lowered AST onto the shared `IRModule`.
    func registerComptimeEnvironment(
        declarations: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        exprSpans: CheckedExprSpanTable = CheckedExprSpanTable(),
        externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = [],
        callableStructTargets: [String: LoweredCallableStructTarget] = [:]
    ) throws {
        mergeExprTypes(exprTypes)
        mergeExprSpans(exprSpans)
        // Pre-register only missing synthetic reflect-array layouts before skeleton
        // population/lowering so declaration signatures lower to real object types.
        let declaredNames = try declaredNominalNames(in: declarations)
        try registerBuiltInReflectArrayLayouts(declaredNominalNames: declaredNames)
        try registerTopLevelAndNestedTypes(in: declarations, includeTopLevelFunctions: true)
        resolveCallableStructTargets(callableStructTargets)
        for g in externalGlobals where module.globalIDByName[g.name] == nil {
            _ = try appendGlobal(name: g.name, type: g.type, isMutable: g.isMutable)
        }
        try module.finalizeABI()
        try lowerAllPending()
    }

    /// Registers comptime declarations/functions from a `LilaTypeEnv` and lowers them onto the shared `IRModule`.
    func registerComptimeEnvironment(
        declarations: [LilaStmt],
        comptimeFunctions: [String: CheckedFunctionSig],
        externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = []
    ) throws {
        // Shared sorted builder keeps function IDs and emitted IR deterministic.
        let extraDecls = Self.comptimeFunctionDecls(from: comptimeFunctions)
        let converted = try LoweredASTBuilder.lowerStatements(
            declarations + extraDecls,
            existingModule: module,
            allowComptimeNodes: true,
            startingExprID: nextExprID
        )
        try registerComptimeEnvironment(
            declarations: converted.statements,
            exprTypes: converted.exprTypes,
            externalGlobals: externalGlobals
        )
    }

    /// Compiles a single lowered `comptime { ... }` block as an entry thunk on the shared `IRModule`.
    func compileComptimeBlock(
        _ body: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        exprSpans: CheckedExprSpanTable = CheckedExprSpanTable(),
        invParams: [String: InvocationDescriptor] = [:]
    ) throws -> IRFuncID {
        mergeExprTypes(exprTypes)
        mergeExprSpans(exprSpans)
        let name = "__comptime_block_\(module.functions.count)"
        let funcID = allocateFunctionStub(
            name: name,
            displayName: name,
            params: [],
            returnType: .void,
            returnIRType: .void,
            effects: .contained
        )
        let builder = FunctionLowerer(
            lowerer: self,
            funcID: funcID,
            params: [],
            returnType: .void,
            selfContext: nil,
            captures: [],
            comptimeInvParams: invParams
        )
        try builder.lowerFunctionBody(body)
        try module.finalizeABI()
        return funcID
    }

    func compileComptimeBlock(_ body: [LilaStmt], invParams: [String: InvocationDescriptor] = [:]) throws -> IRFuncID {
        let converted = try LoweredASTBuilder.lowerStatements(
            body,
            existingModule: module,
            allowComptimeNodes: true,
            startingExprID: nextExprID
        )
        return try compileComptimeBlock(converted.statements, exprTypes: converted.exprTypes, exprSpans: converted.exprSpans, invParams: invParams)
    }

    /// Compiles a single lowered `comptime <expr>` expression as an entry thunk returning the evaluated value.
    func compileComptimeExpr(
        _ expr: LoweredExpr,
        exprTypes: CheckedExprTypeTable,
        exprSpans: CheckedExprSpanTable = CheckedExprSpanTable(),
        invParams: [String: InvocationDescriptor] = [:]
    ) throws -> IRFuncID {
        mergeExprTypes(exprTypes)
        mergeExprSpans(exprSpans)
        let name = "__comptime_expr_\(module.functions.count)"
        let exprLilaType = exprTypes[expr.id] ?? .void
        let funcID = allocateFunctionStub(
            name: name,
            displayName: name,
            params: [],
            returnType: exprLilaType,
            returnIRType: try module.lowerType(exprLilaType),
            effects: .contained
        )
        let builder = FunctionLowerer(
            lowerer: self,
            funcID: funcID,
            params: [],
            returnType: exprLilaType,
            selfContext: nil,
            captures: [],
            comptimeInvParams: invParams
        )
        try builder.lowerExprReturnBody(expr)
        try module.finalizeABI()
        return funcID
    }

    func compileComptimeExpr(_ expr: LilaExpr, invParams: [String: InvocationDescriptor] = [:]) throws -> IRFuncID {
        let converted = try LoweredASTBuilder.lowerExpr(
            expr,
            existingModule: module,
            allowComptimeNodes: true,
            startingExprID: nextExprID
        )
        return try compileComptimeExpr(converted.expr, exprTypes: converted.exprTypes, exprSpans: converted.exprSpans, invParams: invParams)
    }

    // MARK: - Registration Pass

    func lowerParams(_ params: [LilaParam]) throws -> [IRParam] {
        try params.map {
            IRParam(
                name: $0.name,
                type: IRTypeDescriptor($0.type),
                irType: try module.lowerType($0.type),
                isTake: $0.isTake,
                passMode: module.paramPassMode(
                    for: $0.type,
                    isTake: $0.isTake,
                    isMutable: $0.isMutable
                ),
                requiresReference: module.requiresReferencePass($0.type)
            )
        }
    }

    /// Ordered 4-phase registration:
    /// 1) register nominal type skeletons so mutually recursive references resolve;
    /// 2) populate fields/variants and allocate init/deinit/method stubs;
    /// 3) propagate transitive `needsDrop` flags to a fixed point before lowering any code;
    /// 4) register top-level functions and globals.
    private func registerTopLevelAndNestedTypes(in statements: [LoweredStmt], includeTopLevelFunctions: Bool) throws {
        registerTupleLayouts(in: statements)
        if chunkingActive && chunkUnits.count == statements.count {
            for (idx, stmt) in statements.enumerated() {
                let savedUnit = currentChunkUnitID
                currentChunkUnitID = chunkUnits[idx].plan.statementIndex
                try scanAndRegisterTypeSkeletons(in: [stmt])
                currentChunkUnitID = savedUnit
            }
        } else {
            try scanAndRegisterTypeSkeletons(in: statements)
        }
        try populateRegisteredTypes()
        recomputeNeedsDrop()
        if includeTopLevelFunctions {
            for (idx, stmt) in statements.enumerated() {
                let savedUnit = currentChunkUnitID
                if chunkingActive && chunkUnits.count == statements.count {
                    currentChunkUnitID = chunkUnits[idx].plan.statementIndex
                }
                func restoreUnit() { currentChunkUnitID = savedUnit }
                defer { restoreUnit() }
                switch stmt {
                case .funcDecl(_, let annotations, let isComptime, let name, let params, let returnType, let body):
                    try registerTopLevelFunction(
                        name: name,
                        annotations: annotations,
                        isComptime: isComptime,
                        params: params,
                        returnType: returnType,
                        body: body
                    )

                case .letDecl(_, let name, let type, let valueExpr):
                    try registerGlobal(name: name, type: type, valueExpr: valueExpr, isMutable: false)

                case .letDestructure(_, let pattern, let type, let valueExpr, let bindingTypes):
                    try registerTopLevelDestructure(
                        pattern: pattern,
                        sourceType: type,
                        valueExpr: valueExpr,
                        bindingTypes: bindingTypes
                    )

                case .varDecl(let name, let type, let valueExpr):
                    try registerGlobal(name: name, type: type, valueExpr: valueExpr, isMutable: true)

                case .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
                     .breakStmt, .continueStmt, .returnStmt, .block, .structDecl,
                     .unionDecl, .matchStmt, .objectDecl, .comptimeBlock, .expr:
                    break
                }
            }
        }
        try synthesizeUnionDeinitFunctions()
        try module.finalizeABI()
        if chunkingActive {
            prepareChunkUnitsAfterSkeleton()
        }
        try populateSynthesizedUnionDeinitBodies()
    }

    private func registerTopLevelFunction(
        name: String,
        annotations: LilaAnnotations,
        isComptime: Bool,
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt]
    ) throws {
        guard module.funcIDByName[name] == nil else { return }
        let defaultEff: LilaEffectSet = (name == "main") ? .all : .unannotatedDefault
        let fid = allocateFunctionStub(
            name: name,
            displayName: name,
            params: try lowerParams(params),
            returnType: returnType,
            returnIRType: try module.lowerType(returnType),
            effects: annotations.effectiveEffects(default: defaultEff),
            annotations: annotations,
            isComptimeOnly: isComptime
        )
        module.funcIDByName[name] = fid
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: params,
            body: body,
            selfContext: nil,
            comptimeInvParams: specializedInvocationParams[name] ?? [:]
        ))
    }

    private func appendGlobal(name: String, type: LilaType, isMutable: Bool) throws -> IRGlobalID {
        let gid = module.globals.count
        let irType = try module.lowerType(type)
        module.globals.append(IRGlobal(
            id: gid,
            name: name,
            type: IRTypeDescriptor(type),
            irType: irType,
            isMutable: isMutable,
            initFunc: nil,
            needsDrop: module.typeNeedsDrop(irType),
            destructor: module.typeNeedsDrop(irType) ? module.layouts.destructorRecord(for: irType) : .none,
            hasMovedState: true
        ))
        module.globalIDByName[name] = gid
        if chunkingActive, let unit = currentChunkUnitID {
            globalOwnerUnitIDByID[gid] = unit
        }
        return gid
    }

    private func registerGlobal(name: String, type: LilaType, valueExpr: LoweredExpr, isMutable: Bool) throws {
        guard module.globalIDByName[name] == nil else { return }
        let gid = try appendGlobal(name: name, type: type, isMutable: isMutable)
        module.globalInitOrder.append(gid)
        pendingGlobalInits.append(.global(id: gid, name: name, type: type, expr: valueExpr))
    }

    private func topLevelPatternBindings(
        _ pattern: LilaPattern,
        into bindings: inout [(name: String, isMutable: Bool)]
    ) throws {
        switch pattern {
        case .wildcard:
            return
        case .identifier(let name), .binding(let name):
            bindings.append((name, false))
        case .mutableBinding(let name):
            bindings.append((name, true))
        case .tuple(let subs):
            for sub in subs {
                try topLevelPatternBindings(sub, into: &bindings)
            }
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
            throw LilaIRLowererError.unsupportedConstruct(
                "file-scope destructuring pattern must be irrefutable at IR lowering"
            )
        }
    }

    /// Registers one global per file-scope destructuring binding plus a single
    /// grouped initializer that evaluates the RHS once and stores each element
    /// directly (no hidden tuple temporary global).
    private func registerTopLevelDestructure(
        pattern: LilaPattern,
        sourceType: LilaType,
        valueExpr: LoweredExpr,
        bindingTypes: [String: LilaType]
    ) throws {
        var bindings: [(name: String, isMutable: Bool)] = []
        try topLevelPatternBindings(pattern, into: &bindings)
        var gids: [String: IRGlobalID] = [:]
        var resolvedTypes: [String: LilaType] = [:]
        var firstGID: IRGlobalID?
        if bindings.isEmpty {
            // Wildcard-only file-scope destructuring still needs an eager
            // initializer so discarded elements drop at startup. Use a void
            // marker global as the init hook (no tuple temporary is created).
            let hookName = "__destructure_init_\(module.globals.count)"
            let hookGID = try appendGlobal(name: hookName, type: .void, isMutable: false)
            module.globalInitOrder.append(hookGID)
            firstGID = hookGID
        }
        for binding in bindings {
            guard let bindingType = bindingTypes[binding.name] else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "missing binding type for '\(binding.name)' in file-scope destructuring"
                )
            }
            guard module.globalIDByName[binding.name] == nil else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "duplicate global '\(binding.name)' in file-scope destructuring"
                )
            }
            let gid = try appendGlobal(name: binding.name, type: bindingType, isMutable: binding.isMutable)
            module.globalInitOrder.append(gid)
            gids[binding.name] = gid
            resolvedTypes[binding.name] = bindingType
            if firstGID == nil { firstGID = gid }
        }
        guard let groupID = firstGID else { return }
        pendingGlobalInits.append(.destructure(
            groupID: groupID,
            pattern: pattern,
            sourceType: sourceType,
            expr: valueExpr,
            bindingGlobalIDs: gids,
            bindingTypes: resolvedTypes
        ))
    }

    private struct TypeSkeletonScanner: LoweredASTVisitor {
        unowned let lowerer: LilaIRLowerer

        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .structDecl(_, _, let name, let fields, let deinitBody):
                lowerer.registerStructSkeleton(name: name, fields: fields, deinitBody: deinitBody)
                // Recurse into the deinit body to discover local nominal type declarations.
                return true
            case .unionDecl(_, _, let name, let variants, let methods):
                lowerer.registerUnionSkeleton(name: name, variants: variants, methods: methods)
                // Recurse into method bodies to discover local nominal type declarations.
                return true
            case .objectDecl(_, _, let isSync, let isIsolated, _, let name, let fields, let initializer, let deinitDecl, let methods):
                lowerer.registerObjectSkeleton(
                    name: name,
                    isSynchronized: isSync,
                    isIsolated: isIsolated,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods
                )
                // Recurse into initializer/deinit/method bodies to discover local nominal type declarations.
                return true
            case .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
                 .breakStmt, .continueStmt, .funcDecl, .returnStmt, .block, .matchStmt, .comptimeBlock, .expr:
                // Recurse into nested blocks/functions to discover local nominal type declarations.
                return true
            }
        }
    }

    private func registerStructSkeleton(name: String, fields: [LilaStructField], deinitBody: [LoweredStmt]?) {
        guard module.structIDByName[name] == nil else { return }
        if chunkingActive, let unit = currentChunkUnitID {
            typeOwnerUnitIDByName[name] = unit
        }
        let id = module.structs.count
        module.structs.append(IRStructLayout(id: id, name: name, fields: []))
        module.structIDByName[name] = id
        pendingStructDefs.append(PendingStructDef(id: id, name: name, fields: fields, deinitBody: deinitBody))
    }

    private func registerUnionSkeleton(name: String, variants: [LilaUnionVariant], methods: [LoweredObjectMethod]) {
        guard module.unionIDByName[name] == nil else { return }
        if chunkingActive, let unit = currentChunkUnitID {
            typeOwnerUnitIDByName[name] = unit
        }
        let id = module.unions.count
        module.unions.append(IRUnionLayout(id: id, name: name, variants: []))
        module.unionIDByName[name] = id
        pendingUnionDefs.append(PendingUnionDef(id: id, name: name, variants: variants, methods: methods))
    }

    private func registerObjectSkeleton(
        name: String,
        isSynchronized: Bool,
        isIsolated: Bool,
        fields: [LoweredObjectField],
        initializer: LoweredObjectInit?,
        deinitDecl: LoweredObjectDeinit?,
        methods: [LoweredObjectMethod]
    ) {
        guard module.objectIDByName[name] == nil else { return }
        if chunkingActive, let unit = currentChunkUnitID {
            typeOwnerUnitIDByName[name] = unit
        }
        let id = module.objects.count
        module.objects.append(IRObjectLayout(
            id: id,
            name: name,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            fields: [],
            initVisibility: IRVisibility(initializer?.visibility ?? .public),
            initParams: [],
            needsDrop: isIsolated
        ))
        module.objectIDByName[name] = id
        pendingObjectDefs.append(PendingObjectDef(
            id: id,
            name: name,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            fields: fields,
            initializer: initializer,
            deinitBody: deinitDecl?.body,
            methods: methods
        ))
    }

    private func registerTupleLayouts(in statements: [LoweredStmt]) {
        var found = Set<LilaType>()
        for type in exprTypes.types.values {
            collectTupleTypes(in: type, into: &found)
        }
        var collector = TupleTypeCollector()
        // Invariant: `TupleTypeCollector` hooks never throw, so `try!` cannot fail.
        try! collector.walk(statements)
        for type in collector.types {
            collectTupleTypes(in: type, into: &found)
        }
        let ordered = found.sorted { $0.mangledName < $1.mangledName }
        for tupleType in ordered {
            guard case .tuple(let elements) = tupleType else { continue }
            let name = tupleType.mangledName
            guard module.structIDByName[name] == nil else { continue }
            let id = module.structs.count
            module.structs.append(IRStructLayout(id: id, name: name, fields: [], isTuple: true))
            module.structIDByName[name] = id
            let fields = elements.enumerated().map { idx, elemType in
                LilaStructField(name: String(idx), type: elemType)
            }
            pendingStructDefs.append(PendingStructDef(
                id: id,
                name: name,
                fields: fields,
                deinitBody: nil,
                isTuple: true
            ))
        }
    }

    private func collectTupleTypes(in type: LilaType, into found: inout Set<LilaType>) {
        switch type {
        case .tuple(let elements):
            for element in elements {
                collectTupleTypes(in: element, into: &found)
            }
            found.insert(type)
        case .pointer(_, let pointee), .buffer(let pointee), .channelHandle(let pointee), .localComposite(let pointee):
            collectTupleTypes(in: pointee, into: &found)
        case .invocation(let result, _), .threadHandle(let result):
            collectTupleTypes(in: result, into: &found)
        case .generic(_, let args):
            for arg in args { collectTupleTypes(in: arg, into: &found) }
        case .function(let params, let ret, _),
             .erasedClosure(let params, let ret, _):
            for param in params { collectTupleTypes(in: param.type, into: &found) }
            collectTupleTypes(in: ret, into: &found)
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .custom, .selfType,
             .associated, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            break
        }
    }

    private struct TupleTypeCollector: LoweredASTVisitor {
        var types = Set<LilaType>()

        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, _, let type, _), .varDecl(_, let type, _):
                types.insert(type)
            case .letDestructure(_, _, let type, _, let bindingTypes):
                types.insert(type)
                for bindingType in bindingTypes.values { types.insert(bindingType) }
            case .funcDecl(_, _, _, _, let params, let returnType, _):
                for param in params { types.insert(param.type) }
                types.insert(returnType)
            case .structDecl(_, _, _, let fields, _):
                for field in fields { types.insert(field.type) }
            case .unionDecl(_, _, _, let variants, let methods):
                for variant in variants {
                    for field in variant.fields { types.insert(field.type) }
                }
                for method in methods {
                    for param in method.params { types.insert(param.type) }
                    types.insert(method.returnType)
                }
            case .objectDecl(_, _, _, _, _, _, let fields, let initializer, _, let methods):
                for field in fields { types.insert(field.type) }
                if let initializer {
                    for param in initializer.params { types.insert(param.type) }
                }
                for method in methods {
                    for param in method.params { types.insert(param.type) }
                    types.insert(method.returnType)
                }
            case .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
                 .breakStmt, .continueStmt, .returnStmt, .block, .matchStmt,
                 .comptimeBlock, .expr:
                break
            }
            return true
        }

        mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool {
            if case .constructTuple(let type, _) = expr.kind {
                types.insert(type)
            } else if case .loweredClosure(_, _, let captures, let params, let returnType, _) = expr.kind {
                for capture in captures { types.insert(capture.type) }
                for param in params { types.insert(param.type) }
                types.insert(returnType)
            } else if case .numericConvert(let target, _) = expr.kind {
                types.insert(target)
            }
            return true
        }
    }

    private func scanAndRegisterTypeSkeletons(in stmts: [LoweredStmt]) throws {
        var scanner = TypeSkeletonScanner(lowerer: self)
        try scanner.walk(stmts)
    }

    private func populateRegisteredTypes() throws {
        try populatePendingStructs()
        try populatePendingUnions()
        try populatePendingObjects()
    }

    private func populatePendingStructs() throws {
        for def in pendingStructDefs {
            let savedUnit = currentChunkUnitID
            defer { currentChunkUnitID = savedUnit }
            if chunkingActive, let owner = typeOwnerUnitIDByName[def.name] {
                currentChunkUnitID = owner
            }
            let sid = def.id
            let loweredFields = try def.fields.map {
                IRStructFieldLayout(name: $0.name, type: IRTypeDescriptor($0.type), irType: try module.lowerType($0.type))
            }
            // Populate fields before registering `deinit` so self-pass metadata can
            // inspect the complete field graph for cyclic `link` pointers.
            var layout = IRStructLayout(
                id: sid,
                name: def.name,
                fields: loweredFields,
                deinitFunc: module.structs[sid].deinitFunc,
                isTuple: def.isTuple
            )
            IRLayoutSpecialClassifier.classify(struct: &layout)
            module.structs[sid] = layout
            if let deinitBody = def.deinitBody, module.structs[sid].deinitFunc == nil {
                module.structs[sid].deinitFunc = registerStructDeinit(def: def, body: deinitBody)
            }
        }
        pendingStructDefs.removeAll()
    }

    private func registerStructDeinit(def: PendingStructDef, body: [LoweredStmt]) -> IRFuncID {
        let sid = def.id
        let selfParam = IRParam(
            name: "self",
            type: .custom(def.name),
            irType: .ref(.structType(sid)),
            passMode: .borrowMutable,
            requiresReference: module.requiresReferencePass(.custom(def.name))
        )
        let fid = allocateFunctionStub(
            name: "\(def.name).__deinit",
            displayName: "\(def.name).deinit",
            params: [selfParam],
            returnType: .void,
            returnIRType: .void,
            effects: .all
        )
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: [],
            body: body,
            selfContext: SelfContext(mode: .deinitializing, target: .struct(sid)),
            comptimeInvParams: [:]
        ))
        return fid
    }

    private func populatePendingUnions() throws {
        for def in pendingUnionDefs {
            let savedUnit = currentChunkUnitID
            defer { currentChunkUnitID = savedUnit }
            if chunkingActive, let owner = typeOwnerUnitIDByName[def.name] {
                currentChunkUnitID = owner
            }
            let uid = def.id
            let loweredVariants = try def.variants.map { v in
                IRUnionVariantLayout(
                    name: v.name,
                    fields: try v.fields.map {
                        IRStructFieldLayout(name: $0.name, type: IRTypeDescriptor($0.type), irType: try module.lowerType($0.type))
                    }
                )
            }
            module.unions[uid].variants = loweredVariants
            IRLayoutSpecialClassifier.classify(union: &module.unions[uid])
            for method in def.methods where method.isStatic {
                if method.isStaticConstant {
                    guard case .returnStmt(let value?)? = method.body.first else { continue }
                    let canonical = LilaTypeChecker.staticConstantCanonicalName(
                        ownerCallGraphID: def.name,
                        member: method.name
                    )
                    try registerGlobal(name: canonical, type: method.returnType, valueExpr: value, isMutable: false)
                } else {
                    let canonical = LilaTypeChecker.staticFunctionCanonicalName(
                        ownerCallGraphID: def.name,
                        member: method.name
                    )
                    try registerTopLevelFunction(
                        name: canonical,
                        annotations: method.annotations,
                        isComptime: false,
                        params: method.params,
                        returnType: method.returnType,
                        body: method.body
                    )
                }
            }
            for method in def.methods where !method.isStatic && module.unions[uid].methodEntry(named: method.name) == nil {
                try registerUnionMethod(method, on: def)
            }
        }
        pendingUnionDefs.removeAll()
    }

    private func registerUnionMethod(_ method: LoweredObjectMethod, on def: PendingUnionDef) throws {
        let uid = def.id
        let selfIRType: IRType = method.isMutating ? .ref(.unionType(uid)) : .unionType(uid)
        let unionIRType = IRType.unionType(uid)
        let copyableSyncReceiver = !method.isConsuming && !method.isMutating
            && module.layouts.irTypeContainsSyncPointer(unionIRType)
            && module.layouts.irTypeIsCopyable(unionIRType)
        let selfPassMode: IRParamPassMode = method.isConsuming
            ? .ownedTransfer
            : (method.isMutating ? .borrowMutable : (copyableSyncReceiver ? .byValue : .borrowReadOnly))
        let selfMode: LilaSelfMode = method.isConsuming ? .consuming : (method.isMutating ? .mutating : .readOnly)
        let selfParam = IRParam(
            name: "self",
            type: .custom(def.name),
            irType: selfIRType,
            passMode: selfPassMode,
            requiresReference: module.requiresReferencePass(.custom(def.name))
        )
        let canonicalMethodName = "\(def.name).\(method.name)"
        let loweredParams = try lowerParams(method.params)
        let fid = allocateFunctionStub(
            name: canonicalMethodName,
            displayName: canonicalMethodName,
            params: [selfParam] + loweredParams,
            returnType: method.returnType,
            returnIRType: try module.lowerType(method.returnType),
            effects: method.annotations.effectiveEffects(default: .unannotatedDefault),
            annotations: method.annotations
        )
        let reflectionAlias = "__LilaMethodRef_\(canonicalMethodName)"
        if module.funcIDByName[reflectionAlias] == nil {
            module.funcIDByName[reflectionAlias] = fid
        }
        module.unions[uid].addMethod(IRMethodEntry(
            name: method.name,
            funcID: fid,
            isMutating: method.isMutating,
            isConsuming: method.isConsuming,
            visibility: IRVisibility(method.visibility),
            params: loweredParams,
            returnType: IRTypeDescriptor(method.returnType),
            returnIRType: try module.lowerType(method.returnType)
        ))
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: method.params,
            body: method.body,
            selfContext: SelfContext(mode: selfMode, target: .union(uid)),
            comptimeInvParams: specializedInvocationParams[canonicalMethodName] ?? [:]
        ))
    }

    private func populatePendingObjects() throws {
        for def in pendingObjectDefs {
            let savedUnit = currentChunkUnitID
            defer { currentChunkUnitID = savedUnit }
            if chunkingActive, let owner = typeOwnerUnitIDByName[def.name] {
                currentChunkUnitID = owner
            }
            let oid = def.id
            let selfIRType: IRType = def.isSynchronized ? .syncObjectType(oid) : .objectType(oid)
            let mutSelfIRType: IRType = def.isSynchronized ? .syncObjectType(oid) : .ref(.objectType(oid))
            let deinitSelfIRType: IRType = .ref(def.isSynchronized ? .syncObjectType(oid) : .objectType(oid))

            let fieldLayouts = try makeObjectFieldLayouts(for: def)
            let initParams = try def.initializer.map { try lowerParams($0.params) } ?? []
            var objectLayout = IRObjectLayout(
                id: oid,
                name: def.name,
                isSynchronized: def.isSynchronized,
                isIsolated: def.isIsolated,
                fields: fieldLayouts,
                initFunc: module.objects[oid].initFunc,
                initVisibility: IRVisibility(def.initializer?.visibility ?? .public),
                initParams: initParams,
                deinitFunc: module.objects[oid].deinitFunc,
                methods: module.objects[oid].methods,
                needsDrop: def.isIsolated || module.objects[oid].needsDrop
            )
            IRLayoutSpecialClassifier.classify(object: &objectLayout)
            module.objects[oid] = objectLayout

            let selfPassModeForMut: IRParamPassMode = def.isSynchronized ? .byValue : .borrowMutable

            if let initDef = def.initializer, module.objects[oid].initFunc == nil {
                try registerObjectInitializer(
                    initDef,
                    on: def,
                    mutSelfIRType: mutSelfIRType,
                    selfPassMode: selfPassModeForMut
                )
            }

            if let deinitBody = def.deinitBody, module.objects[oid].deinitFunc == nil {
                try registerObjectDeinit(
                    deinitBody,
                    on: def,
                    mutSelfIRType: deinitSelfIRType,
                    selfPassMode: .borrowMutable
                )
            }

            for method in def.methods where method.isStatic {
                if method.isStaticConstant {
                    guard case .returnStmt(let value?)? = method.body.first else { continue }
                    let canonical = LilaTypeChecker.staticConstantCanonicalName(
                        ownerCallGraphID: def.name,
                        member: method.name
                    )
                    try registerGlobal(name: canonical, type: method.returnType, valueExpr: value, isMutable: false)
                } else {
                    let canonical = LilaTypeChecker.staticFunctionCanonicalName(
                        ownerCallGraphID: def.name,
                        member: method.name
                    )
                    try registerTopLevelFunction(
                        name: canonical,
                        annotations: method.annotations,
                        isComptime: false,
                        params: method.params,
                        returnType: method.returnType,
                        body: method.body
                    )
                }
            }
            for method in def.methods where !method.isStatic && module.objects[oid].methodEntry(named: method.name) == nil {
                try registerObjectMethod(
                    method,
                    on: def,
                    selfIRType: selfIRType,
                    mutSelfIRType: mutSelfIRType
                )
            }
        }
        pendingObjectDefs.removeAll()
    }

    private func makeObjectFieldLayouts(for def: PendingObjectDef) throws -> [IRObjectFieldLayout] {
        var fieldLayouts: [IRObjectFieldLayout] = []
        fieldLayouts.reserveCapacity(def.fields.count)
        for f in def.fields {
            let fieldIRType = try module.lowerType(f.type)
            var defaultFnID: IRFuncID? = nil
            if let defExpr = f.defaultValue {
                let fid = allocateFunctionStub(
                    name: "\(def.name).__default_\(f.name)",
                    displayName: "\(def.name).\(f.name)",
                    params: [],
                    returnType: f.type,
                    returnIRType: fieldIRType,
                    effects: .contained
                )
                defaultFnID = fid
                pendingGlobalInits.append(.fieldDefault(funcID: fid, type: f.type, expr: defExpr))
            }
            fieldLayouts.append(IRObjectFieldLayout(
                name: f.name,
                type: IRTypeDescriptor(f.type),
                irType: fieldIRType,
                isMutable: f.isMutable,
                visibility: IRVisibility(f.visibility),
                defaultFunc: defaultFnID
            ))
        }
        return fieldLayouts
    }

    private func registerObjectInitializer(
        _ initDef: LoweredObjectInit,
        on def: PendingObjectDef,
        mutSelfIRType: IRType,
        selfPassMode: IRParamPassMode
    ) throws {
        let oid = def.id
        let selfParam = IRParam(
            name: "self",
            type: .custom(def.name),
            irType: mutSelfIRType,
            passMode: selfPassMode,
            requiresReference: module.requiresReferencePass(.custom(def.name))
        )
        let loweredParams = try lowerParams(initDef.params)
        let fid = allocateFunctionStub(
            name: "\(def.name).__init",
            displayName: "\(def.name).init",
            params: [selfParam] + loweredParams,
            returnType: .void,
            returnIRType: .void,
            effects: initDef.annotations.effectiveEffects(default: def.isSynchronized ? .contained : .unannotatedDefault),
            annotations: initDef.annotations,
            isSynchronizedMethod: def.isSynchronized,
            isIsolatedObjectMethod: def.isIsolated
        )
        module.objects[oid].initFunc = fid
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: initDef.params,
            body: initDef.body,
            selfContext: SelfContext(mode: .initializing, target: .object(oid)),
            comptimeInvParams: [:]
        ))
    }

    private func registerObjectDeinit(
        _ deinitBody: [LoweredStmt],
        on def: PendingObjectDef,
        mutSelfIRType: IRType,
        selfPassMode: IRParamPassMode
    ) throws {
        let oid = def.id
        let selfParam = IRParam(
            name: "self",
            type: .custom(def.name),
            irType: mutSelfIRType,
            passMode: selfPassMode,
            requiresReference: module.requiresReferencePass(.custom(def.name))
        )
        let fid = allocateFunctionStub(
            name: "\(def.name).__deinit",
            displayName: "\(def.name).deinit",
            params: [selfParam],
            returnType: .void,
            returnIRType: .void,
            effects: .all,
            isSynchronizedMethod: def.isSynchronized,
            isIsolatedObjectMethod: def.isIsolated
        )
        module.objects[oid].deinitFunc = fid
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: [],
            body: deinitBody,
            selfContext: SelfContext(mode: .deinitializing, target: .object(oid)),
            comptimeInvParams: [:]
        ))
    }

    private func registerObjectMethod(
        _ method: LoweredObjectMethod,
        on def: PendingObjectDef,
        selfIRType: IRType,
        mutSelfIRType: IRType
    ) throws {
        let oid = def.id
        let methodSelfType = method.isMutating ? mutSelfIRType : selfIRType
        let selfPassMode: IRParamPassMode = def.isSynchronized
            ? .byValue
            : (method.isConsuming ? .ownedTransfer : (method.isMutating ? .borrowMutable : .borrowReadOnly))
        let selfMode: LilaSelfMode = method.isConsuming
            ? .consuming
            : (method.isMutating ? .mutating : .readOnly)
        let selfParam = IRParam(
            name: "self",
            type: .custom(def.name),
            irType: methodSelfType,
            passMode: selfPassMode,
            requiresReference: module.requiresReferencePass(.custom(def.name))
        )
        let canonicalMethodName = "\(def.name).\(method.name)"
        let loweredParams = try lowerParams(method.params)
        let fid = allocateFunctionStub(
            name: canonicalMethodName,
            displayName: canonicalMethodName,
            params: [selfParam] + loweredParams,
            returnType: method.returnType,
            returnIRType: try module.lowerType(method.returnType),
            effects: method.annotations.effectiveEffects(default: def.isSynchronized ? .contained : .unannotatedDefault),
            annotations: method.annotations,
            isSynchronizedMethod: def.isSynchronized,
            isIsolatedObjectMethod: def.isIsolated
        )
        let reflectionAlias = "__LilaMethodRef_\(canonicalMethodName)"
        if module.funcIDByName[reflectionAlias] == nil {
            module.funcIDByName[reflectionAlias] = fid
        }
        module.objects[oid].addMethod(IRMethodEntry(
            name: method.name,
            funcID: fid,
            isMutating: method.isMutating,
            isConsuming: method.isConsuming,
            visibility: IRVisibility(method.visibility),
            params: loweredParams,
            returnType: IRTypeDescriptor(method.returnType),
            returnIRType: try module.lowerType(method.returnType)
        ))
        pendingFuncBodies.append(PendingFuncBody(
            funcID: fid,
            params: method.params,
            body: method.body,
            selfContext: SelfContext(mode: selfMode, target: .object(oid)),
            comptimeInvParams: specializedInvocationParams[canonicalMethodName] ?? [:]
        ))
    }

    private func recomputeNeedsDrop() {
        // Reset to base conditions first so incremental REPL lowering cannot keep
        // stale transitive `needsDrop` flags from a previous pass.
        for i in module.structs.indices {
            module.structs[i].needsDrop = module.structs[i].deinitFunc != nil
        }
        for i in module.objects.indices {
            let o = module.objects[i]
            module.objects[i].needsDrop = !o.isSynchronized && (o.isIsolated || o.deinitFunc != nil)
        }
        for i in module.unions.indices {
            module.unions[i].needsDrop = false
        }
        var changed = true
        while changed {
            changed = false
            for i in 0..<module.structs.count {
                let s = module.structs[i]
                let needs = s.deinitFunc != nil || s.fields.contains { module.typeNeedsDrop($0.irType) }
                if needs && !s.needsDrop {
                    module.structs[i].needsDrop = true
                    changed = true
                }
            }
            for i in 0..<module.objects.count {
                let o = module.objects[i]
                // Synchronized objects are heap-allocated monitor boxes and are never value-dropped
                // at scope exit (matching `IRLayoutTable.typeNeedsDrop` for `.syncObjectType`).
                if o.isSynchronized { continue }
                let needs = o.isIsolated || o.deinitFunc != nil || o.fields.contains { module.typeNeedsDrop($0.irType) }
                if needs && !o.needsDrop {
                    module.objects[i].needsDrop = true
                    changed = true
                }
            }
            for i in 0..<module.unions.count {
                let u = module.unions[i]
                let needs = u.variants.contains { v in v.fields.contains { module.typeNeedsDrop($0.irType) } }
                if needs && !u.needsDrop {
                    module.unions[i].needsDrop = true
                    changed = true
                }
            }
        }
    }

    private func lowerAllPending() throws {
        var functionCandidates = chunkingActive
            ? PortableIRChunkLinker.functionNameCandidates(module)
            : [:]

        func recordNewFunctionNames(since startCount: Int) {
            guard chunkingActive, startCount < module.functions.count else { return }
            for id in startCount..<module.functions.count {
                functionCandidates[module.functions[id].name, default: []].append(id)
            }
        }

        while !pendingGlobalInits.isEmpty || !pendingFuncBodies.isEmpty {
            let globalsToLower = pendingGlobalInits
            pendingGlobalInits.removeAll()
            for initItem in globalsToLower {
                let owner = ownerUnitID(forPendingInit: initItem)
                if chunkingActive, let owner, let chunk = usableHitChunk(forUnitID: owner) {
                    let beforeCount = module.functions.count
                    do {
                        if try linkPendingInitFromChunk(
                            initItem,
                            ownerUnitID: owner,
                            chunk: chunk,
                            functionCandidates: functionCandidates
                        ) {
                            recordNewFunctionNames(since: beforeCount)
                            continue
                        }
                    } catch {
                        invalidateChunkUnitHit(unitID: owner)
                        LilaCompilationCache.shared.recordIRChunkFallback()
                    }
                }
                let beforeCount = module.functions.count
                try lowerPendingInitNormally(initItem, ownerUnitID: owner)
                if chunkingActive, let owner {
                    let newIDs = Array(beforeCount..<module.functions.count)
                    recordBodyGroupIfNeeded(initItem, ownerUnitID: owner, newFunctionIDs: newIDs)
                }
                recordNewFunctionNames(since: beforeCount)
            }

            let funcsToLower = pendingFuncBodies
            pendingFuncBodies.removeAll()
            for item in funcsToLower {
                let owner = funcOwnerUnitIDByID[item.funcID]
                if chunkingActive, let owner, let chunk = usableHitChunk(forUnitID: owner) {
                    let beforeCount = module.functions.count
                    do {
                        if try linkPendingFunctionBodyFromChunk(
                            item,
                            ownerUnitID: owner,
                            chunk: chunk,
                            functionCandidates: functionCandidates
                        ) {
                            recordNewFunctionNames(since: beforeCount)
                            continue
                        }
                    } catch {
                        invalidateChunkUnitHit(unitID: owner)
                        LilaCompilationCache.shared.recordIRChunkFallback()
                    }
                }
                let beforeCount = module.functions.count
                try lowerPendingFunctionBodyNormally(item, ownerUnitID: owner)
                if chunkingActive, let owner {
                    let newIDs = Array(beforeCount..<module.functions.count)
                    recordBodyGroupIfNeeded(
                        forFunctionID: item.funcID,
                        ownerUnitID: owner,
                        newFunctionIDs: newIDs
                    )
                }
                recordNewFunctionNames(since: beforeCount)
            }
        }
        try module.finalizeABI()
    }

    private func lowerPendingInitNormally(_ initItem: PendingInit, ownerUnitID: Int?) throws {
        let savedUnit = currentChunkUnitID
        currentChunkUnitID = ownerUnitID ?? currentChunkUnitID
        defer { currentChunkUnitID = savedUnit }
        try lowerPendingInit(initItem)
    }

    private func lowerPendingInit(_ initItem: PendingInit) throws {
        switch initItem {
        case .destructure(let groupID, let pattern, let sourceType, let expr, let bindingGlobalIDs, let bindingTypes):
            let firstName = bindingGlobalIDs.keys.sorted().first ?? "\(groupID)"
            let initName = "__global_destructure_init_\(firstName)"
            let fid = allocateFunctionStub(
                name: initName,
                displayName: initName,
                params: [],
                returnType: .void,
                returnIRType: .void,
                effects: .all
            )
            let groupGlobalIDs = Set(bindingGlobalIDs.values).union([groupID]).sorted()
            for gid in groupGlobalIDs {
                module.globals[gid].initFunc = fid
                module.globals[gid].initGroupID = groupID
            }
            let builder = FunctionLowerer(
                lowerer: self,
                funcID: fid,
                params: [],
                returnType: .void,
                selfContext: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            try builder.lowerTopLevelDestructureBody(
                pattern: pattern,
                sourceType: sourceType,
                valueExpr: expr,
                bindingGlobalIDs: bindingGlobalIDs,
                bindingTypes: bindingTypes
            )
            return
        case .global(let gid, let name, let type, let expr):
            let initName = "__global_init_\(name)"
            let fid = allocateFunctionStub(
                name: initName,
                displayName: initName,
                params: [],
                returnType: type,
                returnIRType: try module.lowerType(type),
                effects: .all
            )
            module.globals[gid].initFunc = fid
            let builder = FunctionLowerer(
                lowerer: self,
                funcID: fid,
                params: [],
                returnType: type,
                selfContext: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            try builder.lowerExprReturnBody(expr)
            return
        case .fieldDefault(let defaultFuncID, let type, let expr):
            let builder = FunctionLowerer(
                lowerer: self,
                funcID: defaultFuncID,
                params: [],
                returnType: type,
                selfContext: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            try builder.lowerExprReturnBody(expr)
        }
    }

    private func lowerPendingFunctionBodyNormally(_ item: PendingFuncBody, ownerUnitID: Int?) throws {
        let savedUnit = currentChunkUnitID
        currentChunkUnitID = ownerUnitID ?? currentChunkUnitID
        defer { currentChunkUnitID = savedUnit }
        try lowerPendingFunctionBody(item)
    }

    private func lowerPendingFunctionBody(_ item: PendingFuncBody) throws {
        let fnMeta = module.functions[item.funcID]
        let builder = FunctionLowerer(
            lowerer: self,
            funcID: item.funcID,
            params: item.params,
            returnType: fnMeta.returnType.toLilaType(),
            selfContext: item.selfContext,
            captures: [],
            comptimeInvParams: item.comptimeInvParams
        )
        try builder.lowerFunctionBody(item.body)
    }

    // MARK: - Chunk Hit Linking & Body Group Recording

    func usableHitChunk(forUnitID unitID: Int) -> PortableIRChunk? {
        guard let idx = chunkUnitIndexByStatementIndex[unitID],
              chunkUnits.indices.contains(idx),
              chunkUnits[idx].hitIsUsable else {
            return nil
        }
        return chunkUnits[idx].hitChunk
    }

    func invalidateChunkUnitHit(unitID: Int) {
        guard let idx = chunkUnitIndexByStatementIndex[unitID],
              chunkUnits.indices.contains(idx) else { return }
        chunkUnits[idx].hitIsUsable = false
        chunkUnits[idx].hitChunk = nil
        if let key = chunkUnits[idx].plan.key {
            LilaCompilationCache.shared.removeIRChunk(key: key)
        }
    }

    private func ownerUnitID(forPendingInit item: PendingInit) -> Int? {
        switch item {
        case .fieldDefault(let funcID, _, _):
            return funcOwnerUnitIDByID[funcID]
        case .global(let gid, _, _, _):
            return globalOwnerUnitIDByID[gid]
        case .destructure(_, _, _, _, let bindingGlobalIDs, _):
            for gid in bindingGlobalIDs.values.sorted() {
                if let owner = globalOwnerUnitIDByID[gid] { return owner }
            }
            return nil
        }
    }

    private func linkPendingInitFromChunk(
        _ item: PendingInit,
        ownerUnitID: Int,
        chunk: PortableIRChunk,
        functionCandidates: [String: [IRFuncID]]
    ) throws -> Bool {
        switch item {
        case .fieldDefault(let defaultFuncID, _, _):
            let fnName = module.functions[defaultFuncID].name
            let ids = try PortableIRChunkLinker.linkFunctionBody(
                named: fnName,
                groupKind: .function(fnName),
                chunk: chunk,
                into: &module,
                functionCandidates: functionCandidates
            )
            recordChunkLinkedFunctions(ids, chunk: chunk, ownerUnitID: ownerUnitID)
            return true
        case .global(let gid, let name, _, _):
            let ids = try PortableIRChunkLinker.linkGlobalInit(
                globalName: name,
                chunk: chunk,
                globalID: gid,
                into: &module,
                functionCandidates: functionCandidates
            )
            recordChunkLinkedFunctions(ids, chunk: chunk, ownerUnitID: ownerUnitID)
            return true
        case .destructure:
            return false
        }
    }

    private func linkPendingFunctionBodyFromChunk(
        _ item: PendingFuncBody,
        ownerUnitID: Int,
        chunk: PortableIRChunk,
        functionCandidates: [String: [IRFuncID]]
    ) throws -> Bool {
        let fnName = module.functions[item.funcID].name
        let ids = try PortableIRChunkLinker.linkFunctionBody(
            named: fnName,
            groupKind: .function(fnName),
            chunk: chunk,
            into: &module,
            functionCandidates: functionCandidates
        )
        recordChunkLinkedFunctions(ids, chunk: chunk, ownerUnitID: ownerUnitID)
        return true
    }

    private func recordChunkLinkedFunctions(
        _ ids: [IRFuncID],
        chunk: PortableIRChunk,
        ownerUnitID: Int
    ) {
        guard !ids.isEmpty else { return }
        for id in ids where module.functions.indices.contains(id) {
            funcOwnerUnitIDByID[id] = ownerUnitID
        }
    }

    private func recordBodyGroupIfNeeded(
        _ initItem: PendingInit,
        ownerUnitID: Int,
        newFunctionIDs: [IRFuncID]
    ) {
        switch initItem {
        case .fieldDefault(let defaultFuncID, _, _):
            guard !newFunctionIDs.isEmpty, module.functions.indices.contains(defaultFuncID) else { return }
            recordBodyGroup(
                ownerUnitID: ownerUnitID,
                kind: .function(module.functions[defaultFuncID].name),
                functionIDs: newFunctionIDs
            )
        case .global(_, let name, _, _):
            guard !newFunctionIDs.isEmpty else { return }
            recordBodyGroup(
                ownerUnitID: ownerUnitID,
                kind: .globalInit(name),
                functionIDs: newFunctionIDs
            )
        case .destructure:
            break
        }
    }

    private func recordBodyGroupIfNeeded(
        forFunctionID funcID: IRFuncID,
        ownerUnitID: Int,
        newFunctionIDs: [IRFuncID]
    ) {
        guard !newFunctionIDs.isEmpty, module.functions.indices.contains(funcID) else { return }
        recordBodyGroup(
            ownerUnitID: ownerUnitID,
            kind: .function(module.functions[funcID].name),
            functionIDs: newFunctionIDs
        )
    }

    private func recordBodyGroup(
        ownerUnitID: Int,
        kind: PortableIRBodyGroupKind,
        functionIDs: [IRFuncID]
    ) {
        bodyGroupRecordsByUnit[ownerUnitID, default: []].append(
            BodyGroupRecord(kind: kind, functionIDs: functionIDs)
        )
    }

    func allocateFunctionStub(
        name: String,
        displayName: String,
        params: [IRParam],
        returnType: LilaType,
        returnIRType: IRType,
        effects: LilaEffectSet,
        annotations: LilaAnnotations = .empty,
        captureCount: Int = 0,
        captures: [IRCaptureSignature] = [],
        isSynchronizedMethod: Bool = false,
        isIsolatedObjectMethod: Bool = false,
        isComptimeOnly: Bool = false
    ) -> IRFuncID {
        let id = module.functions.count
        module.functions.append(IRFunction(
            id: id,
            name: name,
            displayName: displayName,
            params: params,
            returnType: IRTypeDescriptor(returnType),
            returnIRType: returnIRType,
            effects: IREffectSet(effects),
            annotations: IRAnnotations(annotations),
            captureCount: max(captureCount, captures.count),
            captures: captures,
            isSynchronizedMethod: isSynchronizedMethod,
            isIsolatedObjectMethod: isIsolatedObjectMethod,
            isComptimeOnly: isComptimeOnly
        ))
        if chunkingActive, let unit = currentChunkUnitID {
            funcOwnerUnitIDByID[id] = unit
        }
        return id
    }

    // MARK: - Union drop/deinit synthesis

    private var pendingUnionDeinitBodies: [(funcID: IRFuncID, unionID: IRTypeID)] = []

    private func synthesizeUnionDeinitFunctions() throws {
        let savedUnit = currentChunkUnitID
        defer { currentChunkUnitID = savedUnit }
        for uid in module.unions.indices where module.unions[uid].needsDrop && module.unions[uid].deinitFunc == nil {
            let union = module.unions[uid]
            if chunkingActive {
                currentChunkUnitID = typeOwnerUnitIDByName[union.name]
            }
            let fid = allocateFunctionStub(
                name: "\(union.name).__drop",
                displayName: "\(union.name).drop",
                params: [IRParam(
                    name: "self",
                    type: .custom(union.name),
                    irType: .ref(.unionType(uid)),
                    passMode: .borrowMutable,
                    requiresReference: module.requiresReferencePass(.custom(union.name))
                )],
                returnType: .void,
                returnIRType: .void,
                effects: .all
            )
            module.unions[uid].deinitFunc = fid
            pendingUnionDeinitBodies.append((fid, uid))
        }
    }

    private func populateSynthesizedUnionDeinitBodies() throws {
        guard !pendingUnionDeinitBodies.isEmpty else { return }
        let items = pendingUnionDeinitBodies
        pendingUnionDeinitBodies.removeAll()
        for item in items {
            let uid = item.unionID
            guard module.unions.indices.contains(uid), module.functions.indices.contains(item.funcID) else { continue }
            let union = module.unions[uid]
            if chunkingActive,
               let owner = typeOwnerUnitIDByName[union.name],
               let chunk = usableHitChunk(forUnitID: owner) {
                let fnName = module.functions[item.funcID].name
                do {
                    _ = try PortableIRChunkLinker.linkFunctionBody(
                        named: fnName,
                        groupKind: nil,
                        chunk: chunk,
                        into: &module
                    )
                    continue
                } catch {
                    invalidateChunkUnitHit(unitID: owner)
                }
            }
            let selfReg = 0
            let valueReg = 1
            let tagReg = 2
            var locals: [IRLocal] = [
                IRLocal(reg: selfReg, name: "self", type: .ref(.unionType(uid))),
                IRLocal(reg: valueReg, name: "value", type: .unionType(uid)),
                IRLocal(reg: tagReg, name: "tag", type: .int64),
                IRLocal(reg: 3, name: "__void", type: .void),
            ]
            var blocks: [IRBasicBlock] = []
            let entryInsts: [IRInst] = [
                .loadRef(dst: valueReg, ref: selfReg),
                .getUnionTag(dst: tagReg, target: valueReg),
            ]
            var nextReg = 4
            var cases: [IRSwitchCase] = []
            var variantBlocks: [IRBasicBlock] = []
            for (vIdx, variant) in union.variants.enumerated() {
                let blockID = 1 + vIdx
                cases.append(IRSwitchCase(variantIndex: vIdx, block: blockID))
                var insts: [IRInst] = []
                for (fIdx, field) in variant.fields.enumerated() where module.typeNeedsDrop(field.irType) {
                    let fieldReg = nextReg
                    nextReg += 1
                    locals.append(IRLocal(reg: fieldReg, name: field.name, type: field.irType))
                    insts.append(.getUnionField(dst: fieldReg, target: valueReg, fieldIndex: fIdx))
                    insts.append(.dropValue(src: fieldReg, drop: module.dropRecord(for: field.irType)))
                }
                insts.append(.loadConst(dst: 3, value: .void))
                variantBlocks.append(IRBasicBlock(
                    id: blockID,
                    label: "union_drop_\(vIdx)",
                    instructions: insts,
                    terminator: .returnValue(3)
                ))
            }
            let defaultBlockID = 1 + union.variants.count
            let defaultInsts: [IRInst] = [.loadConst(dst: 3, value: .void)]
            blocks.append(IRBasicBlock(
                id: 0,
                label: "entry",
                instructions: entryInsts,
                terminator: .switchTag(tag: tagReg, cases: cases, defaultBlock: defaultBlockID)
            ))
            blocks.append(contentsOf: variantBlocks)
            blocks.append(IRBasicBlock(
                id: defaultBlockID,
                label: "union_drop_default",
                instructions: defaultInsts,
                terminator: .returnValue(3)
            ))
            var fn = module.functions[item.funcID]
            fn.paramRegs = [selfReg]
            fn.locals = locals
            fn.blocks = blocks
            fn.refreshMonitorUnwind()
            module.functions[item.funcID] = fn
            _ = entryInsts
        }
        try module.finalizeABI()
    }
}

