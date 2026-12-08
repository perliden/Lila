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
    var structASTDecls: [String: (fields: [LilaStructField], deinitBody: [LilaStmt]?)] = [:]
    var objectASTDecls: [String: (
        isSynchronized: Bool,
        isIsolated: Bool,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitBody: [LilaStmt]?,
        methods: [LilaObjectMethod]
    )] = [:]

    enum PendingInit {
        case global(id: IRGlobalID, name: String, type: LilaType, expr: LilaExpr)
        case fieldDefault(funcID: IRFuncID, type: LilaType, expr: LilaExpr)
    }

    struct PendingFuncBody {
        let funcID: IRFuncID
        let params: [LilaParam]
        let body: [LilaStmt]
        let selfContext: SelfContext?
        let comptimeInvParams: [String: InvocationDescriptor]
    }

    // Pending bodies to lower after all declarations are registered
    var pendingFuncBodies: [PendingFuncBody] = []
    var pendingGlobalInits: [PendingInit] = []

    // Comptime-only metadata (when lowering for comptime VM)
    let specializedInvocationParams: [String: [String: InvocationDescriptor]]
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

    func registerBuiltInReflectUnions() {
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
            structASTDecls: structASTDecls,
            objectASTDecls: objectASTDecls
        )
    }

    public func restore(_ snap: Snapshot) {
        self.module = snap.module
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
                selfContext: nil,
                captures: [],
                comptimeInvParams: [:]
            )
            _ = try builder.lowerInteractiveBody(execStmts, initGlobalIDs: newGlobalIDs)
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
            selfContext: nil,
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
            selfContext: nil,
            captures: [],
            comptimeInvParams: invParams
        )
        try builder.lowerExprReturnBody(expr)
        return funcID
    }

    // MARK: - Registration Pass

    func registerTopLevelAndNestedTypes(in statements: [LilaStmt], includeTopLevelFunctions: Bool) throws {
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

                case .letDecl(_, let name, let type, let valueExpr):
                    registerGlobal(name: name, type: type, valueExpr: valueExpr, isMutable: false)

                case .varDecl(let name, let type, let valueExpr):
                    registerGlobal(name: name, type: type, valueExpr: valueExpr, isMutable: true)

                default:
                    break
                }
            }
        }
    }

    private func registerGlobal(name: String, type: LilaType?, valueExpr: LilaExpr, isMutable: Bool) {
        guard module.globalIDByName[name] == nil else { return }
        let gType = type ?? inferExprType(valueExpr)
        let gid = module.globals.count
        module.globals.append(IRGlobal(
            id: gid,
            name: name,
            type: gType,
            irType: module.lowerType(gType),
            isMutable: isMutable,
            initFunc: nil
        ))
        module.globalIDByName[name] = gid
        module.globalInitOrder.append(gid)
        pendingGlobalInits.append(.global(id: gid, name: name, type: gType, expr: valueExpr))
    }

    func scanAndRegisterTypeSkeletons(in stmts: [LilaStmt]) {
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
            case .whileLoop(_, let body), .forLoop(_, _, _, let body),
                 .forRangeLoop(_, _, _, _, let body), .comptimeBlock(let body), .block(let body):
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

    func scanAndRegisterTypeSkeletons(in expr: LilaExpr) {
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
        case .arrayLiteral(let es), .unopenedArrayLiteral(let es),
             .constructBuffer(let es, _), .intrinsicCall(_, _, let es),
             .reflectCall(_, _, let es), .createInvocation(_, let es, _):
            for e in es { scanAndRegisterTypeSkeletons(in: e) }
        case .constructObjectDirect(_, let fields):
            for f in fields { scanAndRegisterTypeSkeletons(in: f.expr) }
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

    var pendingUnionDefs: [(id: IRTypeID, name: String, variants: [LilaUnionVariant], methods: [LilaObjectMethod])] = []

    func populateRegisteredTypes() throws {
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
                pendingFuncBodies.append(PendingFuncBody(
                    funcID: fid,
                    params: [],
                    body: deinitBody,
                    selfContext: SelfContext(mode: .deinitializing, target: .struct(sid)),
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
                    isPure: method.annotations.isPure,
                    annotations: method.annotations
                )
                module.unions[uid].methods[method.name] = IRMethodEntry(
                    name: method.name,
                    funcID: fid,
                    isMutating: false,
                    visibility: method.visibility,
                    params: method.params,
                    returnType: method.returnType
                )
                pendingFuncBodies.append(PendingFuncBody(
                    funcID: fid,
                    params: method.params,
                    body: method.body,
                    selfContext: SelfContext(mode: .readOnly, target: .union(uid)),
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
            for f in def.fields {
                var defaultFnID: IRFuncID? = nil
                if let defExpr = f.defaultValue {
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
                    pendingGlobalInits.append(.fieldDefault(funcID: fid, type: f.type, expr: defExpr))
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
                    annotations: initDef.annotations,
                    isSynchronizedMethod: def.isSynchronized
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
                pendingFuncBodies.append(PendingFuncBody(
                    funcID: fid,
                    params: [],
                    body: deinitBody,
                    selfContext: SelfContext(mode: .deinitializing, target: .object(oid)),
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
                    annotations: method.annotations,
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
                pendingFuncBodies.append(PendingFuncBody(
                    funcID: fid,
                    params: method.params,
                    body: method.body,
                    selfContext: SelfContext(mode: method.isMutating ? .mutating : .readOnly, target: .object(oid)),
                    comptimeInvParams: specializedInvocationParams[canonicalMethodName] ?? [:]
                ))
            }
        }
    }

    func recomputeNeedsDrop() {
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

    func lowerAllPending() throws {
        while !pendingGlobalInits.isEmpty || !pendingFuncBodies.isEmpty {
            let globalsToLower = pendingGlobalInits
            pendingGlobalInits.removeAll()
            for initItem in globalsToLower {
                let fid: IRFuncID
                let initType: LilaType
                let initExpr: LilaExpr
                switch initItem {
                case .global(let gid, let name, let type, let expr):
                    let initName = "__global_init_\(name)"
                    fid = allocateFunctionStub(
                        name: initName,
                        displayName: initName,
                        params: [],
                        returnType: type,
                        returnIRType: module.lowerType(type),
                        effects: .all,
                        isPure: false
                    )
                    module.globals[gid].initFunc = fid
                    initType = type
                    initExpr = expr
                case .fieldDefault(let defaultFuncID, let type, let expr):
                    fid = defaultFuncID
                    initType = type
                    initExpr = expr
                }
                let builder = FunctionLowerer(
                    lowerer: self,
                    funcID: fid,
                    params: [],
                    returnType: initType,
                    returnIRType: module.lowerType(initType),
                    selfContext: nil,
                    captures: [],
                    comptimeInvParams: [:]
                )
                try builder.lowerExprReturnBody(initExpr)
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
                    selfContext: item.selfContext,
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
        annotations: LilaAnnotations = .empty,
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
            annotations: annotations,
            captureCount: captureCount,
            isSynchronizedMethod: isSynchronizedMethod,
            isComptimeOnly: isComptimeOnly
        ))
        return id
    }

    static func isDivergingExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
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

    func inferExprType(_ expr: LilaExpr) -> LilaType {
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
                if let v = arm.valueExpr, !Self.isDivergingExpr(v) {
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

