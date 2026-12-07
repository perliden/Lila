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

    public var description: String {
        switch self {
        case .unsupportedConstruct(let msg):
            return "IR lowering error: \(msg)"
        }
    }
}

public final class LilaIRLowerer {
    public internal(set) var module: IRModule

    // Track object AST definitions for field default expressions & metadata
    private var objectFieldDefaults: [IRTypeID: [Int: LilaExpr]] = [:]
    private var structASTDecls: [String: (fields: [LilaStructField], deinitBody: [LilaStmt]?)] = [:]
    private var objectASTDecls: [String: (
        isSynchronized: Bool,
        isIsolated: Bool,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitBody: [LilaStmt]?,
        methods: [LilaObjectMethod]
    )] = [:]

    // Pending bodies to lower after all declarations are registered
    private var pendingFuncBodies: [(funcID: IRFuncID, params: [LilaParam], body: [LilaStmt], selfMode: LilaSelfMode?, selfObjID: IRTypeID?, selfStructID: IRTypeID?, selfUnionID: IRTypeID?, comptimeInvParams: [String: InvocationDescriptor])] = []
    private var pendingGlobalInits: [(globalID: IRGlobalID, name: String, type: LilaType, expr: LilaExpr)] = []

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
        guard module.unionIDByName["ReflectPointerAccess"] == nil else { return }
        let id = module.unions.count
        let variants = ["Single", "Multiple", "Sync", "Local", "NotAPointer", "Isolated"].map {
            IRUnionVariantLayout(name: $0, fields: [])
        }
        module.unions.append(IRUnionLayout(
            id: id,
            name: "ReflectPointerAccess",
            variants: variants,
            needsDrop: false,
            methods: [:]
        ))
        module.unionIDByName["ReflectPointerAccess"] = id
    }

    public struct Snapshot {
        let module: IRModule
        let objectFieldDefaults: [IRTypeID: [Int: LilaExpr]]
        let structASTDecls: [String: (fields: [LilaStructField], deinitBody: [LilaStmt]?)]
        let objectASTDecls: [String: (
            isSynchronized: Bool,
            isIsolated: Bool,
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            deinitBody: [LilaStmt]?,
            methods: [LilaObjectMethod]
        )]
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            module: module,
            objectFieldDefaults: objectFieldDefaults,
            structASTDecls: structASTDecls,
            objectASTDecls: objectASTDecls
        )
    }

    public func restore(_ snap: Snapshot) {
        self.module = snap.module
        self.objectFieldDefaults = snap.objectFieldDefaults
        self.structASTDecls = snap.structASTDecls
        self.objectASTDecls = snap.objectASTDecls
        self.pendingFuncBodies.removeAll()
        self.pendingGlobalInits.removeAll()
        self.pendingUnionDefs.removeAll()
    }

    // MARK: - Top-Level Entry Points

    /// Lowers a complete checked program AST into an `IRModule`.
    public static func lowerProgram(
        statements: [LilaStmt],
        mainName: String?,
        specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:],
        comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    ) throws -> IRModule {
        let lowerer = LilaIRLowerer(
            specializedInvocationParams: specializedInvocationParams,
            comptimeInvocationLiterals: comptimeInvocationLiterals
        )
        try lowerer.registerTopLevelAndNestedTypes(in: statements, includeTopLevelFunctions: true)
        try lowerer.lowerAllPending()
        if let mainName, let fid = lowerer.module.funcIDByName[mainName] {
            lowerer.module.mainFuncID = fid
        }
        return lowerer.module
    }

    /// Incrementally lowers a batch of REPL statements into an existing `IRModule`,
    /// returning the new module and an optional turn entry function ID plus whether its last statement is an expression value to print.
    public func lowerInteractiveTurn(
        statements: [LilaStmt]
    ) throws -> (module: IRModule, entryFuncID: IRFuncID?, printsLastExpr: Bool) {
        var declStmts: [LilaStmt] = []
        var execStmts: [LilaStmt] = []
        for stmt in statements {
            switch stmt {
            case .structDecl, .unionDecl, .objectDecl, .funcDecl:
                declStmts.append(stmt)
            case .letDecl, .varDecl:
                declStmts.append(stmt)
            case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .openDecl, .moduleHeader, .moduleDecl, .strictnessDirective, .documented:
                break
            default:
                execStmts.append(stmt)
            }
        }

        let prevGlobalCount = module.globals.count
        try registerTopLevelAndNestedTypes(in: declStmts + execStmts, includeTopLevelFunctions: true)
        try lowerAllPending()

        let newGlobalIDs = Array(prevGlobalCount..<module.globals.count)
        var entryFuncID: IRFuncID? = nil
        var printsLastExpr = false

        if !newGlobalIDs.isEmpty || !execStmts.isEmpty {
            let entryName = "__repl_turn_\(module.functions.count)"
            let lastIsExpr: Bool
            if case .expr = execStmts.last {
                lastIsExpr = true
            } else {
                lastIsExpr = false
            }
            printsLastExpr = lastIsExpr

            let funcID = allocateFunctionStub(
                name: entryName,
                displayName: entryName,
                params: [],
                returnType: .void,
                returnIRType: .any,
                effects: .all,
                isPure: false
            )
            let builder = FunctionLowerer(
                lowerer: self,
                funcID: funcID,
                params: [],
                returnType: .void,
                returnIRType: .any,
                selfMode: nil,
                selfObjID: nil,
                selfStructID: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            for gid in newGlobalIDs {
                if let initFn = module.globals[gid].initFunc {
                    let valReg = builder.allocReg(name: "", type: module.globals[gid].irType)
                    builder.emit(.callDirect(dst: valReg, funcID: initFn, args: []))
                    builder.emit(.storeGlobal(globalID: gid, src: valReg))
                }
            }
            let lastExprReg = try builder.lowerInteractiveBody(execStmts)
            if let lastExprReg {
                builder.finish(terminator: .returnValue(lastExprReg))
            } else {
                let vReg = builder.allocReg(name: "", type: .void)
                builder.emit(.loadConst(dst: vReg, value: .void))
                builder.finish(terminator: .returnValue(vReg))
            }
            entryFuncID = funcID
        }

        return (module, entryFuncID, printsLastExpr)
    }

    /// Registers comptime declarations/functions from a `LilaTypeEnv` and lowers them onto the shared `IRModule`.
    public func registerComptimeEnvironment(
        declarations: [LilaStmt],
        comptimeFunctions: [String: CheckedFunctionSig],
        externalGlobals: [(name: String, type: LilaType, isMutable: Bool)] = []
    ) throws {
        var extraDecls: [LilaStmt] = []
        for (canonical, sig) in comptimeFunctions {
            if let body = sig.comptimeBody {
                extraDecls.append(.funcDecl(
                    visibility: .private,
                    annotations: sig.annotations,
                    isComptime: true,
                    name: canonical,
                    typeParams: [],
                    params: sig.params,
                    returnType: sig.returnType,
                    body: body,
                    whereDecls: []
                ))
            }
        }
        try registerTopLevelAndNestedTypes(in: declarations + extraDecls, includeTopLevelFunctions: true)
        for g in externalGlobals where module.globalIDByName[g.name] == nil {
            let gid = module.globals.count
            module.globals.append(IRGlobal(
                id: gid,
                name: g.name,
                type: g.type,
                irType: module.lowerType(g.type),
                isMutable: g.isMutable,
                initFunc: nil
            ))
            module.globalIDByName[g.name] = gid
        }
        try lowerAllPending()
    }

    /// Compiles a single `comptime { ... }` block as an entry thunk on the shared `IRModule`.
    public func compileComptimeBlock(_ body: [LilaStmt], invParams: [String: InvocationDescriptor] = [:]) throws -> IRFuncID {
        let name = "__comptime_block_\(module.functions.count)"
        let funcID = allocateFunctionStub(
            name: name,
            displayName: name,
            params: [],
            returnType: .void,
            returnIRType: .void,
            effects: .none,
            isPure: false
        )
        let builder = FunctionLowerer(
            lowerer: self,
            funcID: funcID,
            params: [],
            returnType: .void,
            returnIRType: .void,
            selfMode: nil,
            selfObjID: nil,
            selfStructID: nil,
            captures: [],
            comptimeInvParams: invParams
        )
        try builder.lowerFunctionBody(body)
        return funcID
    }

    /// Compiles a single `comptime <expr>` expression as an entry thunk returning the evaluated value.
    public func compileComptimeExpr(_ expr: LilaExpr, invParams: [String: InvocationDescriptor] = [:]) throws -> IRFuncID {
        let name = "__comptime_expr_\(module.functions.count)"
        let funcID = allocateFunctionStub(
            name: name,
            displayName: name,
            params: [],
            returnType: .void,
            returnIRType: .any,
            effects: .none,
            isPure: false
        )
        let builder = FunctionLowerer(
            lowerer: self,
            funcID: funcID,
            params: [],
            returnType: .void,
            returnIRType: .any,
            selfMode: nil,
            selfObjID: nil,
            selfStructID: nil,
            captures: [],
            comptimeInvParams: invParams
        )
        try builder.lowerExprReturnBody(expr)
        return funcID
    }

    // MARK: - Registration Pass

    private func registerTopLevelAndNestedTypes(in statements: [LilaStmt], includeTopLevelFunctions: Bool) throws {
        // 1. Register struct/union/object skeletons first (so mutual references resolve)
        scanAndRegisterTypeSkeletons(in: statements)
        // 2. Populate fields/variants & register init/deinit/method stubs
        try populateRegisteredTypes()
        // 3. Recompute transitive needsDrop flags across all layouts
        recomputeNeedsDrop()
        // 4. Register top-level functions and globals
        if includeTopLevelFunctions {
            for stmt in statements {
                switch stmt {
                case .funcDecl(_, let annotations, let isComptime, let name, _, let params, let returnType, let body, _):
                    if module.funcIDByName[name] != nil { continue }
                    let defaultEff: LilaEffectSet = (name == "main") ? .all : .none
                    let irParams = params.map {
                        IRParam(name: $0.name, lilaType: $0.type, irType: module.lowerType($0.type), isTake: $0.isTake, passMode: module.paramPassMode(for: $0))
                    }
                    let fid = allocateFunctionStub(
                        name: name,
                        displayName: name,
                        params: irParams,
                        returnType: returnType,
                        returnIRType: module.lowerType(returnType),
                        effects: annotations.effectiveEffects(default: defaultEff),
                        isPure: annotations.isPure,
                        isComptimeOnly: isComptime
                    )
                    module.funcIDByName[name] = fid
                    pendingFuncBodies.append((
                        funcID: fid,
                        params: params,
                        body: body,
                        selfMode: nil,
                        selfObjID: nil,
                        selfStructID: nil,
                        selfUnionID: nil,
                        comptimeInvParams: specializedInvocationParams[name] ?? [:]
                    ))

                case .letDecl(_, let name, let type, let valueExpr):
                    if module.globalIDByName[name] != nil { continue }
                    let gType = type ?? inferExprType(valueExpr)
                    let gid = module.globals.count
                    module.globals.append(IRGlobal(
                        id: gid,
                        name: name,
                        type: gType,
                        irType: module.lowerType(gType),
                        isMutable: false,
                        initFunc: nil
                    ))
                    module.globalIDByName[name] = gid
                    module.globalInitOrder.append(gid)
                    pendingGlobalInits.append((globalID: gid, name: name, type: gType, expr: valueExpr))

                case .varDecl(let name, let type, let valueExpr):
                    if module.globalIDByName[name] != nil { continue }
                    let gType = type ?? inferExprType(valueExpr)
                    let gid = module.globals.count
                    module.globals.append(IRGlobal(
                        id: gid,
                        name: name,
                        type: gType,
                        irType: module.lowerType(gType),
                        isMutable: true,
                        initFunc: nil
                    ))
                    module.globalIDByName[name] = gid
                    module.globalInitOrder.append(gid)
                    pendingGlobalInits.append((globalID: gid, name: name, type: gType, expr: valueExpr))

                default:
                    break
                }
            }
        }
    }

    private func scanAndRegisterTypeSkeletons(in stmts: [LilaStmt]) {
        for stmt in stmts {
            switch stmt {
            case .structDecl(_, _, let name, _, _, let fields, let deinitBody):
                if module.structIDByName[name] == nil {
                    let id = module.structs.count
                    module.structs.append(IRStructLayout(id: id, name: name, fields: []))
                    module.structIDByName[name] = id
                    structASTDecls[name] = (fields, deinitBody)
                }
            case .unionDecl(_, _, let name, _, _, let variants, _, let methods, _):
                if module.unionIDByName[name] == nil {
                    let id = module.unions.count
                    module.unions.append(IRUnionLayout(id: id, name: name, variants: []))
                    module.unionIDByName[name] = id
                    pendingUnionDefs.append((id, name, variants, methods))
                }
            case .objectDecl(_, _, let isSync, let isIsolated, _, let name, _, _, _, let fields, let initializer, let deinitDecl, let methods, _, _):
                if module.objectIDByName[name] == nil {
                    let id = module.objects.count
                    module.objects.append(IRObjectLayout(
                        id: id,
                        name: name,
                        isSynchronized: isSync,
                        isIsolated: isIsolated,
                        fields: [],
                        initVisibility: initializer?.visibility ?? .public,
                        initParams: initializer?.params ?? [],
                        needsDrop: isIsolated
                    ))
                    module.objectIDByName[name] = id
                    objectASTDecls[name] = (isSync, isIsolated, fields, initializer, deinitDecl?.body, methods)
                }
            case .ifElse(_, let t, let e):
                scanAndRegisterTypeSkeletons(in: t)
                if let e { scanAndRegisterTypeSkeletons(in: e) }
            case .whileLoop(_, let body), .forLoop(_, _, _, let body), .comptimeBlock(let body), .block(let body):
                scanAndRegisterTypeSkeletons(in: body)
            case .matchStmt(_, let arms):
                for arm in arms { scanAndRegisterTypeSkeletons(in: arm.body) }
            case .expr(let e):
                scanAndRegisterTypeSkeletons(in: e)
            case .letDecl(_, _, _, let v), .varDecl(_, _, let v), .assignment(_, let v), .memberAssignment(_, _, let v):
                scanAndRegisterTypeSkeletons(in: v)
            case .returnStmt(let v):
                if let v { scanAndRegisterTypeSkeletons(in: v) }
            case .funcDecl(_, _, _, _, _, _, _, let body, _):
                scanAndRegisterTypeSkeletons(in: body)
            default:
                break
            }
        }
    }

    private func scanAndRegisterTypeSkeletons(in expr: LilaExpr) {
        switch expr {
        case .matchExpr(let sub, let arms):
            scanAndRegisterTypeSkeletons(in: sub)
            for arm in arms {
                if let g = arm.guardExpr { scanAndRegisterTypeSkeletons(in: g) }
                scanAndRegisterTypeSkeletons(in: arm.statements)
                if let v = arm.valueExpr { scanAndRegisterTypeSkeletons(in: v) }
            }
        case .loweredClosure(_, _, _, _, _, let body):
            scanAndRegisterTypeSkeletons(in: body)
        case .unary(_, let e), .numericConvert(_, let e), .comptimeExpr(let e),
             .compileError(let e), .take(let e), .mutBorrow(let e), .allocPointer(_, let e),
             .convertPointer(_, let e), .invocation(let e), .tryExpr(let e, _),
             .optionalTake(let e, _):
            scanAndRegisterTypeSkeletons(in: e)
        case .binary(_, let l, let r), .subscriptAccess(let l, let r), .rangeExpr(let l, let r, _):
            scanAndRegisterTypeSkeletons(in: l)
            scanAndRegisterTypeSkeletons(in: r)
        case .rangeSlice(let t, let s, let e, _):
            scanAndRegisterTypeSkeletons(in: t)
            if let s { scanAndRegisterTypeSkeletons(in: s) }
            if let e { scanAndRegisterTypeSkeletons(in: e) }
        case .call(_, let args), .genericCall(_, _, let args), .constructUnion(_, _, let args):
            for a in args { scanAndRegisterTypeSkeletons(in: a.expr) }
        case .methodCall(let t, _, let args):
            scanAndRegisterTypeSkeletons(in: t)
            for a in args { scanAndRegisterTypeSkeletons(in: a.expr) }
        case .callValue(let c, let args):
            scanAndRegisterTypeSkeletons(in: c)
            for a in args { scanAndRegisterTypeSkeletons(in: a.expr) }
        case .memberAccess(let t, _):
            scanAndRegisterTypeSkeletons(in: t)
        default:
            break
        }
    }

    private var pendingUnionDefs: [(id: IRTypeID, name: String, variants: [LilaUnionVariant], methods: [LilaObjectMethod])] = []

    private func populateRegisteredTypes() throws {
        for (name, def) in structASTDecls where module.structs[module.structIDByName[name]!].fields.isEmpty && !def.fields.isEmpty {
            let sid = module.structIDByName[name]!
            let loweredFields = def.fields.map {
                IRStructFieldLayout(name: $0.name, type: $0.type, irType: module.lowerType($0.type))
            }
            module.structs[sid] = IRStructLayout(id: sid, name: name, fields: loweredFields, deinitFunc: module.structs[sid].deinitFunc)
        }
        for (name, def) in structASTDecls {
            let sid = module.structIDByName[name]!
            if let deinitBody = def.deinitBody, module.structs[sid].deinitFunc == nil {
                let selfParam = IRParam(name: "self", lilaType: .custom(name), irType: .ref(.structType(sid)), passMode: .borrowMutable)
                let fid = allocateFunctionStub(
                    name: "\(name).__deinit",
                    displayName: "\(name).deinit",
                    params: [selfParam],
                    returnType: .void,
                    returnIRType: .void,
                    effects: .all,
                    isPure: false
                )
                module.structs[sid].deinitFunc = fid
                pendingFuncBodies.append((
                    funcID: fid,
                    params: [],
                    body: deinitBody,
                    selfMode: .deinitializing,
                    selfObjID: nil,
                    selfStructID: sid,
                    selfUnionID: nil,
                    comptimeInvParams: [:]
                ))
            }
        }

        for (uid, name, variants, methods) in pendingUnionDefs {
            let loweredVariants = variants.map { v in
                IRUnionVariantLayout(
                    name: v.name,
                    fields: v.fields.map {
                        IRStructFieldLayout(name: $0.name, type: $0.type, irType: module.lowerType($0.type))
                    }
                )
            }
            module.unions[uid].variants = loweredVariants
            for method in methods where module.unions[uid].methods[method.name] == nil {
                let selfParam = IRParam(name: "self", lilaType: .custom(name), irType: .unionType(uid), passMode: .borrowReadOnly)
                let otherParams = method.params.map {
                    IRParam(name: $0.name, lilaType: $0.type, irType: module.lowerType($0.type), isTake: $0.isTake, passMode: module.paramPassMode(for: $0))
                }
                let canonicalMethodName = "\(name).\(method.name)"
                let fid = allocateFunctionStub(
                    name: canonicalMethodName,
                    displayName: canonicalMethodName,
                    params: [selfParam] + otherParams,
                    returnType: method.returnType,
                    returnIRType: module.lowerType(method.returnType),
                    effects: method.annotations.effectiveEffects(default: .none),
                    isPure: method.annotations.isPure
                )
                module.unions[uid].methods[method.name] = IRMethodEntry(
                    name: method.name,
                    funcID: fid,
                    isMutating: false,
                    visibility: method.visibility,
                    params: method.params,
                    returnType: method.returnType
                )
                pendingFuncBodies.append((
                    funcID: fid,
                    params: method.params,
                    body: method.body,
                    selfMode: .readOnly,
                    selfObjID: nil,
                    selfStructID: nil,
                    selfUnionID: uid,
                    comptimeInvParams: specializedInvocationParams[canonicalMethodName] ?? [:]
                ))
            }
        }
        pendingUnionDefs.removeAll()

        for (name, def) in objectASTDecls {
            let oid = module.objectIDByName[name]!
            if !module.objects[oid].fields.isEmpty || (def.fields.isEmpty && module.objects[oid].methods.count == def.methods.count && (def.initializer == nil || module.objects[oid].initFunc != nil)) {
                // Already populated in an earlier REPL turn
                if !module.objects[oid].fields.isEmpty || (!def.methods.isEmpty && !module.objects[oid].methods.isEmpty) {
                    continue
                }
            }
            let selfIRType: IRType = def.isSynchronized ? .syncObjectType(oid) : .objectType(oid)
            let mutSelfIRType: IRType = def.isSynchronized ? .syncObjectType(oid) : .ref(.objectType(oid))

            var fieldLayouts: [IRObjectFieldLayout] = []
            for (fIdx, f) in def.fields.enumerated() {
                var defaultFnID: IRFuncID? = nil
                if let defExpr = f.defaultValue {
                    objectFieldDefaults[oid, default: [:]][fIdx] = defExpr
                    let fid = allocateFunctionStub(
                        name: "\(name).__default_\(f.name)",
                        displayName: "\(name).\(f.name)",
                        params: [],
                        returnType: f.type,
                        returnIRType: module.lowerType(f.type),
                        effects: .none,
                        isPure: false
                    )
                    defaultFnID = fid
                    pendingGlobalInits.append((globalID: -1 - fid, name: "\(name).\(f.name)", type: f.type, expr: defExpr))
                }
                fieldLayouts.append(IRObjectFieldLayout(
                    name: f.name,
                    type: f.type,
                    irType: module.lowerType(f.type),
                    isMutable: f.isMutable,
                    visibility: f.visibility,
                    defaultFunc: defaultFnID
                ))
            }
            module.objects[oid] = IRObjectLayout(
                id: oid,
                name: name,
                isSynchronized: def.isSynchronized,
                isIsolated: def.isIsolated,
                fields: fieldLayouts,
                initFunc: module.objects[oid].initFunc,
                initVisibility: def.initializer?.visibility ?? .public,
                initParams: def.initializer?.params ?? [],
                deinitFunc: module.objects[oid].deinitFunc,
                methods: module.objects[oid].methods,
                needsDrop: def.isIsolated || module.objects[oid].needsDrop
            )

            if let initDef = def.initializer, module.objects[oid].initFunc == nil {
                let selfPassMode: IRParamPassMode = def.isSynchronized ? .byValue : .borrowMutable
                let selfParam = IRParam(name: "self", lilaType: .custom(name), irType: mutSelfIRType, passMode: selfPassMode)
                let otherParams = initDef.params.map {
                    IRParam(name: $0.name, lilaType: $0.type, irType: module.lowerType($0.type), isTake: $0.isTake, passMode: module.paramPassMode(for: $0))
                }
                let fid = allocateFunctionStub(
                    name: "\(name).__init",
                    displayName: "\(name).init",
                    params: [selfParam] + otherParams,
                    returnType: .void,
                    returnIRType: .void,
                    effects: initDef.annotations.effectiveEffects(default: .none),
                    isPure: initDef.annotations.isPure,
                    isSynchronizedMethod: def.isSynchronized
                )
                module.objects[oid].initFunc = fid
                pendingFuncBodies.append((
                    funcID: fid,
                    params: initDef.params,
                    body: initDef.body,
                    selfMode: .initializing,
                    selfObjID: oid,
                    selfStructID: nil,
                    selfUnionID: nil,
                    comptimeInvParams: [:]
                ))
            }

            if let deinitBody = def.deinitBody, module.objects[oid].deinitFunc == nil {
                let selfPassMode: IRParamPassMode = def.isSynchronized ? .byValue : .borrowMutable
                let selfParam = IRParam(name: "self", lilaType: .custom(name), irType: mutSelfIRType, passMode: selfPassMode)
                let fid = allocateFunctionStub(
                    name: "\(name).__deinit",
                    displayName: "\(name).deinit",
                    params: [selfParam],
                    returnType: .void,
                    returnIRType: .void,
                    effects: .all,
                    isPure: false,
                    isSynchronizedMethod: def.isSynchronized
                )
                module.objects[oid].deinitFunc = fid
                pendingFuncBodies.append((
                    funcID: fid,
                    params: [],
                    body: deinitBody,
                    selfMode: .deinitializing,
                    selfObjID: oid,
                    selfStructID: nil,
                    selfUnionID: nil,
                    comptimeInvParams: [:]
                ))
            }

            for method in def.methods where module.objects[oid].methods[method.name] == nil {
                let methodSelfType = method.isMutating ? mutSelfIRType : selfIRType
                let selfPassMode: IRParamPassMode = def.isSynchronized ? .byValue : (method.isMutating ? .borrowMutable : .borrowReadOnly)
                let selfParam = IRParam(name: "self", lilaType: .custom(name), irType: methodSelfType, passMode: selfPassMode)
                let otherParams = method.params.map {
                    IRParam(name: $0.name, lilaType: $0.type, irType: module.lowerType($0.type), isTake: $0.isTake, passMode: module.paramPassMode(for: $0))
                }
                let canonicalMethodName = "\(name).\(method.name)"
                let fid = allocateFunctionStub(
                    name: canonicalMethodName,
                    displayName: canonicalMethodName,
                    params: [selfParam] + otherParams,
                    returnType: method.returnType,
                    returnIRType: module.lowerType(method.returnType),
                    effects: method.annotations.effectiveEffects(default: .none),
                    isPure: method.annotations.isPure,
                    isSynchronizedMethod: def.isSynchronized
                )
                module.objects[oid].methods[method.name] = IRMethodEntry(
                    name: method.name,
                    funcID: fid,
                    isMutating: method.isMutating,
                    visibility: method.visibility,
                    params: method.params,
                    returnType: method.returnType
                )
                pendingFuncBodies.append((
                    funcID: fid,
                    params: method.params,
                    body: method.body,
                    selfMode: method.isMutating ? .mutating : .readOnly,
                    selfObjID: oid,
                    selfStructID: nil,
                    selfUnionID: nil,
                    comptimeInvParams: specializedInvocationParams[canonicalMethodName] ?? [:]
                ))
            }
        }
    }

    private func recomputeNeedsDrop() {
        var changed = true
        while changed {
            changed = false
            for i in 0..<module.structs.count {
                let s = module.structs[i]
                let needs = s.deinitFunc != nil || s.fields.contains { module.typeNeedsDrop($0.type) }
                if needs && !s.needsDrop {
                    module.structs[i].needsDrop = true
                    changed = true
                }
            }
            for i in 0..<module.objects.count {
                let o = module.objects[i]
                if o.isSynchronized { continue }
                let needs = o.isIsolated || o.deinitFunc != nil || o.fields.contains { module.typeNeedsDrop($0.type) }
                if needs && !o.needsDrop {
                    module.objects[i].needsDrop = true
                    changed = true
                }
            }
            for i in 0..<module.unions.count {
                let u = module.unions[i]
                let needs = u.variants.contains { v in v.fields.contains { module.typeNeedsDrop($0.type) } }
                if needs && !u.needsDrop {
                    module.unions[i].needsDrop = true
                    changed = true
                }
            }
        }
    }

    private func lowerAllPending() throws {
        while !pendingGlobalInits.isEmpty || !pendingFuncBodies.isEmpty {
            let globalsToLower = pendingGlobalInits
            pendingGlobalInits.removeAll()
            for g in globalsToLower {
                if g.globalID >= 0 {
                    let initName = "__global_init_\(g.name)"
                    let fid = allocateFunctionStub(
                        name: initName,
                        displayName: initName,
                        params: [],
                        returnType: g.type,
                        returnIRType: module.lowerType(g.type),
                        effects: .all,
                        isPure: false
                    )
                    module.globals[g.globalID].initFunc = fid
                    let builder = FunctionLowerer(
                        lowerer: self,
                        funcID: fid,
                        params: [],
                        returnType: g.type,
                        returnIRType: module.lowerType(g.type),
                        selfMode: nil,
                        selfObjID: nil,
                        selfStructID: nil,
                        captures: [],
                        comptimeInvParams: [:]
                    )
                    try builder.lowerExprReturnBody(g.expr)
                } else {
                    // Field default initializer function: fid encoded as (-1 - g.globalID)
                    let fid = -1 - g.globalID
                    let builder = FunctionLowerer(
                        lowerer: self,
                        funcID: fid,
                        params: [],
                        returnType: g.type,
                        returnIRType: module.lowerType(g.type),
                        selfMode: nil,
                        selfObjID: nil,
                        selfStructID: nil,
                        captures: [],
                        comptimeInvParams: [:]
                    )
                    try builder.lowerExprReturnBody(g.expr)
                }
            }

            let funcsToLower = pendingFuncBodies
            pendingFuncBodies.removeAll()
            for item in funcsToLower {
                let fnMeta = module.functions[item.funcID]
                let builder = FunctionLowerer(
                    lowerer: self,
                    funcID: item.funcID,
                    params: item.params,
                    returnType: fnMeta.returnType,
                    returnIRType: fnMeta.returnIRType,
                    selfMode: item.selfMode,
                    selfObjID: item.selfObjID,
                    selfStructID: item.selfStructID,
                    selfUnionID: item.selfUnionID,
                    captures: [],
                    comptimeInvParams: item.comptimeInvParams
                )
                try builder.lowerFunctionBody(item.body)
            }
        }
    }

    func allocateFunctionStub(
        name: String,
        displayName: String,
        params: [IRParam],
        returnType: LilaType,
        returnIRType: IRType,
        effects: LilaEffectSet,
        isPure: Bool,
        captureCount: Int = 0,
        isSynchronizedMethod: Bool = false,
        isComptimeOnly: Bool = false
    ) -> IRFuncID {
        let id = module.functions.count
        module.functions.append(IRFunction(
            id: id,
            name: name,
            displayName: displayName,
            params: params,
            returnType: returnType,
            returnIRType: returnIRType,
            effects: effects,
            isPure: isPure,
            captureCount: captureCount,
            isSynchronizedMethod: isSynchronizedMethod,
            isComptimeOnly: isComptimeOnly
        ))
        return id
    }

    private func inferExprType(_ expr: LilaExpr) -> LilaType {
        switch expr {
        case .intLiteral, .int64: return .int64
        case .int8: return .int8
        case .int16: return .int16
        case .int32: return .int32
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .floatLiteral, .float64: return .float64
        case .float32: return .float32
        case .string: return .string
        case .boolean: return .bool
        case .numericConvert(let target, _): return target
        case .allocPointer(let kind, let inner): return .pointer(kind, inferExprType(inner))
        case .convertPointer(let kind, let inner):
            let innerT = inferExprType(inner)
            return .pointer(kind, innerT.pointeeType ?? innerT)
        case .loweredClosure(_, let annotations, _, let params, let ret, _):
            return .function(
                params: params.map(\.type),
                returnType: ret,
                effects: annotations.effectiveEffects(default: .none),
                isPure: annotations.isPure
            )
        case .constructUnion(let typeName, _, _): return .custom(typeName)
        case .constructObjectDirect(let typeName, _): return .custom(typeName)
        case .call(let name, _):
            if module.structIDByName[name] != nil || module.objectIDByName[name] != nil {
                return .custom(name)
            }
            if let fid = module.funcIDByName[name] {
                return module.functions[fid].returnType
            }
            return .void
        case .matchExpr(_, let arms):
            for arm in arms {
                if let v = arm.valueExpr {
                    if case .compileError = v { continue }
                    if case .intrinsicCall(let n, _, _) = v, n == "__trap" { continue }
                    if case .call(let n, _) = v, n == LilaStdlibNames.assertPanic { continue }
                    let t = inferExprType(v)
                    if t != .void { return t }
                }
            }
            return .void
        default:
            return .void
        }
    }
}

// MARK: - Capture Analysis (Option 4A)

private struct CaptureKey: Hashable {
    let scopeDepth: Int
    let name: String
}

private struct CaptureDescriptor {
    let key: CaptureKey
    let irType: IRType
    let lilaType: LilaType
    let isMutable: Bool
}

private enum CaptureAnalyzer {
    /// Analyzes `stmts` (at `baseScopeDepth`) and returns:
    /// 1. `capturedInBody`: variables declared in outer scopes (or this function's params/locals) that are captured by nested functions.
    /// 2. `nestedCaptures`: for each nested `funcDecl` (keyed by AST statement path or name+index? Wait: use identity? No, structs are value types! Key by pre-order visit index!).
    static func analyze(
        params: [LilaParam],
        body: [LilaStmt],
        outerScopes: [[String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]]
    ) -> (capturedKeys: Set<CaptureKey>, capturesByNestedFuncIndex: [Int: [CaptureDescriptor]]) {
        var capturedKeys = Set<CaptureKey>()
        var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
        var nextNestedIndex = 0

        var scopeStack: [[String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]] = [[:]]
        var initialScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
        let paramDepth = scopeStack.count
        for p in params {
            initialScope[p.name] = (paramDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
        }
        scopeStack.append(initialScope)

        @discardableResult
        func walkStmts(
            _ stmts: [LilaStmt],
            scopes: inout [[String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]],
            enclosingFuncDepth: Int,
            selfFuncName: String? = nil
        ) -> Set<CaptureKey> {
            var freeVars = Set<CaptureKey>()

            func lookupVar(_ name: String) -> (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)? {
                for s in scopes.reversed() {
                    if let entry = s[name] { return entry }
                }
                return nil
            }

            func recordIdent(_ name: String) {
                if name == selfFuncName { return }
                if let entry = lookupVar(name), entry.depth < enclosingFuncDepth {
                    let k = CaptureKey(scopeDepth: entry.depth, name: name)
                    freeVars.insert(k)
                    capturedKeys.insert(k)
                }
            }

            func walkExpr(_ expr: LilaExpr) {
                switch expr {
                case .variable(let name):
                    recordIdent(name)
                case .take(let inner), .mutBorrow(let inner):
                    walkExpr(inner)
                case .numericConvert(_, let inner), .unary(_, let inner),
                     .allocPointer(_, let inner), .convertPointer(_, let inner),
                     .comptimeExpr(let inner), .compileError(let inner),
                     .invocation(let inner), .tryExpr(let inner, _):
                    walkExpr(inner)
                case .binary(_, let lhs, let rhs), .subscriptAccess(let lhs, let rhs), .rangeExpr(let lhs, let rhs, _):
                    walkExpr(lhs)
                    walkExpr(rhs)
                case .rangeSlice(let target, let start, let end, _):
                    walkExpr(target)
                    if let start { walkExpr(start) }
                    if let end { walkExpr(end) }
                case .call(let name, let args):
                    recordIdent(name)
                    for arg in args { walkExpr(arg.expr) }
                case .genericCall(_, _, let args):
                    for arg in args { walkExpr(arg.expr) }
                case .callValue(let callee, let args):
                    walkExpr(callee)
                    for arg in args { walkExpr(arg.expr) }
                case .memberAccess(let target, _):
                    walkExpr(target)
                case .methodCall(let target, _, let args):
                    walkExpr(target)
                    for arg in args { walkExpr(arg.expr) }
                case .constructUnion(_, _, let args):
                    for arg in args { walkExpr(arg.expr) }
                case .qualifiedVariant(_, _, _, let args):
                    if let args { for arg in args { walkExpr(arg.expr) } }
                case .arrayLiteral(let es), .unopenedArrayLiteral(let es),
                     .constructBuffer(let es, _), .intrinsicCall(_, _, let es),
                     .reflectCall(_, _, let es), .createInvocation(_, let es, _):
                    for e in es { walkExpr(e) }
                case .constructObjectDirect(_, let fields):
                    for f in fields { walkExpr(f.expr) }
                case .loweredClosure(_, _, let captures, _, _, _):
                    for cap in captures { walkExpr(cap.initExpr) }
                case .matchExpr(let subject, let arms):
                    walkExpr(subject)
                    for arm in arms {
                        let depth = scopes.count
                        var armScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                        func collectExprPatNames(_ pat: LilaPattern) {
                            switch pat {
                            case .binding(let n), .identifier(let n):
                                armScope[n] = (depth, .void, .any, false)
                            case .variant(_, _, let subs):
                                subs.forEach(collectExprPatNames)
                            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                                break
                            }
                        }
                        collectExprPatNames(arm.pattern)
                        scopes.append(armScope)
                        if let g = arm.guardExpr { walkExpr(g) }
                        freeVars.formUnion(walkStmts(arm.statements, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        if let v = arm.valueExpr { walkExpr(v) }
                        scopes.removeLast()
                    }
                default:
                    break
                }
            }

            for stmt in stmts {
                switch stmt {
                case .letDecl(_, let name, let type, let value):
                    walkExpr(value)
                    let depth = scopes.count - 1
                    scopes[depth][name] = (depth, type ?? .void, .any, false)
                case .varDecl(let name, let type, let value):
                    walkExpr(value)
                    let depth = scopes.count - 1
                    scopes[depth][name] = (depth, type ?? .void, .any, true)
                case .assignment(let name, let value):
                    recordIdent(name)
                    walkExpr(value)
                case .memberAssignment(let target, _, let value):
                    walkExpr(target)
                    walkExpr(value)
                case .expr(let e):
                    walkExpr(e)
                case .returnStmt(let e):
                    if let e { walkExpr(e) }
                case .ifElse(let cond, let thenB, let elseB):
                    walkExpr(cond)
                    scopes.append([:])
                    freeVars.formUnion(walkStmts(thenB, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                    if let elseB {
                        scopes.append([:])
                        freeVars.formUnion(walkStmts(elseB, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        scopes.removeLast()
                    }
                case .whileLoop(let cond, let body):
                    walkExpr(cond)
                    scopes.append([:])
                    freeVars.formUnion(walkStmts(body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                case .forLoop(let varName, let start, let end, let body),
                     .forRangeLoop(let varName, let start, let end, _, let body):
                    walkExpr(start)
                    walkExpr(end)
                    let depth = scopes.count
                    scopes.append([varName: (depth, .int64, .any, false)])
                    freeVars.formUnion(walkStmts(body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                case .matchStmt(let subject, let arms):
                    walkExpr(subject)
                    for arm in arms {
                        let depth = scopes.count
                        var armScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                        func collectPatternNames(_ pat: LilaPattern) {
                            switch pat {
                            case .binding(let n), .identifier(let n):
                                armScope[n] = (depth, .void, .any, false)
                            case .variant(_, _, let subs):
                                subs.forEach(collectPatternNames)
                            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                                break
                            }
                        }
                        collectPatternNames(arm.pattern)
                        scopes.append(armScope)
                        if let g = arm.guardExpr { walkExpr(g) }
                        freeVars.formUnion(walkStmts(arm.body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        scopes.removeLast()
                    }
                case .funcDecl(_, _, _, let fnName, _, let fnParams, let fnRet, let fnBody, _):
                    let myIdx = nextNestedIndex
                    nextNestedIndex += 1
                    let fnDepth = scopes.count
                    var pScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                    for p in fnParams {
                        pScope[p.name] = (fnDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
                    }
                    scopes.append(pScope)
                    let innerFree = walkStmts(fnBody, scopes: &scopes, enclosingFuncDepth: fnDepth, selfFuncName: fnName)
                    scopes.removeLast()
                    let sortedFree = innerFree.sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
                    capturesByNestedFuncIndex[myIdx] = sortedFree.compactMap { key in
                        guard let info = lookupVar(key.name) else { return nil }
                        return CaptureDescriptor(key: key, irType: info.irType, lilaType: info.type, isMutable: info.isMutable)
                    }
                    for k in innerFree where k.scopeDepth < enclosingFuncDepth {
                        freeVars.insert(k)
                        capturedKeys.insert(k)
                    }
                    let outerDepth = scopes.count - 1
                    scopes[outerDepth][fnName] = (outerDepth, .function(params: fnParams.map(\.type), returnType: fnRet), .function, false)
                default:
                    break
                }
            }
            return freeVars
        }

        _ = walkStmts(body, scopes: &scopeStack, enclosingFuncDepth: paramDepth)
        return (capturedKeys, capturesByNestedFuncIndex)
    }
}

// MARK: - Single Function Lowerer

private final class FunctionLowerer {
    private unowned let lowerer: LilaIRLowerer
    private let funcID: IRFuncID
    private let params: [LilaParam]
    private let returnType: LilaType
    private let returnIRType: IRType
    private let selfMode: LilaSelfMode?
    private let selfObjID: IRTypeID?
    private let selfStructID: IRTypeID?
    private let selfUnionID: IRTypeID?
    private let captures: [CaptureDescriptor]
    private let comptimeInvParams: [String: InvocationDescriptor]
    private let selfClosureName: String?

    private var blocks: [IRBasicBlock] = []
    private var currentBlockID: IRBlockID = 0
    private var locals: [IRLocal] = []
    private var paramRegs: [IRReg] = []
    private var selfReg: IRReg? = nil
    private var captureRegByKey: [CaptureKey: IRReg] = [:]

    // Scope & Cleanup tracking
    private struct VarSlot {
        let name: String
        let lilaType: LilaType
        let irType: IRType
        let reg: IRReg
        let moveFlagReg: IRReg?
        let isMutable: Bool
        let isCaptured: Bool
        let needsDrop: Bool
        let scopeDepth: Int
    }

    private struct ScopeFrame {
        var vars: [VarSlot] = []
        var nestedFuncs: [String: (reg: IRReg, funcID: IRFuncID)] = [:]
    }

    private struct LoopContext {
        let scopeDepthAtEntry: Int
        let continueBlock: IRBlockID
        let breakBlock: IRBlockID
    }

    private var scopeStack: [ScopeFrame] = []
    private var loopStack: [LoopContext] = []
    private var stmtTempStack: [[(reg: IRReg, needsDrop: Bool)]] = []
    private var activePartialTemps: [(reg: IRReg, needsDrop: Bool)] = []
    private var heldMonitors: [IRReg] = []
    private var capturedKeys: Set<CaptureKey> = []
    private var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
    private var nextNestedFuncIndex: Int = 0
    private var nextScopeDepth: Int = 1

    // Register allocator
    func allocReg(name: String = "", type: IRType, needsDrop: Bool = false, isMoveFlag: Bool = false) -> IRReg {
        let r = locals.count
        locals.append(IRLocal(reg: r, name: name, type: type, needsDrop: needsDrop, isMoveFlag: isMoveFlag))
        return r
    }

    @discardableResult
    func newBlock(label: String) -> IRBlockID {
        let id = blocks.count
        blocks.append(IRBasicBlock(id: id, label: label))
        return id
    }

    func switchToBlock(_ id: IRBlockID) {
        currentBlockID = id
    }

    func emit(_ inst: IRInst) {
        blocks[currentBlockID].instructions.append(inst)
    }

    func terminate(_ term: IRTerminator) {
        blocks[currentBlockID].terminator = term
    }

    var isCurrentBlockTerminated: Bool {
        if case .unreachable = blocks[currentBlockID].terminator {
            return false
        }
        return true
    }

    init(
        lowerer: LilaIRLowerer,
        funcID: IRFuncID,
        params: [LilaParam],
        returnType: LilaType,
        returnIRType: IRType,
        selfMode: LilaSelfMode?,
        selfObjID: IRTypeID?,
        selfStructID: IRTypeID?,
        selfUnionID: IRTypeID? = nil,
        captures: [CaptureDescriptor],
        comptimeInvParams: [String: InvocationDescriptor],
        selfClosureName: String? = nil
    ) {
        self.lowerer = lowerer
        self.funcID = funcID
        self.params = params
        self.returnType = returnType
        self.returnIRType = returnIRType
        self.selfMode = selfMode
        self.selfObjID = selfObjID
        self.selfStructID = selfStructID
        self.selfUnionID = selfUnionID
        self.captures = captures
        self.comptimeInvParams = comptimeInvParams
        self.selfClosureName = selfClosureName
        _ = newBlock(label: "entry")
    }

    // MARK: - Body Lowering Entry Points

    func lowerFunctionBody(_ body: [LilaStmt]) throws {
        setupPrologue(body: body)
        try lowerStatements(body)
        if !isCurrentBlockTerminated {
            emitCleanupAllScopes(excludingReg: nil)
            if returnType == .void {
                let v = allocReg(type: .void)
                emit(.loadConst(dst: v, value: .void))
                terminate(.returnValue(v))
            } else {
                terminate(.returnValue(nil))
            }
        }
        finish(terminator: nil)
    }

    func lowerExprReturnBody(_ expr: LilaExpr) throws {
        setupPrologue(body: [])
        pushTempFrame()
        let (valReg, _) = try lowerExpr(expr)
        flushCurrentTempFrame(excludingReg: valReg)
        emitCleanupAllScopes(excludingReg: valReg)
        terminate(.returnValue(valReg))
        finish(terminator: nil)
    }

    func lowerInteractiveBody(_ stmts: [LilaStmt]) throws -> IRReg? {
        setupPrologue(body: stmts)
        var lastExprReg: IRReg? = nil
        for (idx, stmt) in stmts.enumerated() {
            let isLast = (idx == stmts.count - 1)
            if isLast, case .expr(let expr) = stmt {
                pushTempFrame()
                let (valReg, _) = try lowerExpr(expr)
                flushCurrentTempFrame(excludingReg: valReg)
                lastExprReg = valReg
            } else {
                try lowerStatement(stmt)
                if isCurrentBlockTerminated { break }
            }
        }
        if !isCurrentBlockTerminated {
            emitCleanupAllScopes(excludingReg: lastExprReg)
            if let lastExprReg {
                terminate(.returnValue(lastExprReg))
            } else {
                let v = allocReg(type: .void)
                emit(.loadConst(dst: v, value: .void))
                terminate(.returnValue(v))
            }
        }
        finish(terminator: nil)
        return lastExprReg
    }

    func finish(terminator: IRTerminator?) {
        if let terminator, !isCurrentBlockTerminated {
            terminate(terminator)
        }
        lowerer.module.functions[funcID].paramRegs = (selfReg.map { [$0] } ?? []) + paramRegs
        lowerer.module.functions[funcID].locals = locals
        lowerer.module.functions[funcID].blocks = blocks
    }

    private func setupPrologue(body: [LilaStmt]) {
        // Analyze captures
        let analysis = CaptureAnalyzer.analyze(params: params, body: body, outerScopes: [])
        self.capturedKeys = analysis.capturedKeys
        self.capturesByNestedFuncIndex = analysis.capturesByNestedFuncIndex

        let paramScopeDepth = nextScopeDepth
        nextScopeDepth += 1
        var paramScope = ScopeFrame()

        // Reserve self param register if method/init/deinit
        if let selfObjID {
            let objLayout = lowerer.module.objects[selfObjID]
            let sType: IRType
            if objLayout.isSynchronized {
                sType = .syncObjectType(selfObjID)
            } else if selfMode == .mutating || selfMode == .initializing || selfMode == .deinitializing {
                sType = .ref(.objectType(selfObjID))
            } else {
                sType = .objectType(selfObjID)
            }
            selfReg = allocReg(name: "self", type: sType)
        } else if let selfStructID {
            selfReg = allocReg(name: "self", type: .ref(.structType(selfStructID)))
        } else if let selfUnionID {
            selfReg = allocReg(name: "self", type: .unionType(selfUnionID))
        }

        // Load capture cells into registers at function prologue
        var loadedCapRegs: [IRReg] = []
        for (idx, cap) in captures.enumerated() {
            let cReg = allocReg(name: "cap_\(cap.key.name)", type: .captureCell(cap.irType))
            emit(.loadCapture(dst: cReg, index: idx))
            loadedCapRegs.append(cReg)
            captureRegByKey[cap.key] = cReg
            paramScope.vars.append(VarSlot(
                name: cap.key.name,
                lilaType: cap.lilaType,
                irType: cap.irType,
                reg: cReg,
                moveFlagReg: nil,
                isMutable: cap.isMutable,
                isCaptured: true,
                needsDrop: false,
                scopeDepth: paramScopeDepth
            ))
        }
        if let selfClosureName {
            let selfFnReg = allocReg(name: selfClosureName, type: .function)
            emit(.makeClosure(dst: selfFnReg, funcID: funcID, captures: loadedCapRegs))
            paramScope.nestedFuncs[selfClosureName] = (reg: selfFnReg, funcID: funcID)
        }

        // Parameter registers
        for p in params {
            let irT = lowerer.module.lowerType(p.type)
            let pReg = allocReg(name: p.name, type: irT)
            paramRegs.append(pReg)

            // If this param is captured by a nested function, box it into a capture cell
            let capKey = CaptureKey(scopeDepth: 1, name: p.name)
            let isCap = capturedKeys.contains(capKey)
            let storageReg: IRReg
            if isCap {
                let cellReg = allocReg(name: "\(p.name)_cell", type: .captureCell(irT))
                emit(.allocCell(dst: cellReg, initial: pReg))
                storageReg = cellReg
            } else {
                storageReg = pReg
            }

            let passMode = lowerer.module.paramPassMode(for: p)
            let needsDrop = !isCap && passMode.calleeOwnsParameter && lowerer.module.typeNeedsDrop(p.type)
            let flagReg: IRReg?
            if needsDrop {
                let f = allocReg(name: "\(p.name)_moved", type: .bool, isMoveFlag: true)
                emit(.initMoveFlag(flag: f, isMoved: false))
                flagReg = f
            } else {
                flagReg = nil
            }
            paramScope.vars.append(VarSlot(
                name: p.name,
                lilaType: p.type,
                irType: irT,
                reg: storageReg,
                moveFlagReg: flagReg,
                isMutable: p.isMutable,
                isCaptured: isCap,
                needsDrop: needsDrop,
                scopeDepth: paramScopeDepth
            ))
        }

        // Inject comptime invocation descriptors if any
        for (pName, desc) in comptimeInvParams {
            if let idx = paramScope.vars.firstIndex(where: { $0.name == pName }) {
                let infoReg = allocReg(name: pName, type: .invocationInfo)
                emit(.loadConst(dst: infoReg, value: .invocationInfo(desc)))
                paramScope.vars[idx] = VarSlot(
                    name: pName,
                    lilaType: paramScope.vars[idx].lilaType,
                    irType: .invocationInfo,
                    reg: infoReg,
                    moveFlagReg: nil,
                    isMutable: false,
                    isCaptured: false,
                    needsDrop: false,
                    scopeDepth: paramScopeDepth
                )
            } else {
                let infoReg = allocReg(name: pName, type: .invocationInfo)
                emit(.loadConst(dst: infoReg, value: .invocationInfo(desc)))
                paramScope.vars.append(VarSlot(
                    name: pName,
                    lilaType: .void,
                    irType: .invocationInfo,
                    reg: infoReg,
                    moveFlagReg: nil,
                    isMutable: false,
                    isCaptured: false,
                    needsDrop: false,
                    scopeDepth: paramScopeDepth
                ))
            }
        }

        scopeStack.append(paramScope)
    }

    // MARK: - Scope & Temp Helpers

    private func pushScope() {
        nextScopeDepth += 1
        scopeStack.append(ScopeFrame())
    }

    private func popScope(emitCleanup: Bool) {
        let frame = scopeStack.removeLast()
        if emitCleanup {
            emitScopeCleanup(frame, excludingReg: nil)
        }
    }

    private func emitScopeCleanup(_ frame: ScopeFrame, excludingReg: IRReg?) {
        for v in frame.vars.reversed() {
            if v.isCaptured || !v.needsDrop { continue }
            if let excl = excludingReg, v.reg == excl { continue }
            if let flag = v.moveFlagReg {
                emit(.dropIfLive(src: v.reg, flag: flag))
            } else {
                emit(.dropValue(src: v.reg))
            }
        }
    }

    private func emitCleanupAllScopes(excludingReg: IRReg?, downToScopeCount: Int = 0) {
        for frame in scopeStack[downToScopeCount...].reversed() {
            emitScopeCleanup(frame, excludingReg: excludingReg)
        }
    }

    private func pushTempFrame() {
        stmtTempStack.append([])
    }

    private func recordTemp(_ reg: IRReg, needsDrop: Bool) {
        guard needsDrop, !stmtTempStack.isEmpty else { return }
        stmtTempStack[stmtTempStack.count - 1].append((reg: reg, needsDrop: true))
    }

    private func flushCurrentTempFrame(excludingReg: IRReg? = nil) {
        guard let temps = stmtTempStack.popLast() else { return }
        for item in temps.reversed() where item.needsDrop {
            if let excl = excludingReg, item.reg == excl { continue }
            emit(.dropValue(src: item.reg))
        }
    }

    private func pushPartialTemp(_ reg: IRReg, needsDrop: Bool) {
        guard needsDrop else { return }
        activePartialTemps.append((reg: reg, needsDrop: true))
        emit(.pushDropGuard(reg: reg))
    }

    private func popPartialTemps(downTo savedCount: Int) {
        let count = activePartialTemps.count - savedCount
        guard count > 0 else { return }
        activePartialTemps.removeLast(count)
        emit(.popDropGuard(count: count))
    }

    private func emitUnwindCleanup(excludingReg: IRReg? = nil) {
        for item in activePartialTemps.reversed() where item.needsDrop {
            if let excl = excludingReg, item.reg == excl { continue }
            emit(.dropValue(src: item.reg))
        }
        for frame in stmtTempStack.reversed() {
            for item in frame.reversed() where item.needsDrop {
                if let excl = excludingReg, item.reg == excl { continue }
                emit(.dropValue(src: item.reg))
            }
        }
        emitCleanupAllScopes(excludingReg: excludingReg)
        for mon in heldMonitors.reversed() {
            emit(.unlockMonitor(syncObj: mon))
        }
    }

    private func lookupVar(_ name: String) -> VarSlot? {
        for frame in scopeStack.reversed() {
            if let v = frame.vars.last(where: { $0.name == name }) {
                return v
            }
        }
        return nil
    }

    private func lookupNestedFunc(_ name: String) -> (reg: IRReg, funcID: IRFuncID)? {
        for frame in scopeStack.reversed() {
            if let fn = frame.nestedFuncs[name] {
                return fn
            }
        }
        return nil
    }

    // MARK: - Statements

    private func lowerStatements(_ stmts: [LilaStmt]) throws {
        // Pre-declare nested functions in this block? No, declare at their statement site
        // (matching interpreter, EXCEPT forward calls inside same block? Wait: in interpreter, nested functions are defined when executed in order, unless hoisted).
        for stmt in stmts {
            if isCurrentBlockTerminated { break }
            try lowerStatement(stmt)
        }
    }

    private func lowerStatement(_ stmt: LilaStmt) throws {
        switch stmt {
        case .letDecl(_, let name, let type, let valueExpr):
            pushTempFrame()
            let valReg: IRReg
            let valIRType: IRType
            if let type, case .pointer(.local(let isMut), let pointeeType) = type {
                if case .mutBorrow(let inner) = valueExpr {
                    if !pointeeType.isPointer && isPointerTypedExpr(inner) {
                        let (rawReg, rawType) = try lowerExpr(inner)
                        var baseReg = rawReg
                        var baseType = rawType
                        if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                            let deref = allocReg(type: innerIR)
                            emit(.derefPointer(dst: deref, ptr: rawReg))
                            baseReg = deref
                            baseType = innerIR
                        }
                        let innerPointee: IRType
                        if case .pointer(_, let pt) = baseType {
                            innerPointee = pt
                        } else {
                            innerPointee = baseType
                        }
                        let ptrIR: IRType = .pointer(.local(isMutable: isMut), innerPointee)
                        let convReg = allocReg(type: ptrIR)
                        emit(.convertPointer(dst: convReg, kind: .local(isMutable: isMut), src: baseReg))
                        valReg = convReg
                        valIRType = ptrIR
                    } else if Self.isAddressableExpr(inner) {
                        let (refReg, targetIR, _) = try resolveMutableRefTyped(inner, allowShallowPointerDeref: !pointeeType.isPointer)
                        let ptrIR: IRType = .pointer(.local(isMutable: isMut), targetIR)
                        let ptrReg = allocReg(type: ptrIR)
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                        valReg = ptrReg
                        valIRType = ptrIR
                    } else {
                        let (rawReg, rawType) = try lowerExpr(inner)
                        let refReg = allocReg(type: .ref(rawType))
                        emit(.refLocal(dst: refReg, target: rawReg))
                        let ptrIR: IRType = .pointer(.local(isMutable: isMut), rawType)
                        let ptrReg = allocReg(type: ptrIR)
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                        valReg = ptrReg
                        valIRType = ptrIR
                    }
                } else if pointeeType.isPointer && isPointerTypedExpr(valueExpr) {
                    if Self.isAddressableExpr(valueExpr) {
                        if case .pointer(_, let inner) = exprLilaType(valueExpr), inner.isPointer {
                            let (rawReg, rawType) = try lowerExpr(valueExpr)
                            let innerIR: IRType
                            if case .pointer(_, let pt) = rawType { innerIR = pt } else { innerIR = rawType }
                            let ptrIR: IRType = .pointer(.local(isMutable: isMut), innerIR)
                            let convReg = allocReg(type: ptrIR)
                            emit(.convertPointer(dst: convReg, kind: .local(isMutable: isMut), src: rawReg))
                            valReg = convReg
                            valIRType = ptrIR
                        } else {
                            let (refReg, targetIR, _) = try resolveMutableRefTyped(valueExpr, allowShallowPointerDeref: false)
                            let ptrIR: IRType = .pointer(.local(isMutable: isMut), targetIR)
                            let ptrReg = allocReg(type: ptrIR)
                            emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                            valReg = ptrReg
                            valIRType = ptrIR
                        }
                    } else {
                        let (rawReg, rawType) = try lowerExpr(valueExpr)
                        if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                            let ptrIR: IRType = .pointer(.local(isMutable: isMut), innerIR)
                            let convReg = allocReg(type: ptrIR)
                            emit(.convertPointer(dst: convReg, kind: .local(isMutable: isMut), src: rawReg))
                            valReg = convReg
                            valIRType = ptrIR
                        } else {
                            let refReg = allocReg(type: .ref(rawType))
                            emit(.refLocal(dst: refReg, target: rawReg))
                            let ptrIR: IRType = .pointer(.local(isMutable: isMut), rawType)
                            let ptrReg = allocReg(type: ptrIR)
                            emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                            valReg = ptrReg
                            valIRType = ptrIR
                        }
                    }
                } else if !isPointerTypedExpr(valueExpr) {
                    if Self.isAddressableExpr(valueExpr) {
                        let (refReg, targetIR, _) = try resolveMutableRefTyped(valueExpr)
                        let ptrIR: IRType = .pointer(.local(isMutable: isMut), targetIR)
                        let ptrReg = allocReg(type: ptrIR)
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                        valReg = ptrReg
                        valIRType = ptrIR
                    } else {
                        let (rawReg, rawType) = try lowerExpr(valueExpr)
                        if needsDropForIRType(rawType) {
                            recordTemp(rawReg, needsDrop: true)
                        }
                        let refReg = allocReg(type: .ref(rawType))
                        emit(.refLocal(dst: refReg, target: rawReg))
                        let ptrIR: IRType = .pointer(.local(isMutable: isMut), rawType)
                        let ptrReg = allocReg(type: ptrIR)
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: .local(isMutable: isMut), ref: refReg))
                        valReg = ptrReg
                        valIRType = ptrIR
                    }
                } else {
                    (valReg, valIRType) = try lowerExpr(valueExpr)
                }
            } else {
                (valReg, valIRType) = try lowerExpr(valueExpr)
            }
            flushCurrentTempFrame(excludingReg: valReg)
            let resolvedType = type ?? inferLilaType(from: valIRType)
            let irType = (valIRType != .any) ? valIRType : lowerer.module.lowerType(resolvedType)
            let depth = scopeStack.count
            let isCap = capturedKeys.contains(CaptureKey(scopeDepth: depth, name: name))
            let needsDrop = !isCap && lowerer.module.typeNeedsDrop(resolvedType)
            let storageReg: IRReg
            let flagReg: IRReg?
            if isCap {
                let cell = allocReg(name: "\(name)_cell", type: .captureCell(irType))
                emit(.allocCell(dst: cell, initial: valReg))
                storageReg = cell
                flagReg = nil
            } else {
                let slot = allocReg(name: name, type: irType, needsDrop: needsDrop)
                emit(.copy(dst: slot, src: valReg))
                storageReg = slot
                if needsDrop {
                    let f = allocReg(name: "\(name)_moved", type: .bool, isMoveFlag: true)
                    emit(.initMoveFlag(flag: f, isMoved: false))
                    flagReg = f
                } else {
                    flagReg = nil
                }
            }
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: name,
                lilaType: resolvedType,
                irType: irType,
                reg: storageReg,
                moveFlagReg: flagReg,
                isMutable: false,
                isCaptured: isCap,
                needsDrop: needsDrop,
                scopeDepth: depth
            ))

        case .varDecl(let name, let type, let valueExpr):
            pushTempFrame()
            let (valReg, valIRType) = try lowerExpr(valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            let resolvedType = type ?? inferLilaType(from: valIRType)
            let irType = (valIRType != .any) ? valIRType : lowerer.module.lowerType(resolvedType)
            let depth = scopeStack.count
            let isCap = capturedKeys.contains(CaptureKey(scopeDepth: depth, name: name))
            let needsDrop = !isCap && lowerer.module.typeNeedsDrop(resolvedType)
            let storageReg: IRReg
            let flagReg: IRReg?
            if isCap {
                let cell = allocReg(name: "\(name)_cell", type: .captureCell(irType))
                emit(.allocCell(dst: cell, initial: valReg))
                storageReg = cell
                flagReg = nil
            } else {
                let slot = allocReg(name: name, type: irType, needsDrop: needsDrop)
                emit(.copy(dst: slot, src: valReg))
                storageReg = slot
                if needsDrop {
                    let f = allocReg(name: "\(name)_moved", type: .bool, isMoveFlag: true)
                    emit(.initMoveFlag(flag: f, isMoved: false))
                    flagReg = f
                } else {
                    flagReg = nil
                }
            }
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: name,
                lilaType: resolvedType,
                irType: irType,
                reg: storageReg,
                moveFlagReg: flagReg,
                isMutable: true,
                isCaptured: isCap,
                needsDrop: needsDrop,
                scopeDepth: depth
            ))

        case .assignment(let name, let valueExpr):
            pushTempFrame()
            let (valReg, _) = try lowerExpr(valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            if let v = lookupVar(name) {
                if v.isCaptured {
                    emit(.storeCell(cell: v.reg, src: valReg, dropOld: lowerer.module.typeNeedsDrop(v.lilaType)))
                } else if v.needsDrop {
                    let oldReg = allocReg(type: v.irType)
                    emit(.copy(dst: oldReg, src: v.reg))
                    if let flag = v.moveFlagReg {
                        emit(.dropIfLive(src: oldReg, flag: flag))
                        emit(.copy(dst: v.reg, src: valReg))
                        emit(.markLive(flag: flag))
                    } else {
                        emit(.dropValue(src: oldReg))
                        emit(.copy(dst: v.reg, src: valReg))
                    }
                } else {
                    emit(.copy(dst: v.reg, src: valReg))
                }
            } else if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                if lowerer.module.typeNeedsDrop(g.type) {
                    let oldReg = allocReg(type: g.irType)
                    emit(.loadGlobal(dst: oldReg, globalID: gid))
                    emit(.dropValue(src: oldReg))
                }
                emit(.storeGlobal(globalID: gid, src: valReg))
            } else {
                throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)' in assignment")
            }

        case .memberAssignment(let target, let member, let valueExpr):
            pushTempFrame()
            let (valReg, _) = try lowerExpr(valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            let (fieldRef, fieldLilaType) = try resolveMemberRef(target: target, member: member)
            let dropOld = fieldLilaType.map { lowerer.module.typeNeedsDrop($0) } ?? true
            emit(.storeRef(ref: fieldRef, src: valReg, dropOld: dropOld))

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            pushTempFrame()
            let (condReg, _) = try lowerExpr(condExpr)
            flushCurrentTempFrame()

            let thenBlock = newBlock(label: "if_then")
            let elseBlock = elseBranch != nil ? newBlock(label: "if_else") : nil
            let mergeBlock = newBlock(label: "if_end")

            terminate(.branch(cond: condReg, thenBlock: thenBlock, elseBlock: elseBlock ?? mergeBlock))

            switchToBlock(thenBlock)
            pushScope()
            try lowerStatements(thenBranch)
            let thenTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !thenTerminated)
            if !thenTerminated {
                terminate(.jump(mergeBlock))
            }

            var elseTerminated = false
            if let elseBranch, let elseBlock {
                switchToBlock(elseBlock)
                pushScope()
                try lowerStatements(elseBranch)
                elseTerminated = isCurrentBlockTerminated
                popScope(emitCleanup: !elseTerminated)
                if !elseTerminated {
                    terminate(.jump(mergeBlock))
                }
            }

            if thenTerminated && (elseBranch != nil && elseTerminated) {
                // Both branches exited; mergeBlock stays unreachable
                switchToBlock(mergeBlock)
                terminate(.unreachable)
            } else {
                switchToBlock(mergeBlock)
            }

        case .whileLoop(let condExpr, let body):
            let condBlock = newBlock(label: "while_cond")
            let bodyBlock = newBlock(label: "while_body")
            let exitBlock = newBlock(label: "while_end")

            terminate(.jump(condBlock))

            switchToBlock(condBlock)
            pushTempFrame()
            let (condReg, _) = try lowerExpr(condExpr)
            flushCurrentTempFrame()
            terminate(.branch(cond: condReg, thenBlock: bodyBlock, elseBlock: exitBlock))

            switchToBlock(bodyBlock)
            let entryDepth = scopeStack.count
            loopStack.append(LoopContext(scopeDepthAtEntry: entryDepth, continueBlock: condBlock, breakBlock: exitBlock))
            pushScope()
            try lowerStatements(body)
            let bodyTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !bodyTerminated)
            loopStack.removeLast()
            if !bodyTerminated {
                terminate(.jump(condBlock))
            }

            switchToBlock(exitBlock)

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            pushTempFrame()
            let (startReg, startIRType) = try lowerExpr(startExpr)
            let (endReg, _) = try lowerExpr(endExpr)
            flushCurrentTempFrame()

            let curReg = allocReg(name: "\(varName)_cur", type: startIRType)
            emit(.copy(dst: curReg, src: startReg))
            let boundReg = allocReg(name: "\(varName)_end", type: startIRType)
            emit(.copy(dst: boundReg, src: endReg))

            let checkBlock = newBlock(label: "for_check")
            let bodyBlock = newBlock(label: "for_body")
            let stepBlock = newBlock(label: "for_step")
            let exitBlock = newBlock(label: "for_end")

            let condInitReg = allocReg(type: .bool)
            emit(.binary(dst: condInitReg, op: .lessThanOrEqual, lhs: curReg, rhs: boundReg))
            terminate(.branch(cond: condInitReg, thenBlock: checkBlock, elseBlock: exitBlock))

            switchToBlock(checkBlock)
            let entryDepth = scopeStack.count
            loopStack.append(LoopContext(scopeDepthAtEntry: entryDepth, continueBlock: stepBlock, breakBlock: exitBlock))
            pushScope()
            let varLilaType = inferLilaType(from: startIRType)
            let depth = scopeStack.count
            let isCap = capturedKeys.contains(CaptureKey(scopeDepth: depth, name: varName))
            let loopVarReg: IRReg
            if isCap {
                let cell = allocReg(name: "\(varName)_cell", type: .captureCell(startIRType))
                emit(.allocCell(dst: cell, initial: curReg))
                loopVarReg = cell
            } else {
                let slot = allocReg(name: varName, type: startIRType)
                emit(.copy(dst: slot, src: curReg))
                loopVarReg = slot
            }
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: varName,
                lilaType: varLilaType,
                irType: startIRType,
                reg: loopVarReg,
                moveFlagReg: nil,
                isMutable: false,
                isCaptured: isCap,
                needsDrop: false,
                scopeDepth: depth
            ))
            terminate(.jump(bodyBlock))

            switchToBlock(bodyBlock)
            try lowerStatements(body)
            let bodyTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !bodyTerminated)
            loopStack.removeLast()
            if !bodyTerminated {
                terminate(.jump(stepBlock))
            }

            switchToBlock(stepBlock)
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: curReg, rhs: boundReg))
            let incBlock = newBlock(label: "for_inc")
            terminate(.branch(cond: eqReg, thenBlock: exitBlock, elseBlock: incBlock))

            switchToBlock(incBlock)
            let oneReg = allocReg(type: startIRType)
            emit(.loadConst(dst: oneReg, value: typedOneConstant(for: startIRType)))
            let nextVal = allocReg(type: startIRType)
            emit(.binary(dst: nextVal, op: .add, lhs: curReg, rhs: oneReg))
            emit(.copy(dst: curReg, src: nextVal))
            terminate(.jump(checkBlock))

            switchToBlock(exitBlock)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            pushTempFrame()
            let (startReg, startIRType) = try lowerExpr(startExpr)
            let (endReg, _) = try lowerExpr(endExpr)
            flushCurrentTempFrame()

            let curReg = allocReg(name: "\(varName)_cur", type: startIRType)
            emit(.copy(dst: curReg, src: startReg))
            let boundReg = allocReg(name: "\(varName)_end", type: startIRType)
            emit(.copy(dst: boundReg, src: endReg))

            let checkBlock = newBlock(label: "for_rng_check")
            let bodyBlock = newBlock(label: "for_rng_body")
            let stepBlock = newBlock(label: "for_rng_step")
            let exitBlock = newBlock(label: "for_rng_end")

            let cmpOp: LilaBinaryOp = isInclusive ? .lessThanOrEqual : .lessThan
            let condInitReg = allocReg(type: .bool)
            emit(.binary(dst: condInitReg, op: cmpOp, lhs: curReg, rhs: boundReg))
            terminate(.branch(cond: condInitReg, thenBlock: checkBlock, elseBlock: exitBlock))

            switchToBlock(checkBlock)
            let entryDepth = scopeStack.count
            loopStack.append(LoopContext(scopeDepthAtEntry: entryDepth, continueBlock: stepBlock, breakBlock: exitBlock))
            pushScope()
            let varLilaType = inferLilaType(from: startIRType)
            let depth = scopeStack.count
            let isCap = capturedKeys.contains(CaptureKey(scopeDepth: depth, name: varName))
            let loopVarReg: IRReg
            if isCap {
                let cell = allocReg(name: "\(varName)_cell", type: .captureCell(startIRType))
                emit(.allocCell(dst: cell, initial: curReg))
                loopVarReg = cell
            } else {
                let slot = allocReg(name: varName, type: startIRType)
                emit(.copy(dst: slot, src: curReg))
                loopVarReg = slot
            }
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: varName,
                lilaType: varLilaType,
                irType: startIRType,
                reg: loopVarReg,
                moveFlagReg: nil,
                isMutable: false,
                isCaptured: isCap,
                needsDrop: false,
                scopeDepth: depth
            ))
            terminate(.jump(bodyBlock))

            switchToBlock(bodyBlock)
            try lowerStatements(body)
            let bodyTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !bodyTerminated)
            loopStack.removeLast()
            if !bodyTerminated {
                terminate(.jump(stepBlock))
            }

            switchToBlock(stepBlock)
            if isInclusive {
                let eqReg = allocReg(type: .bool)
                emit(.binary(dst: eqReg, op: .equal, lhs: curReg, rhs: boundReg))
                let incBlock = newBlock(label: "for_rng_inc")
                terminate(.branch(cond: eqReg, thenBlock: exitBlock, elseBlock: incBlock))
                switchToBlock(incBlock)
                let oneReg = allocReg(type: startIRType)
                emit(.loadConst(dst: oneReg, value: typedOneConstant(for: startIRType)))
                let nextVal = allocReg(type: startIRType)
                emit(.binary(dst: nextVal, op: .add, lhs: curReg, rhs: oneReg))
                emit(.copy(dst: curReg, src: nextVal))
                terminate(.jump(checkBlock))
            } else {
                let oneReg = allocReg(type: startIRType)
                emit(.loadConst(dst: oneReg, value: typedOneConstant(for: startIRType)))
                let nextVal = allocReg(type: startIRType)
                emit(.binary(dst: nextVal, op: .add, lhs: curReg, rhs: oneReg))
                emit(.copy(dst: curReg, src: nextVal))
                let condStepReg = allocReg(type: .bool)
                emit(.binary(dst: condStepReg, op: .lessThan, lhs: curReg, rhs: boundReg))
                terminate(.branch(cond: condStepReg, thenBlock: checkBlock, elseBlock: exitBlock))
            }

            switchToBlock(exitBlock)

        case .breakStmt:
            guard let loop = loopStack.last else {
                throw LilaIRLowererError.unsupportedConstruct("break outside loop")
            }
            emitCleanupAllScopes(excludingReg: nil, downToScopeCount: loop.scopeDepthAtEntry)
            terminate(.jump(loop.breakBlock))

        case .continueStmt:
            guard let loop = loopStack.last else {
                throw LilaIRLowererError.unsupportedConstruct("continue outside loop")
            }
            emitCleanupAllScopes(excludingReg: nil, downToScopeCount: loop.scopeDepthAtEntry)
            terminate(.jump(loop.continueBlock))

        case .returnStmt(let expr):
            if let expr {
                pushTempFrame()
                let (retReg, _) = try lowerExpr(expr)
                flushCurrentTempFrame(excludingReg: retReg)
                emitCleanupAllScopes(excludingReg: retReg)
                for mon in heldMonitors.reversed() {
                    emit(.unlockMonitor(syncObj: mon))
                }
                terminate(.returnValue(retReg))
            } else {
                emitCleanupAllScopes(excludingReg: nil)
                for mon in heldMonitors.reversed() {
                    emit(.unlockMonitor(syncObj: mon))
                }
                let v = allocReg(type: .void)
                emit(.loadConst(dst: v, value: .void))
                terminate(.returnValue(v))
            }

        case .matchStmt(let subjectExpr, let arms):
            pushTempFrame()
            let (rawSubjectReg, rawSubjectIRType) = try lowerExpr(subjectExpr)
            flushCurrentTempFrame(excludingReg: rawSubjectReg)
            let subjectReg: IRReg
            let subjectIRType: IRType
            if case .pointer(_, let innerIR) = rawSubjectIRType {
                let derefReg = allocReg(type: innerIR)
                emit(.derefPointer(dst: derefReg, ptr: rawSubjectReg))
                subjectReg = derefReg
                subjectIRType = innerIR
            } else {
                subjectReg = rawSubjectReg
                subjectIRType = rawSubjectIRType
            }
            let dropUnusedRvalueSubject = !Self.isAddressableExpr(subjectExpr) && needsDropForIRType(subjectIRType)
            let mergeBlock = newBlock(label: "match_end")
            var allArmsTerminated = true

            var nextTestBlock = newBlock(label: "match_arm0_test")
            terminate(.jump(nextTestBlock))

            for (armIdx, arm) in arms.enumerated() {
                switchToBlock(nextTestBlock)
                let armMatchBlock = newBlock(label: "match_arm\(armIdx)_match")
                let failBlock = (armIdx + 1 < arms.count)
                    ? newBlock(label: "match_arm\(armIdx + 1)_test")
                    : newBlock(label: "match_trap")

                var bindings: [(name: String, reg: IRReg, lilaType: LilaType, irType: IRType)] = []
                try emitPatternCheck(
                    pattern: arm.pattern,
                    valueReg: subjectReg,
                    valueIRType: subjectIRType,
                    valueLilaType: inferLilaType(from: subjectIRType),
                    onMatch: armMatchBlock,
                    onFail: failBlock,
                    bindings: &bindings
                )

                switchToBlock(armMatchBlock)
                try enterMatchArmAndBind(
                    armIdx: armIdx,
                    labelPrefix: "match_arm\(armIdx)",
                    bindings: bindings,
                    borrowedBindings: arm.borrowedBindings,
                    guardExpr: arm.guardExpr,
                    failBlock: failBlock,
                    dropUnusedRvalueSubject: dropUnusedRvalueSubject,
                    subjectReg: subjectReg
                )
                try lowerStatements(arm.body)
                let armTerminated = isCurrentBlockTerminated
                popScope(emitCleanup: !armTerminated)
                if !armTerminated {
                    allArmsTerminated = false
                    terminate(.jump(mergeBlock))
                }

                nextTestBlock = failBlock
            }

            // Trap block if none matched
            switchToBlock(nextTestBlock)
            let msgReg = allocReg(type: .string)
            emit(.loadConst(dst: msgReg, value: .string("non-exhaustive match at runtime")))
            let trapOut = allocReg(type: .void)
            emit(.intrinsic(dst: trapOut, op: .trap, args: [msgReg]))
            terminate(.unreachable)

            switchToBlock(mergeBlock)
            if allArmsTerminated {
                terminate(.unreachable)
            }

        case .funcDecl(_, let annotations, let isComptime, let name, _, let fnParams, let fnRet, let fnBody, _):
            let myNestedIdx = nextNestedFuncIndex
            nextNestedFuncIndex += 1
            let capList = capturesByNestedFuncIndex[myNestedIdx] ?? []

            let irParams = fnParams.map {
                IRParam(name: $0.name, lilaType: $0.type, irType: lowerer.module.lowerType($0.type), isTake: $0.isTake, passMode: lowerer.module.paramPassMode(for: $0))
            }
            let hoistedName = "\(lowerer.module.functions[funcID].name).__nested_\(name)_\(myNestedIdx)"
            let hoistedID = lowerer.allocateFunctionStub(
                name: hoistedName,
                displayName: name,
                params: irParams,
                returnType: fnRet,
                returnIRType: lowerer.module.lowerType(fnRet),
                effects: annotations.effectiveEffects(default: .none),
                isPure: annotations.isPure,
                captureCount: capList.count,
                isComptimeOnly: isComptime
            )

            // Resolve capture cell registers from current scope stack
            var capCellRegs: [IRReg] = []
            for cap in capList {
                if let v = lookupVar(cap.key.name), v.isCaptured {
                    capCellRegs.append(v.reg)
                } else if let cReg = captureRegByKey[cap.key] {
                    capCellRegs.append(cReg)
                } else {
                    throw LilaIRLowererError.unsupportedConstruct("missing capture cell for '\(cap.key.name)'")
                }
            }

            let closureReg = allocReg(name: name, type: .function)
            emit(.makeClosure(dst: closureReg, funcID: hoistedID, captures: capCellRegs))
            let fnDepth = scopeStack.count
            if capturedKeys.contains(CaptureKey(scopeDepth: fnDepth, name: name)) {
                let cellReg = allocReg(name: "\(name)_cell", type: .captureCell(.function))
                emit(.allocCell(dst: cellReg, initial: closureReg))
                scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                    name: name,
                    lilaType: .function(params: fnParams.map(\.type), returnType: fnRet),
                    irType: .function,
                    reg: cellReg,
                    moveFlagReg: nil,
                    isMutable: false,
                    isCaptured: true,
                    needsDrop: false,
                    scopeDepth: fnDepth
                ))
            } else {
                scopeStack[scopeStack.count - 1].nestedFuncs[name] = (reg: closureReg, funcID: hoistedID)
            }

            // Lower the hoisted nested function immediately
            let nestedLowerer = FunctionLowerer(
                lowerer: lowerer,
                funcID: hoistedID,
                params: fnParams,
                returnType: fnRet,
                returnIRType: lowerer.module.lowerType(fnRet),
                selfMode: nil,
                selfObjID: nil,
                selfStructID: nil,
                captures: capList,
                comptimeInvParams: [:],
                selfClosureName: name
            )
            try nestedLowerer.lowerFunctionBody(fnBody)

        case .comptimeBlock(let body), .block(let body):
            pushScope()
            try lowerStatements(body)
            let bodyTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !bodyTerminated)

        case .structDecl, .unionDecl, .objectDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
             .closureDecl, .stmtWithWhere:
            break

        case .expr(let expr):
            pushTempFrame()
            let (valReg, valIRType) = try lowerExpr(expr, recordIfTemp: true)
            _ = valIRType
            _ = valReg
            flushCurrentTempFrame()

        case .moduleHeader, .moduleDecl, .openDecl, .subscriptAssignment, .forEachLoop,
             .strictnessDirective, .documented:
            throw LilaIRLowererError.unsupportedConstruct("unlowered statement '\(stmt)'")
        }
    }

    // MARK: - Pattern Matching Lowering

    private func enterMatchArmAndBind(
        armIdx: Int,
        labelPrefix: String,
        bindings: [(name: String, reg: IRReg, lilaType: LilaType, irType: IRType)],
        borrowedBindings: [String: LilaType],
        guardExpr: LilaExpr?,
        failBlock: IRBlockID,
        dropUnusedRvalueSubject: Bool,
        subjectReg: IRReg
    ) throws {
        pushScope()
        for b in bindings {
            let bDepth = scopeStack.count
            let isCap = capturedKeys.contains(CaptureKey(scopeDepth: bDepth, name: b.name))
            let borrowedType = borrowedBindings[b.name]
            let slotLilaType: LilaType
            let slotIRType: IRType
            let boundReg: IRReg
            let needsDrop: Bool
            if let borrowedType {
                let borrowKind = borrowedType.pointerKind ?? .local(isMutable: false)
                let refReg = allocReg(type: .ref(b.irType))
                emit(.refLocal(dst: refReg, target: b.reg))
                let ptrIR: IRType = .pointer(borrowKind, b.irType)
                let ptrReg = allocReg(type: ptrIR)
                emit(.makeLocalPtrFromRef(dst: ptrReg, kind: borrowKind, ref: refReg))
                slotLilaType = borrowedType
                slotIRType = ptrIR
                boundReg = ptrReg
                needsDrop = false
            } else {
                slotLilaType = b.lilaType
                slotIRType = b.irType
                boundReg = b.reg
                needsDrop = !isCap && lowerer.module.typeNeedsDrop(b.lilaType)
            }
            let storageReg: IRReg
            let flagReg: IRReg?
            if isCap {
                let cell = allocReg(name: "\(b.name)_cell", type: .captureCell(slotIRType))
                emit(.allocCell(dst: cell, initial: boundReg))
                storageReg = cell
                flagReg = nil
            } else {
                storageReg = boundReg
                if needsDrop {
                    let f = allocReg(name: "\(b.name)_moved", type: .bool, isMoveFlag: true)
                    emit(.initMoveFlag(flag: f, isMoved: false))
                    flagReg = f
                } else {
                    flagReg = nil
                }
            }
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: b.name,
                lilaType: slotLilaType,
                irType: slotIRType,
                reg: storageReg,
                moveFlagReg: flagReg,
                isMutable: false,
                isCaptured: isCap,
                needsDrop: needsDrop,
                scopeDepth: bDepth
            ))
        }
        if let guardExpr {
            let guardFailBlock = newBlock(label: "\(labelPrefix)_guard_fail")
            let armBodyBlock = newBlock(label: "\(labelPrefix)_body")
            pushTempFrame()
            let (guardReg, _) = try lowerExpr(guardExpr)
            flushCurrentTempFrame(excludingReg: guardReg)
            terminate(.branch(cond: guardReg, thenBlock: armBodyBlock, elseBlock: guardFailBlock))

            switchToBlock(guardFailBlock)
            emitScopeCleanup(scopeStack[scopeStack.count - 1], excludingReg: nil)
            terminate(.jump(failBlock))

            switchToBlock(armBodyBlock)
        }
        if bindings.isEmpty && dropUnusedRvalueSubject {
            emit(.dropValue(src: subjectReg))
        }
    }

    private func emitPatternCheck(
        pattern: LilaPattern,
        valueReg: IRReg,
        valueIRType: IRType,
        valueLilaType: LilaType,
        onMatch: IRBlockID,
        onFail: IRBlockID,
        bindings: inout [(name: String, reg: IRReg, lilaType: LilaType, irType: IRType)]
    ) throws {
        switch pattern {
        case .wildcard:
            terminate(.jump(onMatch))

        case .binding(let name), .identifier(let name):
            let bReg = allocReg(name: name, type: valueIRType)
            emit(.copy(dst: bReg, src: valueReg))
            bindings.append((name: name, reg: bReg, lilaType: valueLilaType, irType: valueIRType))
            terminate(.jump(onMatch))

        case .intLiteral(let v):
            let irConst: IRConst
            switch valueIRType {
            case .int8: irConst = .int8(Int8(v))
            case .int16: irConst = .int16(Int16(v))
            case .int32: irConst = .int32(Int32(v))
            case .int64: irConst = .int64(v)
            case .uint8: irConst = .uint8(UInt8(v))
            case .uint16: irConst = .uint16(UInt16(v))
            case .uint32: irConst = .uint32(UInt32(v))
            case .uint64: irConst = .uint64(UInt64(v))
            default:
                throw LilaIRLowererError.unsupportedConstruct("integer pattern for non-integer IR type '\(valueIRType)'")
            }
            let constReg = allocReg(type: valueIRType)
            emit(.loadConst(dst: constReg, value: irConst))
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: valueReg, rhs: constReg))
            terminate(.branch(cond: eqReg, thenBlock: onMatch, elseBlock: onFail))

        case .boolLiteral(let b):
            let constReg = allocReg(type: .bool)
            emit(.loadConst(dst: constReg, value: .bool(b)))
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: valueReg, rhs: constReg))
            terminate(.branch(cond: eqReg, thenBlock: onMatch, elseBlock: onFail))

        case .stringLiteral(let s):
            let constReg = allocReg(type: .string)
            emit(.loadConst(dst: constReg, value: .string(s)))
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: valueReg, rhs: constReg))
            terminate(.branch(cond: eqReg, thenBlock: onMatch, elseBlock: onFail))

        case .variant(let expectedTypeName, let variantName, let subpatterns):
            let uid: IRTypeID?
            if let expectedTypeName, let found = lowerer.module.unionIDByName[expectedTypeName] {
                uid = found
            } else if case .unionType(let id) = valueIRType {
                uid = id
            } else {
                uid = nil
            }
            guard let uid else {
                throw LilaIRLowererError.unsupportedConstruct("unknown union type in pattern")
            }
            let uLayout = lowerer.module.unions[uid]
            guard let vIdx = uLayout.variantIndex(named: variantName) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' in union '\(uLayout.name)'")
            }
            let tagReg = allocReg(type: .int64)
            emit(.getUnionTag(dst: tagReg, target: valueReg))
            let subTestBlock = newBlock(label: "pat_fields_\(variantName)")
            terminate(.switchTag(tag: tagReg, cases: [(variantIndex: vIdx, block: subTestBlock)], defaultBlock: onFail))

            switchToBlock(subTestBlock)
            let vFields = uLayout.variants[vIdx].fields
            guard subpatterns.count == vFields.count else {
                terminate(.jump(onFail))
                return
            }
            for (fIdx, subPat) in subpatterns.enumerated() {
                let fLayout = vFields[fIdx]
                let fReg = allocReg(type: fLayout.irType)
                emit(.getUnionField(dst: fReg, target: valueReg, fieldIndex: fIdx))
                let nextSubBlock = newBlock(label: "pat_sub_\(variantName)_\(fIdx)")
                try emitPatternCheck(
                    pattern: subPat,
                    valueReg: fReg,
                    valueIRType: fLayout.irType,
                    valueLilaType: fLayout.type,
                    onMatch: nextSubBlock,
                    onFail: onFail,
                    bindings: &bindings
                )
                switchToBlock(nextSubBlock)
            }
            terminate(.jump(onMatch))
        }
    }

    // MARK: - Expressions

    private func lowerExpr(_ expr: LilaExpr, recordIfTemp: Bool = false) throws -> (reg: IRReg, irType: IRType) {
        switch expr {
        case .intLiteral(let raw):
            guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaIRLowererError.unsupportedConstruct("integer literal '\(raw)' out of Int64 range")
            }
            let r = allocReg(type: .int64)
            emit(.loadConst(dst: r, value: .int64(v)))
            return (r, .int64)

        case .floatLiteral(let raw):
            guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                throw LilaIRLowererError.unsupportedConstruct("invalid float literal '\(raw)'")
            }
            let r = allocReg(type: .float64)
            emit(.loadConst(dst: r, value: .float64(d)))
            return (r, .float64)

        case .int8(let v):
            let r = allocReg(type: .int8); emit(.loadConst(dst: r, value: .int8(v))); return (r, .int8)
        case .int16(let v):
            let r = allocReg(type: .int16); emit(.loadConst(dst: r, value: .int16(v))); return (r, .int16)
        case .int32(let v):
            let r = allocReg(type: .int32); emit(.loadConst(dst: r, value: .int32(v))); return (r, .int32)
        case .int64(let v):
            let r = allocReg(type: .int64); emit(.loadConst(dst: r, value: .int64(v))); return (r, .int64)
        case .uint8(let v):
            let r = allocReg(type: .uint8); emit(.loadConst(dst: r, value: .uint8(v))); return (r, .uint8)
        case .uint16(let v):
            let r = allocReg(type: .uint16); emit(.loadConst(dst: r, value: .uint16(v))); return (r, .uint16)
        case .uint32(let v):
            let r = allocReg(type: .uint32); emit(.loadConst(dst: r, value: .uint32(v))); return (r, .uint32)
        case .uint64(let v):
            let r = allocReg(type: .uint64); emit(.loadConst(dst: r, value: .uint64(v))); return (r, .uint64)
        case .float32(let v):
            let r = allocReg(type: .float32); emit(.loadConst(dst: r, value: .float32(v))); return (r, .float32)
        case .float64(let v):
            let r = allocReg(type: .float64); emit(.loadConst(dst: r, value: .float64(v))); return (r, .float64)
        case .string(let s):
            let r = allocReg(type: .string); emit(.loadConst(dst: r, value: .string(s))); return (r, .string)
        case .boolean(let b):
            let r = allocReg(type: .bool); emit(.loadConst(dst: r, value: .bool(b))); return (r, .bool)

        case .numericConvert(let target, let inner):
            let (innerReg, _) = try lowerExpr(inner)
            let dstType = lowerer.module.lowerType(target)
            let dst = allocReg(type: dstType)
            emit(.numericConvert(dst: dst, target: target, src: innerReg))
            return (dst, dstType)

        case .variable(let name):
            if let desc = lowerer.comptimeInvocationLiterals[name] {
                let r = allocReg(type: .invocationInfo)
                emit(.loadConst(dst: r, value: .invocationInfo(desc)))
                return (r, .invocationInfo)
            }
            if let v = lookupVar(name) {
                if v.isCaptured {
                    let dst = allocReg(type: v.irType)
                    emit(.loadCell(dst: dst, cell: v.reg))
                    return (dst, v.irType)
                }
                return (v.reg, v.irType)
            }
            if let nested = lookupNestedFunc(name) {
                return (nested.reg, .function)
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let dst = allocReg(type: g.irType)
                emit(.loadGlobal(dst: dst, globalID: gid))
                return (dst, g.irType)
            }
            if let fid = lowerer.module.funcIDByName[name] {
                let r = allocReg(type: .function)
                emit(.makeClosure(dst: r, funcID: fid, captures: []))
                return (r, .function)
            }
            throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)'")

        case .functionRef(let canonical):
            if let nested = lookupNestedFunc(canonical) {
                return (nested.reg, .function)
            }
            guard let fid = lowerer.module.funcIDByName[canonical] else {
                throw LilaIRLowererError.unsupportedConstruct("undefined functionRef '\(canonical)'")
            }
            let r = allocReg(type: .function)
            emit(.makeClosure(dst: r, funcID: fid, captures: []))
            return (r, .function)

        case .selfRef:
            guard let selfReg else {
                throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct context")
            }
            if let selfObjID {
                let objLayout = lowerer.module.objects[selfObjID]
                if objLayout.isSynchronized {
                    return (selfReg, .syncObjectType(selfObjID))
                } else if selfMode == .mutating || selfMode == .initializing || selfMode == .deinitializing {
                    let valReg = allocReg(type: .objectType(selfObjID))
                    emit(.loadRef(dst: valReg, ref: selfReg))
                    return (valReg, .objectType(selfObjID))
                } else {
                    return (selfReg, .objectType(selfObjID))
                }
            } else if let selfStructID {
                let valReg = allocReg(type: .structType(selfStructID))
                emit(.loadRef(dst: valReg, ref: selfReg))
                return (valReg, .structType(selfStructID))
            } else if let selfUnionID {
                return (selfReg, .unionType(selfUnionID))
            }
            throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct context")

        case .unary(let op, let operand):
            let (opReg, opType) = try lowerExpr(operand)
            let resType: IRType = (op == .not) ? .bool : opType
            let dst = allocReg(type: resType)
            emit(.unary(dst: dst, op: op, src: opReg))
            return (dst, resType)

        case .binary(let op, let lhsExpr, let rhsExpr):
            if op == .logicalAnd || op == .logicalOr {
                let (lhsReg, _) = try lowerExpr(lhsExpr)
                let resReg = allocReg(type: .bool)
                let rhsBlock = newBlock(label: op == .logicalAnd ? "and_rhs" : "or_rhs")
                let shortBlock = newBlock(label: op == .logicalAnd ? "and_false" : "or_true")
                let endBlock = newBlock(label: "logic_end")
                if op == .logicalAnd {
                    terminate(.branch(cond: lhsReg, thenBlock: rhsBlock, elseBlock: shortBlock))
                } else {
                    terminate(.branch(cond: lhsReg, thenBlock: shortBlock, elseBlock: rhsBlock))
                }

                switchToBlock(shortBlock)
                emit(.loadConst(dst: resReg, value: .bool(op == .logicalOr)))
                terminate(.jump(endBlock))

                switchToBlock(rhsBlock)
                let (rhsReg, _) = try lowerExpr(rhsExpr)
                emit(.copy(dst: resReg, src: rhsReg))
                terminate(.jump(endBlock))

                switchToBlock(endBlock)
                return (resReg, .bool)
            }

            let (lhsReg, lhsType) = try lowerExpr(lhsExpr)
            let lhsIsTemp = !Self.isAddressableExpr(lhsExpr) && needsDropForIRType(lhsType)
            let partialSaved = activePartialTemps.count
            if lhsIsTemp {
                pushPartialTemp(lhsReg, needsDrop: true)
            }
            let (rhsReg, _) = try lowerExpr(rhsExpr)
            popPartialTemps(downTo: partialSaved)
            let resType: IRType
            switch op {
            case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .logicalXor:
                resType = .bool
            case .concat:
                resType = .string
            default:
                resType = lhsType
            }
            let dst = allocReg(type: resType)
            emit(.binary(dst: dst, op: op, lhs: lhsReg, rhs: rhsReg))
            return (dst, resType)

        case .take(let inner):
            guard case .variable(let varName) = inner else {
                throw LilaIRLowererError.unsupportedConstruct("'take' requires a variable")
            }
            if let v = lookupVar(varName) {
                if v.isCaptured {
                    let dst = allocReg(type: v.irType)
                    emit(.loadCell(dst: dst, cell: v.reg))
                    return (dst, v.irType)
                }
                if let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: varName))
                    emit(.markMoved(flag: flag))
                }
                let dst = allocReg(type: v.irType)
                emit(.copy(dst: dst, src: v.reg))
                return (dst, v.irType)
            }
            if let gid = lowerer.module.globalIDByName[varName] {
                let g = lowerer.module.globals[gid]
                let dst = allocReg(type: g.irType)
                emit(.takeGlobal(dst: dst, globalID: gid, name: varName))
                return (dst, g.irType)
            }
            throw LilaIRLowererError.unsupportedConstruct("'take' undefined variable '\(varName)'")

        case .mutBorrow(let inner):
            let ptrKind: LilaPointerKind = .local(isMutable: true)
            if isPointerTypedExpr(inner) {
                let (rawReg, rawType) = try lowerExpr(inner)
                var baseReg = rawReg
                var baseType = rawType
                if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                    let deref = allocReg(type: innerIR)
                    emit(.derefPointer(dst: deref, ptr: rawReg))
                    baseReg = deref
                    baseType = innerIR
                }
                let pointeeIR: IRType
                if case .pointer(_, let pt) = baseType {
                    pointeeIR = pt
                } else {
                    pointeeIR = baseType
                }
                let ptrIR: IRType = .pointer(ptrKind, pointeeIR)
                let convReg = allocReg(type: ptrIR)
                emit(.convertPointer(dst: convReg, kind: ptrKind, src: baseReg))
                return (convReg, ptrIR)
            } else {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(inner)
                let ptrIR: IRType = .pointer(ptrKind, targetIR)
                let ptrReg = allocReg(type: ptrIR)
                emit(.makeLocalPtrFromRef(dst: ptrReg, kind: ptrKind, ref: refReg))
                return (ptrReg, ptrIR)
            }

        case .allocPointer(let kind, let inner):
            let (innerReg, innerType) = try lowerExpr(inner)
            if !kind.isSingle, case .loweredClosure(_, _, let captures, _, _, _) = inner,
               captures.contains(where: \.isOwnedMove) {
                recordTemp(innerReg, needsDrop: true)
            }
            let ptrIRType: IRType = .pointer(kind, innerType)
            let dst = allocReg(type: ptrIRType)
            emit(.allocPointer(dst: dst, kind: kind, src: innerReg))
            if recordIfTemp {
                recordTemp(dst, needsDrop: kind.isSingle)
            }
            return (dst, ptrIRType)

        case .convertPointer(let targetKind, let inner):
            let (innerReg, innerType) = try lowerExpr(inner)
            let pointeeIR: IRType
            if case .pointer(_, let p) = innerType {
                pointeeIR = p
            } else {
                pointeeIR = .any
            }
            let ptrIRType: IRType = .pointer(targetKind, pointeeIR)
            let dst = allocReg(type: ptrIRType)
            emit(.convertPointer(dst: dst, kind: targetKind, src: innerReg))
            if recordIfTemp {
                recordTemp(dst, needsDrop: targetKind.isSingle)
            }
            return (dst, ptrIRType)

        case .constructBuffer(let elemExprs, let capacity):
            let savedPartial = activePartialTemps.count
            var elemRegs: [IRReg] = []
            var elemType: IRType = .any
            for e in elemExprs {
                let (eReg, eType) = try lowerExpr(e)
                if elemType == .any { elemType = eType }
                elemRegs.append(eReg)
                if !Self.isAddressableExpr(e) && needsDropForIRType(eType) {
                    pushPartialTemp(eReg, needsDrop: true)
                }
            }
            popPartialTemps(downTo: savedPartial)
            let bufType: IRType = .buffer(elemType)
            let dst = allocReg(type: bufType)
            emit(.constructBuffer(dst: dst, elements: elemRegs, capacity: capacity))
            if recordIfTemp { recordTemp(dst, needsDrop: true) }
            return (dst, bufType)

        case .constructObjectDirect(let typeName, let fieldInits):
            guard let oid = lowerer.module.objectIDByName[typeName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown object '\(typeName)'")
            }
            let objLayout = lowerer.module.objects[oid]
            var fieldRegsByIndex = Array<IRReg?>(repeating: nil, count: objLayout.fields.count)
            for fInit in fieldInits {
                guard let fIdx = objLayout.fieldIndex(named: fInit.name) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown field '\(fInit.name)' on '\(typeName)'")
                }
                let (fReg, _) = try lowerExpr(fInit.expr)
                fieldRegsByIndex[fIdx] = fReg
            }
            let orderedRegs = try fieldRegsByIndex.enumerated().map { idx, r -> IRReg in
                if let r { return r }
                if let defFn = objLayout.fields[idx].defaultFunc {
                    let defReg = allocReg(type: objLayout.fields[idx].irType)
                    emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                    return defReg
                }
                throw LilaIRLowererError.unsupportedConstruct("missing field '\(objLayout.fields[idx].name)' in constructObjectDirect")
            }
            let objIRType: IRType = .objectType(oid)
            let dst = allocReg(type: objIRType)
            if objLayout.isIsolated {
                emit(.constructIsolatedObject(dst: dst, typeID: oid, fields: orderedRegs))
            } else {
                emit(.constructObject(dst: dst, typeID: oid, fields: orderedRegs))
            }
            if recordIfTemp && objLayout.needsDrop { recordTemp(dst, needsDrop: true) }
            return (dst, objIRType)

        case .optionalTake(let target, let unionType):
            let mangled = LilaTypeChecker.mangleType(unionType)
            guard let uid = lowerer.module.unionIDByName[mangled] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown union '\(mangled)' in Optional.take")
            }
            let uLayout = lowerer.module.unions[uid]
            guard let noneIdx = uLayout.variantIndex(named: "None") else {
                throw LilaIRLowererError.unsupportedConstruct("missing 'None' variant on '\(mangled)'")
            }
            let targetRef = try resolveMutableRef(target)
            let noneReg = allocReg(type: .unionType(uid))
            emit(.constructUnion(dst: noneReg, typeID: uid, variantIndex: noneIdx, fields: []))
            let dst = allocReg(type: .unionType(uid))
            emit(.swapRef(dst: dst, ref: targetRef, src: noneReg))
            if recordIfTemp && lowerer.module.typeNeedsDrop(unionType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, .unionType(uid))

        case .constructUnion(let typeName, let variantName, let args):
            guard let uid = lowerer.module.unionIDByName[typeName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown union '\(typeName)'")
            }
            let uLayout = lowerer.module.unions[uid]
            guard let vIdx = uLayout.variantIndex(named: variantName) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' on '\(typeName)'")
            }
            let savedPartial = activePartialTemps.count
            var argRegs: [IRReg] = []
            for arg in args {
                let (aReg, aType) = try lowerExpr(arg.expr)
                argRegs.append(aReg)
                if !Self.isAddressableExpr(arg.expr) && needsDropForIRType(aType) {
                    pushPartialTemp(aReg, needsDrop: true)
                }
            }
            popPartialTemps(downTo: savedPartial)
            let uIRType: IRType = .unionType(uid)
            let dst = allocReg(type: uIRType)
            emit(.constructUnion(dst: dst, typeID: uid, variantIndex: vIdx, fields: argRegs))
            if recordIfTemp && uLayout.needsDrop { recordTemp(dst, needsDrop: true) }
            return (dst, uIRType)

        case .memberAccess(let targetExpr, let member):
            let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)
            if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                recordTemp(rawTargetReg, needsDrop: true)
            }
            var targetReg = rawTargetReg
            var targetType = rawTargetType
            while case .pointer(_, let innerType) = targetType {
                let derefReg = allocReg(type: innerType)
                emit(.derefPointer(dst: derefReg, ptr: targetReg))
                targetReg = derefReg
                targetType = innerType
            }
            switch targetType {
            case .structType(let sid):
                let st = lowerer.module.structs[sid]
                guard let fIdx = st.fieldIndex(named: member) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown struct field '\(member)' on '\(st.name)'")
                }
                let fType = st.fields[fIdx].irType
                let dst = allocReg(type: fType)
                emit(.getField(dst: dst, target: targetReg, fieldIndex: fIdx))
                return (dst, fType)
            case .objectType(let oid), .syncObjectType(let oid):
                let obj = lowerer.module.objects[oid]
                guard let fIdx = obj.fieldIndex(named: member) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown object field '\(member)' on '\(obj.name)'")
                }
                let fType = obj.fields[fIdx].irType
                let dst = allocReg(type: fType)
                emit(.getField(dst: dst, target: targetReg, fieldIndex: fIdx))
                return (dst, fType)
            default:
                throw LilaIRLowererError.unsupportedConstruct("member access '\(member)' on non-aggregate type \(targetType.displayName)")
            }

        case .call(let name, let args):
            if let nested = lookupNestedFunc(name) {
                let fn = lowerer.module.functions[nested.funcID]
                let argRegs = try lowerCallArgs(args, paramTypes: fn.params.map(\.lilaType))
                let dst = allocReg(type: fn.returnIRType)
                emit(.callIndirect(dst: dst, callee: nested.reg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(fn.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, fn.returnIRType)
            }

            if let v = lookupVar(name) {
                let calleeReg: IRReg
                if v.isCaptured {
                    let r = allocReg(type: v.irType)
                    emit(.loadCell(dst: r, cell: v.reg))
                    calleeReg = r
                } else {
                    calleeReg = v.reg
                }
                let paramTypes: [LilaType]?
                let retLilaType: LilaType
                if case .function(let pTypes, let rType, _, _) = (v.lilaType.pointeeType ?? v.lilaType) {
                    paramTypes = pTypes
                    retLilaType = rType
                } else {
                    paramTypes = nil
                    retLilaType = .void
                }
                let argRegs = try lowerCallArgs(args, paramTypes: paramTypes)
                let retIR = lowerer.module.lowerType(retLilaType)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(retLilaType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }

            if let sid = lowerer.module.structIDByName[name] {
                let st = lowerer.module.structs[sid]
                let orderedRegs = try lowerStructConstructorArgs(args, fields: st.fields)
                let stIRType: IRType = .structType(sid)
                let dst = allocReg(type: stIRType)
                emit(.constructStruct(dst: dst, typeID: sid, fields: orderedRegs))
                if recordIfTemp && st.needsDrop { recordTemp(dst, needsDrop: true) }
                return (dst, stIRType)
            }

            if let oid = lowerer.module.objectIDByName[name] {
                return try lowerObjectInstantiation(oid: oid, args: args, recordIfTemp: recordIfTemp)
            }

            if let fid = lowerer.module.funcIDByName[name] {
                let fn = lowerer.module.functions[fid]
                let argRegs = try lowerCallArgs(args, paramTypes: fn.params.map(\.lilaType))
                let dst = allocReg(type: fn.returnIRType)
                emit(.callDirect(dst: dst, funcID: fid, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(fn.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, fn.returnIRType)
            }

            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let calleeReg = allocReg(type: g.irType)
                emit(.loadGlobal(dst: calleeReg, globalID: gid))
                let paramTypes: [LilaType]?
                let retLilaType: LilaType
                if case .function(let pTypes, let rType, _, _) = (g.type.pointeeType ?? g.type) {
                    paramTypes = pTypes
                    retLilaType = rType
                } else {
                    paramTypes = nil
                    retLilaType = .void
                }
                let argRegs = try lowerCallArgs(args, paramTypes: paramTypes)
                let retIR = lowerer.module.lowerType(retLilaType)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(retLilaType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }

            throw LilaIRLowererError.unsupportedConstruct("undefined callable '\(name)'")

        case .callValue(let calleeExpr, let args):
            let (calleeReg, calleeType) = try lowerExpr(calleeExpr)
            if !Self.isAddressableExpr(calleeExpr) && needsDropForIRType(calleeType) {
                recordTemp(calleeReg, needsDrop: true)
            }
            if let sig = inferFunctionSignature(of: calleeExpr) {
                let argRegs = try lowerCallArgs(args, paramTypes: sig.params)
                let retIR = lowerer.module.lowerType(sig.ret)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(sig.ret) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }
            let argRegs = try lowerCallArgs(args, paramTypes: nil)
            let dst = allocReg(type: .any)
            emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
            return (dst, .any)

        case .methodCall(let targetExpr, let methodName, let args):
            let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)

            // Comptime reflection descriptor methods
            if case .reflectDescriptor = rawTargetType {
                let argRegs = try lowerCallArgs(args, paramTypes: nil)
                let dst = allocReg(type: .any)
                emit(.reflectMethod(dst: dst, target: rawTargetReg, method: methodName, args: argRegs))
                return (dst, .any)
            }

            var targetReg = rawTargetReg
            var targetType = rawTargetType
            while case .pointer(_, let innerType) = targetType {
                let derefReg = allocReg(type: innerType)
                emit(.derefPointer(dst: derefReg, ptr: targetReg))
                targetReg = derefReg
                targetType = innerType
            }

            if case .unionType(let uid) = targetType {
                let uLayout = lowerer.module.unions[uid]
                guard let methodEntry = uLayout.methods[methodName] else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on union '\(uLayout.name)'")
                }
                if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                    recordTemp(rawTargetReg, needsDrop: true)
                }
                let argRegs = try lowerCallArgs(args, paramTypes: methodEntry.params.map(\.type))
                let retIR = lowerer.module.lowerType(methodEntry.returnType)
                let dst = allocReg(type: retIR)
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [targetReg] + argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(methodEntry.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }

            let oid: IRTypeID
            switch targetType {
            case .objectType(let id), .syncObjectType(let id):
                oid = id
            default:
                // Fallback if targetType was `.any` (e.g. from comptime generic descriptor container)
                if rawTargetType == .any {
                    let argRegs = try lowerCallArgs(args, paramTypes: nil)
                    let dst = allocReg(type: .any)
                    emit(.reflectMethod(dst: dst, target: rawTargetReg, method: methodName, args: argRegs))
                    return (dst, .any)
                }
                throw LilaIRLowererError.unsupportedConstruct("method '\(methodName)' called on non-object \(targetType.displayName)")
            }

            let objLayout = lowerer.module.objects[oid]
            guard let methodEntry = objLayout.methods[methodName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on '\(objLayout.name)'")
            }

            if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                recordTemp(rawTargetReg, needsDrop: true)
            }

            let receiverArgReg: IRReg
            if objLayout.isSynchronized {
                receiverArgReg = targetReg
            } else if methodEntry.isMutating {
                receiverArgReg = try resolveMutableRef(targetExpr)
            } else {
                receiverArgReg = targetReg
            }

            let argRegs = try lowerCallArgs(args, paramTypes: methodEntry.params.map(\.type))
            let retIR = lowerer.module.lowerType(methodEntry.returnType)
            let dst = allocReg(type: retIR)

            if objLayout.isSynchronized {
                emit(.lockMonitor(syncObj: receiverArgReg))
                heldMonitors.append(receiverArgReg)
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
                heldMonitors.removeLast()
                emit(.unlockMonitor(syncObj: receiverArgReg))
            } else if objLayout.isIsolated {
                emit(.pushRegion(obj: receiverArgReg))
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
                emit(.popRegion)
            } else {
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
            }
            if recordIfTemp && lowerer.module.typeNeedsDrop(methodEntry.returnType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, retIR)

        case .intrinsicCall(let name, let typeArgs, let args):
            guard let op = IRIntrinsic(rawValue: name) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown intrinsic '\(name)'")
            }
            let savedPartial = activePartialTemps.count
            var argRegs: [IRReg] = []
            var argTypes: [IRType] = []
            for (idx, a) in args.enumerated() {
                if (op == .bufAt || op == .bufAtMut || op == .bufSwap || op == .bufTake || op == .bufShiftRight || op == .bufShiftLeft || op == .bufMutDup || op == .bufSetMut || op == .bufClearMut || op == .bufResize),
                   idx == 0,
                   !isPointerTypedExpr(a),
                   Self.isAddressableExpr(a) {
                    let refReg = try resolveMutableRef(a)
                    let isComptimeSafeMutOp = (op == .bufSwap || op == .bufTake || op == .bufShiftRight || op == .bufShiftLeft || op == .bufSetMut || op == .bufClearMut || op == .bufResize)
                    if isComptimeSafeMutOp {
                        argRegs.append(refReg)
                        argTypes.append(.ref(.buffer(.any)))
                    } else {
                        let ptrKind: LilaPointerKind = .local(isMutable: op != .bufAt)
                        let ptrReg = allocReg(type: .pointer(ptrKind, .any))
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: ptrKind, ref: refReg))
                        argRegs.append(ptrReg)
                        argTypes.append(.pointer(ptrKind, .any))
                    }
                } else {
                    let (r, t) = try lowerExpr(a)
                    argRegs.append(r)
                    argTypes.append(t)
                    if !Self.isAddressableExpr(a) && needsDropForIRType(t) {
                        pushPartialTemp(r, needsDrop: true)
                    }
                }
            }
            popPartialTemps(downTo: savedPartial)
            let elemIR = typeArgs.first.map { lowerer.module.lowerType($0) } ?? .any
            let resType: IRType
            switch op {
            case .trap, .strValidateUtf8Range, .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioFlush, .timeSleepMillis,
                 .bufSwap, .bufShiftRight, .bufShiftLeft, .bufSetMut, .bufClearMut, .bufResize:
                resType = .void
            case .bufAt:
                resType = .pointer(.local(isMutable: false), elemIR)
            case .bufAtMut:
                resType = .pointer(.local(isMutable: true), elemIR)
            case .bufMutDup:
                resType = argTypes.first ?? .pointer(.local(isMutable: true), .buffer(elemIR))
            case .bufEmpty:
                resType = .pointer(.local(isMutable: false), .buffer(elemIR))
            case .bufTake:
                resType = elemIR
            case .bufSet:
                if let firstType = argTypes.first, case .pointer = firstType {
                    resType = .void
                } else {
                    resType = .buffer(.any)
                }
            case .bufAlloc, .bufClear,
                 .ioReadLine,
                 .fsReadText, .fsWriteText, .fsAppendText, .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
                 .envGet, .envArgs, .envCwd, .envSetCwd:
                resType = .buffer(.any)
            case .bufGet:
                resType = .any
            case .bufLen, .builtinCompare,
                 .strLen, .strByteLen, .strCodePointAt, .strIndexOf, .strLastIndexOf,
                 .timeNowUnixNanos, .timeMonotonicNanos:
                resType = .int64
            case .builtinHash, .rngNext, .rngMix, .randUInt64:
                resType = .uint64
            case .formatValue,
                 .strCharAt, .strSlice, .strByteSlice, .strFromCodePoint, .strToLower, .strToUpper, .strTrim, .strTrimStart, .strTrimEnd,
                 .floatToString:
                resType = .string
            case .parseFloatValue,
                 .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan, .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
                 .mathExp, .mathLn, .mathLog10, .mathLog2, .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
                 .rngToUnitFloat:
                resType = .float64
            case .parseFloatValid,
                 .mathIsNaN, .mathIsInfinite, .mathIsFinite,
                 .fsExists, .fsIsFile, .fsIsDir,
                 .envSet, .envUnset:
                resType = .bool
            case .executeInvocation, .joinThread:
                resType = .any
            case .spawnUnchecked:
                resType = .pointer(.single(isMutable: false), .threadHandle)
            }
            let dst = allocReg(type: resType)
            emit(.intrinsic(dst: dst, op: op, args: argRegs))
            if recordIfTemp && (op == .spawnUnchecked || op == .executeInvocation || op == .joinThread) {
                if case .pointer(.single, _) = resType {
                    recordTemp(dst, needsDrop: true)
                }
            }
            return (dst, resType)

        case .createInvocation(let fnName, let argExprs, let movedVars):
            let fid: IRFuncID
            let captureRegs: [IRReg]
            let paramTypes: [LilaType]
            if let nested = lookupNestedFunc(fnName) {
                fid = nested.funcID
                // Note: for nested function invocation, callIndirect/closure captures come from closure,
                // or lookup regular function by canonical name.
                captureRegs = []
                paramTypes = lowerer.module.functions[fid].params.map(\.lilaType)
            } else if let found = lowerer.module.funcIDByName[fnName] {
                fid = found
                captureRegs = []
                paramTypes = lowerer.module.functions[fid].params.map(\.lilaType)
            } else {
                throw LilaIRLowererError.unsupportedConstruct("unknown invocation target '\(fnName)'")
            }

            let movedIndices = Set(movedVars.map(\.index))
            let savedPartial = activePartialTemps.count
            var preparedRegs: [IRReg] = []
            for (idx, argExpr) in argExprs.enumerated() {
                let (valReg, valType) = try lowerExpr(argExpr)
                let finalReg: IRReg
                if idx < paramTypes.count, case .pointer(let paramKind, _) = paramTypes[idx], !paramKind.isSync {
                    if case .pointer = valType {
                        let convReg = allocReg(type: .pointer(paramKind, valType))
                        emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                        finalReg = convReg
                    } else {
                        let ptrType: IRType = .pointer(paramKind, valType)
                        let boxReg = allocReg(type: ptrType)
                        emit(.allocPointer(dst: boxReg, kind: paramKind, src: valReg))
                        finalReg = boxReg
                    }
                    if !movedIndices.contains(idx) {
                        pushPartialTemp(finalReg, needsDrop: paramKind.isSingle)
                    }
                } else {
                    finalReg = valReg
                    if !movedIndices.contains(idx) && needsDropForIRType(valType) {
                        pushPartialTemp(finalReg, needsDrop: true)
                    }
                }
                preparedRegs.append(finalReg)
            }
            popPartialTemps(downTo: savedPartial)

            // All args evaluated successfully — now mark moved variables!
            for moved in movedVars {
                if let v = lookupVar(moved.varName), let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: moved.varName))
                    emit(.markMoved(flag: flag))
                } else if let gid = lowerer.module.globalIDByName[moved.varName] {
                    emit(.markGlobalMoved(globalID: gid, name: moved.varName))
                }
            }

            let invPtrType: IRType = .pointer(.single(isMutable: false), .invocation)
            let dst = allocReg(type: invPtrType)
            emit(.createInvocation(dst: dst, funcID: fid, captures: captureRegs, args: preparedRegs))
            if recordIfTemp { recordTemp(dst, needsDrop: true) }
            return (dst, invPtrType)

        case .loweredClosure(let name, let annotations, let captures, let params, let ret, let body):
            let irParams = params.map {
                IRParam(name: $0.name, lilaType: $0.type, irType: lowerer.module.lowerType($0.type), isTake: $0.isTake, passMode: lowerer.module.paramPassMode(for: $0))
            }
            let hoistedName = "\(lowerer.module.functions[funcID].name).\(name)"
            let hoistedID = lowerer.allocateFunctionStub(
                name: hoistedName,
                displayName: name,
                params: irParams,
                returnType: ret,
                returnIRType: lowerer.module.lowerType(ret),
                effects: annotations.effectiveEffects(default: .none),
                isPure: annotations.isPure,
                captureCount: captures.count,
                isComptimeOnly: false
            )

            var capCellRegs: [IRReg] = []
            var capDescriptors: [CaptureDescriptor] = []
            capCellRegs.reserveCapacity(captures.count)
            capDescriptors.reserveCapacity(captures.count)
            for cap in captures {
                let (capValReg, _) = try lowerExpr(cap.initExpr, recordIfTemp: false)
                let capIR = lowerer.module.lowerType(cap.type)
                let cellReg = allocReg(name: "cap_\(cap.name)_cell", type: .captureCell(capIR))
                emit(.allocCell(dst: cellReg, initial: capValReg))
                capCellRegs.append(cellReg)
                capDescriptors.append(CaptureDescriptor(
                    key: CaptureKey(scopeDepth: 0, name: cap.name),
                    irType: capIR,
                    lilaType: cap.type,
                    isMutable: false
                ))
            }

            let closureReg = allocReg(name: name, type: .function)
            emit(.makeClosure(dst: closureReg, funcID: hoistedID, captures: capCellRegs))

            let nestedLowerer = FunctionLowerer(
                lowerer: lowerer,
                funcID: hoistedID,
                params: params,
                returnType: ret,
                returnIRType: lowerer.module.lowerType(ret),
                selfMode: nil,
                selfObjID: nil,
                selfStructID: nil,
                captures: capDescriptors,
                comptimeInvParams: [:],
                selfClosureName: nil
            )
            try nestedLowerer.lowerFunctionBody(body)

            return (closureReg, .function)

        case .closureExpr:
            throw LilaIRLowererError.unsupportedConstruct("unlowered closure expression")

        case .tryExpr(let inner, let targetResultType):
            let (innerReg, innerType) = try lowerExpr(inner)
            let innerUnionID: IRTypeID?
            if case .unionType(let id) = innerType {
                innerUnionID = id
            } else {
                innerUnionID = nil
            }
            let targetUnionID: IRTypeID? = targetResultType.flatMap { lowerer.module.unionIDByName[$0] } ?? innerUnionID

            let okIdx: Int
            let errIdx: Int
            let okHasField: Bool
            let okFieldType: IRType
            if let innerUnionID {
                let uLayout = lowerer.module.unions[innerUnionID]
                okIdx = uLayout.variantIndex(named: "Ok") ?? 0
                errIdx = uLayout.variantIndex(named: "Err") ?? 1
                if okIdx < uLayout.variants.count, let firstF = uLayout.variants[okIdx].fields.first {
                    okHasField = true
                    okFieldType = firstF.irType
                } else {
                    okHasField = false
                    okFieldType = .void
                }
            } else {
                okIdx = 0
                errIdx = 1
                okHasField = true
                okFieldType = .any
            }

            let tagReg = allocReg(type: .int64)
            emit(.getUnionTag(dst: tagReg, target: innerReg))

            let okBlock = newBlock(label: "try_ok")
            let errBlock = newBlock(label: "try_err")
            let contBlock = newBlock(label: "try_cont")

            terminate(.switchTag(tag: tagReg, cases: [(variantIndex: okIdx, block: okBlock)], defaultBlock: errBlock))

            // Err path: construct target Err union, clean up partial temps, stmt temps, scopes, monitors, and return
            switchToBlock(errBlock)
            let errOutReg: IRReg
            if let targetUnionID {
                let targetU = lowerer.module.unions[targetUnionID]
                let tErrIdx = targetU.variantIndex(named: "Err") ?? errIdx
                let errFieldIR = targetU.variants[tErrIdx].fields.first?.irType ?? .any
                let payloadReg = allocReg(type: errFieldIR)
                emit(.getUnionField(dst: payloadReg, target: innerReg, fieldIndex: 0))
                let constructed = allocReg(type: .unionType(targetUnionID))
                emit(.constructUnion(dst: constructed, typeID: targetUnionID, variantIndex: tErrIdx, fields: [payloadReg]))
                errOutReg = constructed
            } else {
                errOutReg = innerReg
            }
            emitUnwindCleanup(excludingReg: errOutReg)
            terminate(.returnValue(errOutReg))

            // Ok path: extract Ok payload (or void) and continue
            switchToBlock(okBlock)
            let okDst = allocReg(type: okFieldType)
            if okHasField {
                emit(.getUnionField(dst: okDst, target: innerReg, fieldIndex: 0))
            } else {
                emit(.loadConst(dst: okDst, value: .void))
            }
            terminate(.jump(contBlock))

            switchToBlock(contBlock)
            return (okDst, okFieldType)

        case .comptimeExpr(let inner):
            // Only reachable when lowering inside comptime mode itself
            return try lowerExpr(inner, recordIfTemp: recordIfTemp)

        case .compileError(let msgExpr):
            let (msgReg, _) = try lowerExpr(msgExpr)
            emit(.compileError(msg: msgReg))
            let v = allocReg(type: .void)
            emit(.loadConst(dst: v, value: .void))
            return (v, .void)

        case .reflectCall(let method, let targetType, let args):
            var argRegs: [IRReg] = []
            for a in args {
                let (r, _) = try lowerExpr(a)
                argRegs.append(r)
            }
            let resType: IRType
            switch method {
            case "typeOf", "pointee", "elementType", "underlyingType", "returnType":
                resType = .reflectDescriptor(.typeInfo)
            case "name", "kind":
                resType = .string
            case "pointerAccess":
                guard let rpaID = lowerer.module.unionIDByName["ReflectPointerAccess"] else {
                    throw LilaIRLowererError.unsupportedConstruct("missing ReflectPointerAccess union")
                }
                resType = .unionType(rpaID)
            case "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal",
                 "hasDeinit", "isFrozen", "isUnion", "isNewtype",
                 "isFunction", "isPointer", "isArray", "isInvocation", "isThreadHandle",
                 "isVoid", "isConcrete", "isPointerMutable", "isPure",
                 "hasAnnotation", "hasSideEffect", "callerPermitsSideEffect":
                resType = .bool
            case "fields":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.fieldInfo)]))
            case "variants":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.variantInfo)]))
            case "params", "args":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.paramInfo)]))
            case "getFuncSideEffects", "getObjSideEffects", "annotations", "sideEffects", "callerSideEffects":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.string]))
            default:
                resType = .any
            }
            let dst = allocReg(type: resType)
            emit(.reflect(dst: dst, method: method, targetType: targetType, args: argRegs))
            return (dst, resType)

        case .matchExpr(let subjectExpr, let arms):
            pushTempFrame()
            let (rawSubjectReg, rawSubjectIRType) = try lowerExpr(subjectExpr)
            flushCurrentTempFrame(excludingReg: rawSubjectReg)
            let subjectReg: IRReg
            let subjectIRType: IRType
            if case .pointer(_, let innerIR) = rawSubjectIRType {
                let derefReg = allocReg(type: innerIR)
                emit(.derefPointer(dst: derefReg, ptr: rawSubjectReg))
                subjectReg = derefReg
                subjectIRType = innerIR
            } else {
                subjectReg = rawSubjectReg
                subjectIRType = rawSubjectIRType
            }
            let dropUnusedRvalueSubject = !Self.isAddressableExpr(subjectExpr) && needsDropForIRType(subjectIRType)

            let resReg = allocReg(type: .void)
            var resultIRType: IRType? = nil
            let mergeBlock = newBlock(label: "match_expr_end")
            var allArmsTerminated = true

            var nextTestBlock = newBlock(label: "match_expr_arm0_test")
            terminate(.jump(nextTestBlock))

            for (armIdx, arm) in arms.enumerated() {
                switchToBlock(nextTestBlock)
                let armMatchBlock = newBlock(label: "match_expr_arm\(armIdx)_match")
                let failBlock = (armIdx + 1 < arms.count)
                    ? newBlock(label: "match_expr_arm\(armIdx + 1)_test")
                    : newBlock(label: "match_expr_trap")

                var bindings: [(name: String, reg: IRReg, lilaType: LilaType, irType: IRType)] = []
                try emitPatternCheck(
                    pattern: arm.pattern,
                    valueReg: subjectReg,
                    valueIRType: subjectIRType,
                    valueLilaType: inferLilaType(from: subjectIRType),
                    onMatch: armMatchBlock,
                    onFail: failBlock,
                    bindings: &bindings
                )

                switchToBlock(armMatchBlock)
                try enterMatchArmAndBind(
                    armIdx: armIdx,
                    labelPrefix: "match_expr_arm\(armIdx)",
                    bindings: bindings,
                    borrowedBindings: arm.borrowedBindings,
                    guardExpr: arm.guardExpr,
                    failBlock: failBlock,
                    dropUnusedRvalueSubject: dropUnusedRvalueSubject,
                    subjectReg: subjectReg
                )
                try lowerStatements(arm.statements)
                var armTerminated = isCurrentBlockTerminated
                if !armTerminated {
                    if let valExpr = arm.valueExpr {
                        pushTempFrame()
                        let (valReg, valIRType) = try lowerExpr(valExpr, recordIfTemp: true)
                        flushCurrentTempFrame(excludingReg: valReg)
                        if !isCurrentBlockTerminated {
                            let isDiverging: Bool = {
                                if case .compileError = valExpr { return true }
                                if case .intrinsicCall(let n, _, _) = valExpr, n == "__trap" { return true }
                                if case .call(let n, _) = valExpr, n == LilaStdlibNames.assertPanic { return true }
                                return false
                            }()
                            if isDiverging {
                                armTerminated = true
                            } else {
                                if resultIRType == nil {
                                    resultIRType = valIRType
                                    locals[resReg] = IRLocal(
                                        reg: resReg,
                                        name: locals[resReg].name,
                                        type: valIRType,
                                        needsDrop: needsDropForIRType(valIRType),
                                        isMoveFlag: false
                                    )
                                }
                                emit(.copy(dst: resReg, src: valReg))
                            }
                        } else {
                            armTerminated = true
                        }
                    } else {
                        if resultIRType == nil {
                            resultIRType = .void
                        }
                        emit(.loadConst(dst: resReg, value: .void))
                    }
                }
                popScope(emitCleanup: !armTerminated)
                if !armTerminated {
                    allArmsTerminated = false
                    terminate(.jump(mergeBlock))
                }

                nextTestBlock = failBlock
            }

            switchToBlock(nextTestBlock)
            let msgReg = allocReg(type: .string)
            emit(.loadConst(dst: msgReg, value: .string("non-exhaustive match at runtime")))
            let trapOut = allocReg(type: .void)
            emit(.intrinsic(dst: trapOut, op: .trap, args: [msgReg]))
            terminate(.unreachable)

            switchToBlock(mergeBlock)
            let finalIRType = resultIRType ?? .void
            if allArmsTerminated {
                terminate(.unreachable)
            } else if recordIfTemp && needsDropForIRType(finalIRType) {
                recordTemp(resReg, needsDrop: true)
            }
            return (resReg, finalIRType)

        case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr, .rangeSlice, .genericCall, .qualifiedVariant, .variantCandidates, .invocation:
            throw LilaIRLowererError.unsupportedConstruct("unlowered AST expression '\(expr)'")
        }
    }

    // MARK: - Call Arguments & Object Instantiation Helpers

    private func lowerArgValue(
        _ arg: LilaCallArg,
        paramType: LilaType?,
        pushPartial: Bool
    ) throws -> IRReg {
        func recordTempOrPush(_ reg: IRReg, needsDrop: Bool) {
            guard needsDrop else { return }
            if pushPartial {
                pushPartialTemp(reg, needsDrop: true)
            } else {
                recordTemp(reg, needsDrop: true)
            }
        }

        func unwrapDoublePtrForParam(_ reg: IRReg, _ irType: IRType, _ paramPt: LilaType) -> (IRReg, IRType) {
            if !paramPt.isPointer, case .pointer(_, let innerIR) = irType, case .pointer = innerIR {
                let deref = allocReg(type: innerIR)
                emit(.derefPointer(dst: deref, ptr: reg))
                return (deref, innerIR)
            }
            return (reg, irType)
        }

        if let paramType, case .pointer(let paramKind, let paramPt) = paramType, !paramKind.isSync {
            if paramKind.isLocal && paramPt.isPointer && arg.marker != .take {
                if Self.isAddressableExpr(arg.expr) {
                    if case .pointer(_, let inner) = exprLilaType(arg.expr), inner.isPointer {
                        let (rawReg, rawType) = try lowerExpr(arg.expr)
                        let pointeeIR: IRType
                        if case .pointer(_, let pt) = rawType { pointeeIR = pt } else { pointeeIR = rawType }
                        let convReg = allocReg(type: .pointer(paramKind, pointeeIR))
                        emit(.convertPointer(dst: convReg, kind: paramKind, src: rawReg))
                        return convReg
                    } else {
                        let (refReg, targetIR, _) = try resolveMutableRefTyped(arg.expr, allowShallowPointerDeref: false)
                        let ptrReg = allocReg(type: .pointer(paramKind, targetIR))
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: paramKind, ref: refReg))
                        return ptrReg
                    }
                } else {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                        let convReg = allocReg(type: .pointer(paramKind, innerIR))
                        emit(.convertPointer(dst: convReg, kind: paramKind, src: rawReg))
                        return convReg
                    } else {
                        recordTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType))
                        let refReg = allocReg(type: .ref(rawType))
                        emit(.refLocal(dst: refReg, target: rawReg))
                        let ptrReg = allocReg(type: .pointer(paramKind, rawType))
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: paramKind, ref: refReg))
                        return ptrReg
                    }
                }
            } else if arg.marker == .mut {
                // Direct in-place mutable reference!
                if isPointerTypedExpr(arg.expr) {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    let (valReg, valType) = unwrapDoublePtrForParam(rawReg, rawType, paramPt)
                    let convReg = allocReg(type: .pointer(paramKind, valType))
                    emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                    if !Self.isAddressableExpr(arg.expr) && paramKind.isSingle {
                        pushPartialTemp(convReg, needsDrop: true)
                    }
                    return convReg
                } else {
                    let refReg = try resolveMutableRef(arg.expr)
                    let ptrReg = allocReg(type: .pointer(paramKind, .any))
                    emit(.makeLocalPtrFromRef(dst: ptrReg, kind: paramKind, ref: refReg))
                    return ptrReg
                }
            } else if arg.marker == .take {
                let (valReg, valType) = try lowerExpr(arg.expr)
                let finalReg: IRReg
                if case .pointer = valType {
                    let convReg = allocReg(type: .pointer(paramKind, valType))
                    emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                    finalReg = convReg
                } else {
                    let boxReg = allocReg(type: .pointer(paramKind, valType))
                    emit(.allocPointer(dst: boxReg, kind: paramKind, src: valReg))
                    finalReg = boxReg
                }
                pushPartialTemp(finalReg, needsDrop: paramKind.isSingle)
                return finalReg
            } else {
                // Read-only / unmarked pointer parameter
                if isPointerTypedExpr(arg.expr) {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    let (valReg, valType) = unwrapDoublePtrForParam(rawReg, rawType, paramPt)
                    let convReg = allocReg(type: .pointer(paramKind, valType))
                    emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                    if paramKind.isLocal && !Self.isAddressableExpr(arg.expr) {
                        recordTempOrPush(valReg, needsDrop: needsDropForIRType(valType))
                    } else if !Self.isAddressableExpr(arg.expr) {
                        pushPartialTemp(convReg, needsDrop: paramKind.isSingle)
                    }
                    return convReg
                } else if paramKind.isLocal && Self.isAddressableExpr(arg.expr) {
                    let refReg = try resolveMutableRef(arg.expr)
                    let ptrReg = allocReg(type: .pointer(paramKind, .any))
                    emit(.makeLocalPtrFromRef(dst: ptrReg, kind: paramKind, ref: refReg))
                    return ptrReg
                } else {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    if case .pointer = rawType {
                        let (valReg, valType) = unwrapDoublePtrForParam(rawReg, rawType, paramPt)
                        let convReg = allocReg(type: .pointer(paramKind, valType))
                        emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                        if paramKind.isLocal && !Self.isAddressableExpr(arg.expr) {
                            recordTempOrPush(valReg, needsDrop: needsDropForIRType(valType))
                        } else if !Self.isAddressableExpr(arg.expr) {
                            pushPartialTemp(convReg, needsDrop: paramKind.isSingle)
                        }
                        return convReg
                    } else {
                        let boxReg = allocReg(type: .pointer(paramKind, rawType))
                        emit(.allocPointer(dst: boxReg, kind: paramKind, src: rawReg))
                        if !Self.isAddressableExpr(arg.expr) {
                            recordTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType))
                        }
                        if paramKind.isSingle {
                            pushPartialTemp(boxReg, needsDrop: true)
                        }
                        return boxReg
                    }
                }
            }
        } else {
            let (valReg, valType) = try lowerExpr(arg.expr)
            if !Self.isAddressableExpr(arg.expr) && needsDropForIRType(valType) {
                recordTempOrPush(valReg, needsDrop: true)
            }
            return valReg
        }
    }

    private func lowerCallArgs(_ args: [LilaCallArg], paramTypes: [LilaType]?) throws -> [IRReg] {
        let savedPartial = activePartialTemps.count
        var result: [IRReg] = []
        result.reserveCapacity(args.count)

        for (i, arg) in args.enumerated() {
            let paramType = (paramTypes != nil && i < paramTypes!.count) ? paramTypes![i] : nil
            result.append(try lowerArgValue(arg, paramType: paramType, pushPartial: false))
        }

        popPartialTemps(downTo: savedPartial)
        return result
    }

    private func lowerStructConstructorArgs(_ args: [LilaCallArg], fields: [IRStructFieldLayout]) throws -> [IRReg] {
        let savedPartial = activePartialTemps.count
        var ordered = Array<IRReg?>(repeating: nil, count: fields.count)
        let hasLabels = args.contains { $0.label != nil }

        for (i, arg) in args.enumerated() {
            let fIdx: Int
            if hasLabels {
                guard let label = arg.label, let idx = fields.firstIndex(where: { $0.name == label }) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown struct field label '\(arg.label ?? "")'")
                }
                fIdx = idx
            } else {
                fIdx = i
            }
            ordered[fIdx] = try lowerArgValue(arg, paramType: fields[fIdx].type, pushPartial: true)
        }

        popPartialTemps(downTo: savedPartial)
        return try ordered.enumerated().map { idx, r in
            guard let r else {
                throw LilaIRLowererError.unsupportedConstruct("missing struct field '\(fields[idx].name)'")
            }
            return r
        }
    }

    private func lowerObjectInstantiation(oid: IRTypeID, args: [LilaCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let obj = lowerer.module.objects[oid]
        let objIRType: IRType = obj.isSynchronized ? .syncObjectType(oid) : .objectType(oid)

        if let initFuncID = obj.initFunc {
            var initFieldRegs: [IRReg] = []
            if obj.isIsolated {
                // Arguments are evaluated in caller's active region before entering the new region.
                let argRegs = try lowerCallArgs(args, paramTypes: obj.initParams.map(\.type))
                for _ in obj.fields {
                    let r = allocReg(type: .any)
                    emit(.loadConst(dst: r, value: .uninitialized))
                    initFieldRegs.append(r)
                }
                let objReg = allocReg(type: objIRType)
                emit(.constructIsolatedObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                let selfRef = allocReg(type: .ref(objIRType))
                emit(.refLocal(dst: selfRef, target: objReg))
                emit(.pushRegion(obj: selfRef))
                for (fIdx, f) in obj.fields.enumerated() {
                    if let defFn = f.defaultFunc {
                        let defReg = allocReg(type: f.irType)
                        emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                        let fRef = allocReg(type: .ref(f.irType))
                        emit(.refField(dst: fRef, baseRef: selfRef, fieldIndex: fIdx, autoDerefPointer: false))
                        emit(.storeRef(ref: fRef, src: defReg, dropOld: false))
                    }
                }
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
                emit(.popRegion)
                if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
                return (objReg, objIRType)
            }
            for f in obj.fields {
                if let defFn = f.defaultFunc {
                    let r = allocReg(type: f.irType)
                    emit(.callDirect(dst: r, funcID: defFn, args: []))
                    initFieldRegs.append(r)
                } else {
                    let r = allocReg(type: .any)
                    emit(.loadConst(dst: r, value: .uninitialized))
                    initFieldRegs.append(r)
                }
            }
            let argRegs = try lowerCallArgs(args, paramTypes: obj.initParams.map(\.type))
            let objReg = allocReg(type: objIRType)
            if obj.isSynchronized {
                emit(.constructSyncObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                emit(.lockMonitor(syncObj: objReg))
                heldMonitors.append(objReg)
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [objReg] + argRegs))
                heldMonitors.removeLast()
                emit(.unlockMonitor(syncObj: objReg))
            } else {
                emit(.constructObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                let selfRef = allocReg(type: .ref(objIRType))
                emit(.refLocal(dst: selfRef, target: objReg))
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
            }
            if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
            return (objReg, objIRType)
        } else {
            // Memberwise construction: evaluate args left-to-right, then fill defaults for omitted fields
            let savedPartial = activePartialTemps.count
            var ordered = Array<IRReg?>(repeating: nil, count: obj.fields.count)
            let hasLabels = args.contains { $0.label != nil }
            for (i, arg) in args.enumerated() {
                let fIdx: Int
                if hasLabels {
                    guard let label = arg.label, let idx = obj.fieldIndex(named: label) else {
                        throw LilaIRLowererError.unsupportedConstruct("unknown object field label '\(arg.label ?? "")'")
                    }
                    fIdx = idx
                } else {
                    fIdx = i
                }
                ordered[fIdx] = try lowerArgValue(arg, paramType: obj.fields[fIdx].type, pushPartial: true)
            }
            popPartialTemps(downTo: savedPartial)
            if obj.isIsolated {
                var needsDefaultFill = false
                let initialFields = try ordered.enumerated().map { idx, r -> IRReg in
                    if let r { return r }
                    guard obj.fields[idx].defaultFunc != nil else {
                        throw LilaIRLowererError.unsupportedConstruct("missing field '\(obj.fields[idx].name)' in constructor for '\(obj.name)'")
                    }
                    needsDefaultFill = true
                    let uninit = allocReg(type: .any)
                    emit(.loadConst(dst: uninit, value: .uninitialized))
                    return uninit
                }
                let objReg = allocReg(type: objIRType)
                emit(.constructIsolatedObject(dst: objReg, typeID: oid, fields: initialFields))
                if needsDefaultFill {
                    let selfRef = allocReg(type: .ref(objIRType))
                    emit(.refLocal(dst: selfRef, target: objReg))
                    emit(.pushRegion(obj: selfRef))
                    for (idx, r) in ordered.enumerated() where r == nil {
                        if let defFn = obj.fields[idx].defaultFunc {
                            let defReg = allocReg(type: obj.fields[idx].irType)
                            emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                            let fRef = allocReg(type: .ref(obj.fields[idx].irType))
                            emit(.refField(dst: fRef, baseRef: selfRef, fieldIndex: idx, autoDerefPointer: false))
                            emit(.storeRef(ref: fRef, src: defReg, dropOld: false))
                        }
                    }
                    emit(.popRegion)
                }
                if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
                return (objReg, objIRType)
            }
            let finalFields = try ordered.enumerated().map { idx, r -> IRReg in
                if let r { return r }
                if let defFn = obj.fields[idx].defaultFunc {
                    let defReg = allocReg(type: obj.fields[idx].irType)
                    emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                    return defReg
                }
                throw LilaIRLowererError.unsupportedConstruct("missing field '\(obj.fields[idx].name)' in constructor for '\(obj.name)'")
            }
            let objReg = allocReg(type: objIRType)
            if obj.isSynchronized {
                emit(.constructSyncObject(dst: objReg, typeID: oid, fields: finalFields))
            } else {
                emit(.constructObject(dst: objReg, typeID: oid, fields: finalFields))
            }
            if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
            return (objReg, objIRType)
        }
    }

    // MARK: - In-Place Mutable Reference (`Ref`) Resolution

    private func resolveMutableRef(_ expr: LilaExpr) throws -> IRReg {
        let (refReg, _, _) = try resolveMutableRefTyped(expr)
        return refReg
    }

    private func resolveMemberRef(target: LilaExpr, member: String) throws -> (refReg: IRReg, fieldLilaType: LilaType?) {
        let (baseRef, baseIRType, _) = try resolveMutableRefTypedForContainer(target)
        switch baseIRType {
        case .structType(let sid):
            let st = lowerer.module.structs[sid]
            guard let fIdx = st.fieldIndex(named: member) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown struct field '\(member)'")
            }
            let fLayout = st.fields[fIdx]
            let dst = allocReg(type: .ref(fLayout.irType))
            emit(.refField(dst: dst, baseRef: baseRef, fieldIndex: fIdx, autoDerefPointer: false))
            return (dst, fLayout.type)

        case .objectType(let oid), .syncObjectType(let oid):
            let obj = lowerer.module.objects[oid]
            guard let fIdx = obj.fieldIndex(named: member) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown object field '\(member)'")
            }
            let fLayout = obj.fields[fIdx]
            let dst = allocReg(type: .ref(fLayout.irType))
            emit(.refField(dst: dst, baseRef: baseRef, fieldIndex: fIdx, autoDerefPointer: false))
            return (dst, fLayout.type)

        default:
            throw LilaIRLowererError.unsupportedConstruct("member ref on non-aggregate type \(baseIRType.displayName)")
        }
    }

    private func resolveMutableRefTyped(
        _ expr: LilaExpr,
        allowShallowPointerDeref: Bool = true
    ) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        switch expr {
        case .selfRef:
            guard let selfReg else {
                throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct")
            }
            if let selfObjID {
                let obj = lowerer.module.objects[selfObjID]
                let selfIRType: IRType = obj.isSynchronized ? .syncObjectType(selfObjID) : .objectType(selfObjID)
                if obj.isSynchronized || !(selfMode == .mutating || selfMode == .initializing || selfMode == .deinitializing) {
                    let refReg = allocReg(type: .ref(selfIRType))
                    emit(.refLocal(dst: refReg, target: selfReg))
                    return (refReg, selfIRType, .custom(obj.name))
                }
                return (selfReg, .objectType(selfObjID), .custom(obj.name))
            } else if let selfStructID {
                let st = lowerer.module.structs[selfStructID]
                return (selfReg, .structType(selfStructID), .custom(st.name))
            } else if let selfUnionID {
                let u = lowerer.module.unions[selfUnionID]
                let refReg = allocReg(type: .ref(.unionType(selfUnionID)))
                emit(.refLocal(dst: refReg, target: selfReg))
                return (refReg, .unionType(selfUnionID), .custom(u.name))
            }
            throw LilaIRLowererError.unsupportedConstruct("invalid self ref")

        case .variable(let name):
            if let v = lookupVar(name) {
                if allowShallowPointerDeref, case .pointer(_, var pointeeIR) = v.irType {
                    var ptrValReg: IRReg
                    if v.isCaptured {
                        let r = allocReg(type: v.irType)
                        emit(.loadCell(dst: r, cell: v.reg))
                        ptrValReg = r
                    } else {
                        ptrValReg = v.reg
                    }
                    var ptrLila = v.lilaType.pointeeType
                    while case .pointer(_, let innerPt) = pointeeIR {
                        let deref = allocReg(type: pointeeIR)
                        emit(.derefPointer(dst: deref, ptr: ptrValReg))
                        ptrValReg = deref
                        pointeeIR = innerPt
                        ptrLila = ptrLila?.pointeeType
                    }
                    let refReg = allocReg(type: .ref(pointeeIR))
                    emit(.refPointer(dst: refReg, ptr: ptrValReg))
                    return (refReg, pointeeIR, ptrLila)
                }
                if v.isCaptured {
                    let refReg = allocReg(type: .ref(v.irType))
                    emit(.refCell(dst: refReg, cell: v.reg))
                    return (refReg, v.irType, v.lilaType)
                }
                let refReg = allocReg(type: .ref(v.irType))
                emit(.refLocal(dst: refReg, target: v.reg))
                return (refReg, v.irType, v.lilaType)
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                if allowShallowPointerDeref, case .pointer(_, let pointeeIR) = g.irType {
                    let ptrValReg = allocReg(type: g.irType)
                    emit(.loadGlobal(dst: ptrValReg, globalID: gid))
                    let refReg = allocReg(type: .ref(pointeeIR))
                    emit(.refPointer(dst: refReg, ptr: ptrValReg))
                    return (refReg, pointeeIR, g.type.pointeeType)
                }
                let refReg = allocReg(type: .ref(g.irType))
                emit(.refGlobal(dst: refReg, globalID: gid))
                return (refReg, g.irType, g.type)
            }
            throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)' in mutable ref")

        case .memberAccess(let inner, let member):
            // Note: outer container may be read-only if `member` itself is a mutable pointer (shallow mutability).
            // Or if outer container is a `synchronized object`, we still get a ref to it!
            let (parentRef, parentIRType, _) = try resolveMutableRefTypedForContainer(inner)
            switch parentIRType {
            case .structType(let sid):
                let st = lowerer.module.structs[sid]
                guard let fIdx = st.fieldIndex(named: member) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown struct field '\(member)'")
                }
                let fLayout = st.fields[fIdx]
                if allowShallowPointerDeref, case .pointer(_, let pointeeIR) = fLayout.irType {
                    let dst = allocReg(type: .ref(pointeeIR))
                    emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fIdx, autoDerefPointer: true))
                    return (dst, pointeeIR, fLayout.type.pointeeType)
                }
                let dst = allocReg(type: .ref(fLayout.irType))
                emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fIdx, autoDerefPointer: false))
                return (dst, fLayout.irType, fLayout.type)

            case .objectType(let oid), .syncObjectType(let oid):
                let obj = lowerer.module.objects[oid]
                guard let fIdx = obj.fieldIndex(named: member) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown object field '\(member)'")
                }
                let fLayout = obj.fields[fIdx]
                if allowShallowPointerDeref, case .pointer(_, let pointeeIR) = fLayout.irType {
                    let dst = allocReg(type: .ref(pointeeIR))
                    emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fIdx, autoDerefPointer: true))
                    return (dst, pointeeIR, fLayout.type.pointeeType)
                }
                let dst = allocReg(type: .ref(fLayout.irType))
                emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fIdx, autoDerefPointer: false))
                return (dst, fLayout.irType, fLayout.type)

            default:
                throw LilaIRLowererError.unsupportedConstruct("member ref on non-aggregate \(parentIRType.displayName)")
            }

        default:
            if isPointerTypedExpr(expr) {
                let (rawPtrReg, rawPtrIR) = try lowerExpr(expr, recordIfTemp: true)
                var curReg = rawPtrReg
                var curIR = rawPtrIR
                while case .pointer(_, let inner) = curIR, case .pointer = inner {
                    let deref = allocReg(type: inner)
                    emit(.derefPointer(dst: deref, ptr: curReg))
                    curReg = deref
                    curIR = inner
                }
                guard case .pointer(_, let pointeeIR) = curIR else {
                    throw LilaIRLowererError.unsupportedConstruct("expected pointer in mutable ref")
                }
                let refReg = allocReg(type: .ref(pointeeIR))
                emit(.refPointer(dst: refReg, ptr: curReg))
                return (refReg, pointeeIR, exprLilaType(expr)?.pointeeType)
            }
            throw LilaIRLowererError.unsupportedConstruct("cannot take mutable reference to non-addressable expression")
        }
    }

    private func resolveMutableRefTypedForContainer(_ expr: LilaExpr) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        if Self.isAddressableExpr(expr) {
            return try resolveMutableRefTyped(expr, allowShallowPointerDeref: true)
        }
        let (valReg, valType) = try lowerExpr(expr, recordIfTemp: true)
        if case .pointer(_, let pointeeIR) = valType {
            let refReg = allocReg(type: .ref(pointeeIR))
            emit(.refPointer(dst: refReg, ptr: valReg))
            return (refReg, pointeeIR, nil)
        }
        let refReg = allocReg(type: .ref(valType))
        emit(.refLocal(dst: refReg, target: valReg))
        return (refReg, valType, nil)
    }

    // MARK: - Helpers

    private static func isAddressableExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .variable, .selfRef:
            return true
        case .memberAccess(let inner, _):
            return isAddressableExpr(inner)
        default:
            return false
        }
    }

    private func exprLilaType(_ expr: LilaExpr) -> LilaType? {
        switch expr {
        case .variable(let name):
            if let v = lookupVar(name) { return v.lilaType }
            if let gid = lowerer.module.globalIDByName[name] { return lowerer.module.globals[gid].type }
            return nil
        case .selfRef:
            if let sid = selfStructID { return .custom(lowerer.module.structs[sid].name) }
            if let oid = selfObjID { return .custom(lowerer.module.objects[oid].name) }
            return nil
        case .memberAccess(let inner, let member):
            guard var target = exprLilaType(inner) else { return nil }
            while let pt = target.pointeeType { target = pt }
            if case .localComposite(let innerLocal) = target { target = innerLocal }
            if case .custom(let typeName) = target {
                if let oid = lowerer.module.objectIDByName[typeName],
                   let idx = lowerer.module.objects[oid].fieldIndex(named: member) {
                    return lowerer.module.objects[oid].fields[idx].type
                }
                if let sid = lowerer.module.structIDByName[typeName],
                   let idx = lowerer.module.structs[sid].fieldIndex(named: member) {
                    return lowerer.module.structs[sid].fields[idx].type
                }
            }
            return nil
        case .intrinsicCall(let name, let typeArgs, _):
            guard let elem = typeArgs.first else { return nil }
            switch name {
            case "__bufAt":
                return .pointer(.local(isMutable: false), elem)
            case "__bufAtMut":
                return .pointer(.local(isMutable: true), elem)
            case "__bufMutDup":
                return .pointer(.local(isMutable: true), .buffer(elem))
            case "__bufEmpty":
                return .pointer(.local(isMutable: false), .buffer(elem))
            default:
                return nil
            }
        case .call(let name, _):
            if let fid = lowerer.module.funcIDByName[name] {
                return lowerer.module.functions[fid].returnType
            }
            return nil
        case .methodCall(let targetExpr, let methodName, _):
            guard var target = exprLilaType(targetExpr) else { return nil }
            while let pt = target.pointeeType { target = pt }
            if case .localComposite(let innerLocal) = target { target = innerLocal }
            if case .custom(let typeName) = target {
                if let oid = lowerer.module.objectIDByName[typeName],
                   let methodEntry = lowerer.module.objects[oid].methods[methodName] {
                    return methodEntry.returnType
                }
                if let uid = lowerer.module.unionIDByName[typeName],
                   let methodEntry = lowerer.module.unions[uid].methods[methodName] {
                    return methodEntry.returnType
                }
            }
            return nil
        case .allocPointer(let kind, _), .convertPointer(let kind, _):
            return .pointer(kind, .void)
        default:
            return nil
        }
    }

    private func isPointerTypedExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .allocPointer, .convertPointer:
            return true
        default:
            return exprLilaType(expr)?.isPointer ?? false
        }
    }

    private func needsDropForIRType(_ irType: IRType) -> Bool {
        switch irType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .function, .reflectDescriptor, .invocationInfo, .ref, .captureCell, .syncObjectType:
            return false
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle:
            return true
        case .buffer(let elem):
            return needsDropForIRType(elem)
        case .structType(let sid):
            return lowerer.module.structs[sid].needsDrop
        case .objectType(let oid):
            return lowerer.module.objects[oid].needsDrop
        case .unionType(let uid):
            return lowerer.module.unions[uid].needsDrop
        case .any:
            return true
        }
    }

    private func inferFunctionSignature(of expr: LilaExpr) -> (params: [LilaType], ret: LilaType)? {
        switch expr {
        case .loweredClosure(_, _, _, let params, let ret, _):
            return (params.map(\.type), ret)
        case .allocPointer(_, let inner), .convertPointer(_, let inner), .take(let inner), .mutBorrow(let inner):
            return inferFunctionSignature(of: inner)
        case .functionRef(let canon):
            if let fid = lowerer.module.funcIDByName[canon] {
                let fn = lowerer.module.functions[fid]
                return (fn.params.map(\.lilaType), fn.returnType)
            }
            return nil
        case .variable(let name):
            if let nested = lookupNestedFunc(name) {
                let fn = lowerer.module.functions[nested.funcID]
                return (fn.params.map(\.lilaType), fn.returnType)
            }
            if let v = lookupVar(name) {
                let base = v.lilaType.pointeeType ?? v.lilaType
                if case .function(let pTypes, let rType, _, _) = base {
                    return (pTypes, rType)
                }
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let base = g.type.pointeeType ?? g.type
                if case .function(let pTypes, let rType, _, _) = base {
                    return (pTypes, rType)
                }
            }
            return nil
        default:
            return nil
        }
    }

    private func inferLilaType(from irType: IRType) -> LilaType {
        switch irType {
        case .int8: return .int8
        case .int16: return .int16
        case .int32: return .int32
        case .int64: return .int64
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .float32: return .float32
        case .float64: return .float64
        case .string: return .string
        case .bool: return .bool
        case .void: return .void
        case .structType(let sid): return .custom(lowerer.module.structs[sid].name)
        case .objectType(let oid), .syncObjectType(let oid): return .custom(lowerer.module.objects[oid].name)
        case .unionType(let uid): return .custom(lowerer.module.unions[uid].name)
        case .buffer(let e): return .buffer(inferLilaType(from: e))
        case .pointer(let k, let p): return .pointer(k, inferLilaType(from: p))
        case .function: return .function(params: [], returnType: .void)
        case .invocation: return .invocation(returnType: .void)
        case .threadHandle: return .threadHandle(returnType: .void)
        case .reflectDescriptor(let r): return .reflectDescriptor(r)
        case .invocationInfo, .ref, .captureCell, .any: return .void
        }
    }

    private func typedOneConstant(for irType: IRType) -> IRConst {
        switch irType {
        case .int8: return .int8(1)
        case .int16: return .int16(1)
        case .int32: return .int32(1)
        case .int64: return .int64(1)
        case .uint8: return .uint8(1)
        case .uint16: return .uint16(1)
        case .uint32: return .uint32(1)
        case .uint64: return .uint64(1)
        default: return .int64(1)
        }
    }
}
