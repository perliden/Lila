// FunctionLowerer.swift
//
// Core `FunctionLowerer` class definition, IR builder state/registers/blocks,
// function prologue/epilogue setup, and lexical scope & temporary management.

import Foundation

// MARK: - Single Function Lowerer

struct SelfContext {
    enum Target {
        case object(IRTypeID)
        case `struct`(IRTypeID)
        case union(IRTypeID)
    }

    let mode: LilaSelfMode
    let target: Target
}

final class FunctionLowerer {
    unowned let lowerer: LilaIRLowerer
    let funcID: IRFuncID
    private let params: [LilaParam]
    let returnType: LilaType
    let selfContext: SelfContext?
    private let captures: [CaptureDescriptor]
    private let comptimeInvParams: [String: InvocationDescriptor]
    private let selfClosureName: String?

    private var blocks: [IRBasicBlock] = []
    private var blockTerminated: [Bool] = []
    private var blockInstructionSpans: [[SourceSpan?]] = []
    private var blockTerminatorSpans: [SourceSpan?] = []
    var currentSourceSpan: SourceSpan? = nil
    private var currentBlockID: IRBlockID = 0
    var currentBlockIndex: IRBlockID { currentBlockID }
    private var locals: [IRLocal] = []
    private var paramRegs: [IRReg] = []
    var selfReg: IRReg? = nil
    var captureRegByKey: [CaptureKey: IRReg] = [:]

    enum DropFlagNeed {
        case alwaysLive
        case alwaysMovedTopOfScope
        case needsFlag
    }

    // Scope & Cleanup tracking
    struct VarSlot {
        let name: String
        let lilaType: LilaType
        let irType: IRType
        let reg: IRReg
        let moveFlagReg: IRReg?
        let isCaptured: Bool
        var needsDrop: Bool
        var hasDropGuard: Bool = false
        var guardPopped: Bool = false
    }

    private var dropFlagNeeds: [String: DropFlagNeed] = [:]

    struct NestedFuncBinding {
        let reg: IRReg
        let funcID: IRFuncID
        /// Capture-cell registers baked into this nested function's closure at declaration time.
        let captureRegs: [IRReg]
    }

    struct ScopeFrame {
        let id: Int
        var vars: [VarSlot] = []
        var nestedFuncs: [String: NestedFuncBinding] = [:]
    }

    enum LexicalBinding {
        case variable(VarSlot)
        case nestedFunc(NestedFuncBinding)
    }

    struct LoopContext {
        let scopeDepthAtEntry: Int
        let continueBlock: IRBlockID
        let breakBlock: IRBlockID
    }

    var scopeStack: [ScopeFrame] = []
    private var nextScopeID: Int = 1
    var loopStack: [LoopContext] = []
    struct TempRecord {
        let reg: IRReg
        let conditionFlag: IRReg?
    }
    private var stmtTempStack: [[TempRecord]] = []
    var activePartialTemps: [IRReg] = []
    var callArgTempCollector: [IRReg]? = nil
    var callArgOwnedTempCollector: [IRReg]? = nil
    /// Set while lowering a callee-scoped default argument expression so caller
    /// local variables never shadow callee-scope globals or functions.
    var isLoweringDefaultArg: Bool = false
    /// Registers whose values point into a materialized temporary-buffer ref;
    /// they must not escape the statement that owns the materialized temp.
    var tempBufferBackedRegs: Set<IRReg> = []
    var heldMonitors: [IRReg] = []
    var capturedKeys: Set<CaptureKey> = []
    var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
    var nextNestedFuncIndex: Int = 0
    /// Per-field initialization flags for droppable object fields without a default
    /// initializer, allocated only while lowering an object `init` body. True means the
    /// field holds a live value that must be dropped before a subsequent store.
    var objectInitFieldFlags: [String: IRReg] = [:]

    // Register allocator
    func allocReg(name: String = "", type: IRType, needsDrop: Bool = false, isMoveFlag: Bool = false) -> IRReg {
        let r = locals.count
        locals.append(IRLocal(reg: r, name: name, type: type, needsDrop: needsDrop, isMoveFlag: isMoveFlag))
        return r
    }

    @discardableResult
    func newBlock(label: String) -> IRBlockID {
        let id = blocks.count
        blocks.append(IRBasicBlock(id: id, label: label, terminator: .unreachable))
        blockTerminated.append(false)
        blockInstructionSpans.append([])
        blockTerminatorSpans.append(nil)
        return id
    }

    func switchToBlock(_ id: IRBlockID) {
        currentBlockID = id
    }

    func emit(_ inst: IRInst) {
        blocks[currentBlockID].instructions.append(inst)
        blockInstructionSpans[currentBlockID].append(currentSourceSpan)
    }

    func terminate(_ term: IRTerminator) {
        blocks[currentBlockID].terminator = term
        blockTerminated[currentBlockID] = true
        blockTerminatorSpans[currentBlockID] = currentSourceSpan
    }

    /// Tracks explicit termination separately from the IR `.unreachable` terminator because
    /// fresh blocks also start with `.unreachable` before lowering emits their terminator.
    var isCurrentBlockTerminated: Bool {
        blockTerminated[currentBlockID]
    }

    init(
        lowerer: LilaIRLowerer,
        funcID: IRFuncID,
        params: [LilaParam],
        returnType: LilaType,
        selfContext: SelfContext? = nil,
        captures: [CaptureDescriptor],
        comptimeInvParams: [String: InvocationDescriptor],
        selfClosureName: String? = nil
    ) {
        self.lowerer = lowerer
        self.funcID = funcID
        self.params = params
        self.returnType = returnType
        self.selfContext = selfContext
        self.captures = captures
        self.comptimeInvParams = comptimeInvParams
        self.selfClosureName = selfClosureName
        _ = newBlock(label: "entry")
    }

    // MARK: - Body Lowering Entry Points

    func lowerFunctionBody(_ body: [LoweredStmt]) throws {
        try setupPrologue(body: body)
        try lowerStatements(body)
        if !isCurrentBlockTerminated {
            emitCleanupAllScopes(excludingReg: nil)
            if returnType == .void {
                emitVoidReturn()
            } else {
                terminate(.returnValue(nil))
            }
        }
        finish()
    }

    func lowerExprReturnBody(_ expr: LoweredExpr) throws {
        try setupPrologue(body: [])
        pushTempFrame()
        let (valReg, _) = try lowerExpr(expr)
        flushCurrentTempFrame(excludingReg: valReg)
        emitCleanupAllScopes(excludingReg: valReg)
        terminate(.returnValue(valReg))
        finish()
    }

    func lowerInteractiveBody(_ stmts: [LoweredStmt], initGlobalIDs: [IRGlobalID] = []) throws {
        try setupPrologue(body: stmts)
        var initializedGroups = Set<Int>()
        for gid in initGlobalIDs {
            let global = lowerer.module.globals[gid]
            guard let initFn = global.initFunc else { continue }
            if let groupID = global.initGroupID {
                guard !initializedGroups.contains(groupID) else { continue }
                initializedGroups.insert(groupID)
                let dummyReg = allocReg(type: .void)
                emit(.callDirect(dst: dummyReg, funcID: initFn, args: []))
                continue
            }
            let valReg = allocReg(type: global.irType)
            emit(.callDirect(dst: valReg, funcID: initFn, args: []))
            emit(.storeGlobal(globalID: gid, src: valReg))
        }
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
                emitVoidReturn()
            }
        }
        finish()
    }

    func finish() {
        var fn = lowerer.module.functions[funcID]
        fn.paramRegs = (selfReg.map { [$0] } ?? []) + paramRegs
        fn.locals = locals
        fn.blocks = blocks
        fn.refreshMonitorUnwind()
        lowerer.module.functions[funcID] = fn
        lowerer.module.functionSourceSpans[funcID] = IRFunctionSourceSpans(
            instructionSpans: blockInstructionSpans,
            terminatorSpans: blockTerminatorSpans
        )
    }

    func setupPrologue(body: [LoweredStmt]) throws {
        let analysis = try CaptureAnalyzer.analyze(params: params, scopeNamespace: funcID, body: body)
        self.capturedKeys = analysis.capturedKeys
        self.capturesByNestedFuncIndex = analysis.capturesByNestedFuncIndex

        var paramScope = ScopeFrame(id: allocateScopeID())
        setupSelfRegister()
        setupObjectInitFieldFlags()
        let selfNeedsDrop: Bool = {
            guard selfContext?.mode == .consuming, let sReg = selfReg else { return false }
            return needsDropForIRType(localType(sReg))
        }()
        let fnParams = lowerer.module.functions[funcID].params
        let paramOffset = (selfReg != nil) ? 1 : 0
        var initialDroppable: [String] = []
        if selfNeedsDrop {
            initialDroppable.append("self")
        }
        for (idx, p) in params.enumerated() {
            let passMode: IRParamPassMode = fnParams.indices.contains(paramOffset + idx)
                ? fnParams[paramOffset + idx].passMode
                : lowerer.module.paramPassMode(for: p)
            if comptimeInvParams[p.name] == nil,
               passMode.calleeOwnsParameter,
               lowerer.module.typeNeedsDrop(p.type) {
                initialDroppable.append(p.name)
            }
        }
        self.dropFlagNeeds = analyzeDropFlagNeeds(body: body, initialDroppable: initialDroppable)

        if selfContext?.mode == .consuming, let sReg = selfReg {
            let sIRType = localType(sReg)
            let sLilaType = fnParams.first?.type.toLilaType() ?? .void
            let flagReg: IRReg?
            let hasGuard: Bool
            if selfNeedsDrop {
                let need = dropFlagNeeds["self"] ?? .needsFlag
                switch need {
                case .alwaysLive, .alwaysMovedTopOfScope:
                    flagReg = nil
                    emit(.pushDropGuard(reg: sReg))
                case .needsFlag:
                    let f = emitMoveFlag(name: "self")
                    flagReg = f
                    emit(.pushConditionalDropGuard(reg: sReg, flag: f))
                }
                hasGuard = true
            } else {
                flagReg = nil
                hasGuard = false
            }
            paramScope.vars.append(VarSlot(
                name: "self",
                lilaType: sLilaType,
                irType: sIRType,
                reg: sReg,
                moveFlagReg: flagReg,
                isCaptured: false,
                needsDrop: selfNeedsDrop,
                hasDropGuard: hasGuard
            ))
        }

        try setupCapturePrologue(into: &paramScope)
        try setupParamPrologue(into: &paramScope)
        setupComptimeInvParams(into: &paramScope)
        scopeStack.append(paramScope)
    }

    private func setupSelfRegister() {
        guard let selfContext else { return }
        switch selfContext.target {
        case .object(let selfObjID):
            let objLayout = lowerer.module.objects[selfObjID]
            let sType: IRType
            if objLayout.isSynchronized {
                sType = selfContext.mode == .deinitializing
                    ? .ref(.syncObjectType(selfObjID))
                    : .syncObjectType(selfObjID)
            } else if selfContext.mode != .readOnly && selfContext.mode != .consuming {
                sType = .ref(.objectType(selfObjID))
            } else {
                sType = .objectType(selfObjID)
            }
            selfReg = allocReg(name: "self", type: sType)
        case .struct(let selfStructID):
            selfReg = allocReg(name: "self", type: .ref(.structType(selfStructID)))
        case .union(let selfUnionID):
            let selfType: IRType = selfContext.mode == .mutating
                ? .ref(.unionType(selfUnionID))
                : .unionType(selfUnionID)
            selfReg = allocReg(name: "self", type: selfType)
        }
    }

    private func setupObjectInitFieldFlags() {
        guard let selfContext,
              selfContext.mode == .initializing,
              case .object(let oid) = selfContext.target,
              lowerer.module.objects.indices.contains(oid) else {
            return
        }
        for field in lowerer.module.objects[oid].fields
        where field.defaultFunc == nil && lowerer.module.typeNeedsDrop(field.irType) {
            let flag = allocReg(name: "$init_field_\(field.name)_initialized", type: .bool)
            emit(.loadConst(dst: flag, value: .bool(false)))
            objectInitFieldFlags[field.name] = flag
        }
    }

    private func setupCapturePrologue(into paramScope: inout ScopeFrame) throws {
        var loadedCapRegs: [IRReg] = []
        loadedCapRegs.reserveCapacity(captures.count)
        for (idx, cap) in captures.enumerated() {
            let capIR = try lowerer.module.lowerType(cap.lilaType)
            let cReg = allocReg(name: "cap_\(cap.key.name)", type: .captureCell(capIR))
            emit(.loadCapture(dst: cReg, index: idx))
            loadedCapRegs.append(cReg)
            captureRegByKey[cap.key] = cReg
            paramScope.vars.append(VarSlot(
                name: cap.key.name,
                lilaType: cap.lilaType,
                irType: capIR,
                reg: cReg,
                moveFlagReg: nil,
                isCaptured: true,
                needsDrop: false
            ))
        }
        if let selfClosureName {
            let selfFnType = functionIRType(for: funcID)
            let selfFnReg = allocReg(name: selfClosureName, type: selfFnType)
            emit(.makeClosure(dst: selfFnReg, funcID: funcID, captures: loadedCapRegs))
            paramScope.nestedFuncs[selfClosureName] = NestedFuncBinding(
                reg: selfFnReg,
                funcID: funcID,
                captureRegs: loadedCapRegs
            )
        }
    }

    private func setupParamPrologue(into paramScope: inout ScopeFrame) throws {
        let fnParams = lowerer.module.functions[funcID].params
        let paramOffset = (selfReg != nil) ? 1 : 0
        let onceClosureStructID: IRTypeID? = {
            let fnName = lowerer.module.functions[funcID].name
            guard fnName.hasSuffix(".__call") else { return nil }
            let structName = String(fnName.dropLast(".__call".count))
            guard let sid = lowerer.module.structIDByName[structName],
                  let target = lowerer.module.structs[sid].callableTarget,
                  target.funcID == funcID,
                  target.tier == .once,
                  target.takesSelf else {
                return nil
            }
            return sid
        }()
        for (idx, p) in params.enumerated() {
            let irT = try lowerer.module.lowerType(p.type)
            let pReg = allocReg(name: p.name, type: irT)
            paramRegs.append(pReg)

            // If this param is captured by a nested function, box it into a capture cell.
            // Params live in the depth-1 parameter scope frame, matching `CaptureVisitor`.
            let capKey = CaptureKey(scopeNamespace: funcID, scopeID: paramScope.id, scopeDepth: 1, name: p.name)
            let isCap = capturedKeys.contains(capKey)
            let storageReg: IRReg
            if isCap {
                let cellReg = allocReg(name: "\(p.name)_cell", type: .captureCell(irT))
                emit(.allocCell(dst: cellReg, initial: pReg))
                storageReg = cellReg
            } else {
                storageReg = pReg
            }

            let isSuppressedOnceSelf = (onceClosureStructID != nil && idx == 0)
            let passMode: IRParamPassMode = fnParams.indices.contains(paramOffset + idx)
                ? fnParams[paramOffset + idx].passMode
                : lowerer.module.paramPassMode(for: p)
            let isComptimeInv = comptimeInvParams[p.name] != nil
            let needsDrop = !isSuppressedOnceSelf && !isCap && !isComptimeInv && passMode.calleeOwnsParameter && lowerer.module.typeNeedsDrop(p.type)
            let flagReg: IRReg?
            let hasGuard: Bool
            if needsDrop {
                let need = dropFlagNeeds[p.name] ?? .needsFlag
                switch need {
                case .alwaysLive, .alwaysMovedTopOfScope:
                    flagReg = nil
                    emit(.pushDropGuard(reg: storageReg))
                case .needsFlag:
                    let f = emitMoveFlag(name: p.name)
                    flagReg = f
                    emit(.pushConditionalDropGuard(reg: storageReg, flag: f))
                }
                hasGuard = true
            } else {
                flagReg = nil
                hasGuard = false
            }
            paramScope.vars.append(VarSlot(
                name: p.name,
                lilaType: p.type,
                irType: irT,
                reg: storageReg,
                moveFlagReg: flagReg,
                isCaptured: isCap,
                needsDrop: needsDrop,
                hasDropGuard: hasGuard
            ))
            if isSuppressedOnceSelf, let sid = onceClosureStructID {
                try unpackOnceClosureSelfPrologue(structID: sid, selfParamReg: pReg, into: &paramScope)
            }
        }
    }

    private func unpackOnceClosureSelfPrologue(
        structID: IRTypeID,
        selfParamReg: IRReg,
        into paramScope: inout ScopeFrame
    ) throws {
        let fields = lowerer.module.structs[structID].fields
        for (fieldIndex, field) in fields.enumerated() {
            let fieldLilaType = field.type.toLilaType()
            let fieldIRType = field.irType
            let fReg = allocReg(name: field.name, type: fieldIRType)
            emit(.getField(dst: fReg, target: selfParamReg, fieldIndex: fieldIndex))
            let fieldNeedsDrop = lowerer.module.typeNeedsDrop(fieldLilaType)
            let flagReg: IRReg?
            let hasGuard: Bool
            if fieldNeedsDrop {
                let f = emitMoveFlag(name: field.name)
                flagReg = f
                emit(.pushConditionalDropGuard(reg: fReg, flag: f))
                hasGuard = true
            } else {
                flagReg = nil
                hasGuard = false
            }
            paramScope.vars.append(VarSlot(
                name: field.name,
                lilaType: fieldLilaType,
                irType: fieldIRType,
                reg: fReg,
                moveFlagReg: flagReg,
                isCaptured: false,
                needsDrop: fieldNeedsDrop,
                hasDropGuard: hasGuard
            ))
        }
    }

    /// Classifies droppable bindings as `.alwaysLive` (0 flags), `.alwaysMovedTopOfScope`
    /// (0 flags, guard popped at move), or `.needsFlag` (stack bool drop flag).
    private func analyzeDropFlagNeeds(
        body: [LoweredStmt],
        initialDroppable: [String]
    ) -> [String: DropFlagNeed] {
        var declCount: [String: Int] = [:]
        var moveCount: [String: Int] = [:]
        var unsafeMove: Set<String> = []
        var reassigned: Set<String> = []
        var topLevelStack: [String] = []
        var cleanTopLevelMoves: Set<String> = []
        var sawTerminatorAtTop = false

        for name in initialDroppable {
            declCount[name, default: 0] += 1
            topLevelStack.append(name)
        }

        func recordMove(_ name: String, canPopTop: Bool) {
            moveCount[name, default: 0] += 1
            if canPopTop && !sawTerminatorAtTop && moveCount[name] == 1 && declCount[name] == 1
                && !reassigned.contains(name) && topLevelStack.last == name {
                topLevelStack.removeLast()
                cleanTopLevelMoves.insert(name)
            } else {
                unsafeMove.insert(name)
            }
        }

        func recordPatternNames(_ pat: LilaPattern, inTopLevel: Bool) {
            switch pat {
            case .binding(let n), .mutableBinding(let n), .identifier(let n):
                declCount[n, default: 0] += 1
                if inTopLevel {
                    topLevelStack.append(n)
                }
            case .variant(_, _, let subs), .tuple(let subs):
                for sub in subs { recordPatternNames(sub, inTopLevel: inTopLevel) }
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            }
        }

        func walkExpr(_ expr: LoweredExpr, allowCleanMove: Bool) {
            switch expr.kind {
            case .take(let inner):
                if case .variable(let name) = inner.kind {
                    recordMove(name, canPopTop: allowCleanMove)
                } else if case .selfRef = inner.kind {
                    recordMove("self", canPopTop: allowCleanMove)
                } else {
                    walkExpr(inner, allowCleanMove: false)
                }
            case .createInvocation(_, let args, let movedVars, _):
                for a in args { walkExpr(a, allowCleanMove: false) }
                for m in movedVars { recordMove(m.varName, canPopTop: false) }
            case .call(_, let args), .constructUnion(_, _, let args):
                for (i, a) in args.enumerated() {
                    walkExpr(a.expr, allowCleanMove: allowCleanMove && i == 0 && args.count == 1)
                }
            case .methodCall(let target, _, let args):
                walkExpr(target, allowCleanMove: allowCleanMove && args.isEmpty)
                for a in args { walkExpr(a.expr, allowCleanMove: false) }
            case .callValue(let callee, let args):
                walkExpr(callee, allowCleanMove: false)
                for a in args { walkExpr(a.expr, allowCleanMove: false) }
            case .numericConvert(_, let inner), .unary(_, let inner), .memberAccess(let inner, _),
                 .comptimeExpr(let inner), .compileError(let inner), .mutBorrow(let inner),
                 .allocPointer(_, let inner), .convertPointer(_, let inner), .tryExpr(let inner, _),
                 .optionalTake(let inner, _):
                walkExpr(inner, allowCleanMove: allowCleanMove)
            case .binary(_, let lhs, let rhs):
                walkExpr(lhs, allowCleanMove: false)
                walkExpr(rhs, allowCleanMove: false)
            case .intrinsicCall(_, _, let args), .reflectCall(_, _, let args):
                for a in args { walkExpr(a, allowCleanMove: false) }
            case .constructBuffer(let elems, _), .constructTuple(_, let elems):
                for e in elems { walkExpr(e, allowCleanMove: false) }
            case .constructObjectDirect(_, let fields):
                for f in fields { walkExpr(f.expr, allowCleanMove: false) }
            case .loweredClosure(_, _, let captures, _, _, let closBody):
                for c in captures { walkExpr(c.initExpr, allowCleanMove: false) }
                for s in closBody { walkStmt(s, atTopLevel: false) }
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64,
                 .string, .boolean, .variable, .selfRef, .functionRef, .methodReference:
                break
            }
        }

        func walkStmt(_ stmt: LoweredStmt, atTopLevel: Bool) {
            switch stmt {
            case .letDecl(_, let name, let type, let value):
                walkExpr(value, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
                declCount[name, default: 0] += 1
                if atTopLevel && !sawTerminatorAtTop && lowerer.module.typeNeedsDrop(type) {
                    topLevelStack.append(name)
                }
            case .varDecl(let name, let type, let value):
                walkExpr(value, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
                declCount[name, default: 0] += 1
                if atTopLevel && !sawTerminatorAtTop && lowerer.module.typeNeedsDrop(type) {
                    topLevelStack.append(name)
                }
            case .letDestructure(_, let pat, _, let value, let bindingTypes):
                walkExpr(value, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
                var names: [String] = []
                func collectNames(_ p: LilaPattern) {
                    switch p {
                    case .binding(let n), .mutableBinding(let n), .identifier(let n):
                        names.append(n)
                    case .variant(_, _, let subs), .tuple(let subs):
                        for sub in subs { collectNames(sub) }
                    case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                        break
                    }
                }
                collectNames(pat)
                for n in names {
                    declCount[n, default: 0] += 1
                    if atTopLevel && !sawTerminatorAtTop,
                       let bt = bindingTypes[n],
                       lowerer.module.typeNeedsDrop(bt) {
                        topLevelStack.append(n)
                    }
                }
            case .assignment(let name, let value):
                reassigned.insert(name)
                walkExpr(value, allowCleanMove: false)
            case .memberAssignment(let target, _, let value):
                walkExpr(target, allowCleanMove: false)
                walkExpr(value, allowCleanMove: false)
            case .ifElse(let cond, let thenB, let elseB):
                walkExpr(cond, allowCleanMove: false)
                for s in thenB { walkStmt(s, atTopLevel: false) }
                if let elseB {
                    for s in elseB { walkStmt(s, atTopLevel: false) }
                }
            case .whileLoop(let cond, let loopBody):
                walkExpr(cond, allowCleanMove: false)
                for s in loopBody { walkStmt(s, atTopLevel: false) }
            case .forRangeLoop(let varName, let start, let end, _, let loopBody):
                walkExpr(start, allowCleanMove: false)
                walkExpr(end, allowCleanMove: false)
                declCount[varName, default: 0] += 1
                for s in loopBody { walkStmt(s, atTopLevel: false) }
            case .matchStmt(let subject, let arms):
                walkExpr(subject, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
                for arm in arms {
                    recordPatternNames(arm.pattern, inTopLevel: false)
                    if let g = arm.guardExpr { walkExpr(g, allowCleanMove: false) }
                    for s in arm.body { walkStmt(s, atTopLevel: false) }
                }
                if atTopLevel { sawTerminatorAtTop = true }
            case .returnStmt(let expr):
                if let expr {
                    walkExpr(expr, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
                }
                if atTopLevel { sawTerminatorAtTop = true }
            case .breakStmt, .continueStmt:
                if atTopLevel { sawTerminatorAtTop = true }
            case .block(let stmts), .comptimeBlock(let stmts):
                for s in stmts { walkStmt(s, atTopLevel: false) }
            case .expr(let expr):
                walkExpr(expr, allowCleanMove: atTopLevel && !sawTerminatorAtTop)
            case .funcDecl, .structDecl, .unionDecl, .objectDecl:
                break
            }
        }

        for stmt in body {
            walkStmt(stmt, atTopLevel: true)
        }

        var result: [String: DropFlagNeed] = [:]
        for (name, _) in declCount {
            let moves = moveCount[name] ?? 0
            if moves == 0 {
                result[name] = .alwaysLive
            } else if moves == 1 && cleanTopLevelMoves.contains(name)
                && !unsafeMove.contains(name) && !reassigned.contains(name)
                && (declCount[name] ?? 0) == 1 {
                result[name] = .alwaysMovedTopOfScope
            } else {
                result[name] = .needsFlag
            }
        }
        return result
    }

    func popTopGuardForAlwaysMovedSlot(name: String) {
        guard activePartialTemps.isEmpty else { return }
        for fIdx in stride(from: scopeStack.count - 1, through: 0, by: -1) {
            if let vIdx = scopeStack[fIdx].vars.lastIndex(where: { $0.name == name }) {
                if scopeStack[fIdx].vars[vIdx].hasDropGuard && !scopeStack[fIdx].vars[vIdx].guardPopped {
                    emit(.popDropGuard(count: 1))
                    scopeStack[fIdx].vars[vIdx].guardPopped = true
                    scopeStack[fIdx].vars[vIdx].needsDrop = false
                }
                return
            }
        }
    }

    /// Allocates a move flag initialized live (not moved). Scope cleanup uses `dropIfLive`
    /// against this flag so a value transferred by `take` is not dropped twice.
    func emitMoveFlag(name: String) -> IRReg {
        let flag = allocReg(name: "\(name)_moved", type: .bool, isMoveFlag: true)
        emit(.initMoveFlag(flag: flag, isMoved: false))
        return flag
    }

    private func setupComptimeInvParams(into paramScope: inout ScopeFrame) {
        // Sort keys so register allocation and emitted `load_const` instructions are
        // deterministic regardless of Dictionary hashing order.
        for (pName, desc) in comptimeInvParams.sorted(by: { $0.key < $1.key }) {
            let infoReg = allocReg(name: pName, type: .invocationInfo)
            emit(.loadConst(dst: infoReg, value: .invocationInfo(IRInvocationDescriptor(desc))))
            let existingIdx = paramScope.vars.firstIndex(where: { $0.name == pName })
            let existingType = existingIdx.map { paramScope.vars[$0].lilaType } ?? .void
            let slot = VarSlot(
                name: pName,
                lilaType: existingType,
                irType: .invocationInfo,
                reg: infoReg,
                moveFlagReg: nil,
                isCaptured: false,
                needsDrop: false
            )
            if let idx = existingIdx {
                paramScope.vars[idx] = slot
            } else {
                paramScope.vars.append(slot)
            }
        }
    }

    // MARK: - Scope & Temp Helpers

    private func allocateScopeID() -> Int {
        let id = nextScopeID
        nextScopeID += 1
        return id
    }

    func pushScope() {
        scopeStack.append(ScopeFrame(id: allocateScopeID()))
    }

    func popScope(emitCleanup: Bool) {
        let frame = scopeStack.removeLast()
        if emitCleanup {
            emitScopeCleanup(frame, excludingReg: nil)
        }
    }

    func emitScopeCleanup(_ frame: ScopeFrame, excludingReg: IRReg?) {
        let activeGuards = frame.vars.reduce(0) { $0 + (($1.hasDropGuard && !$1.guardPopped) ? 1 : 0) }
        if activeGuards > 0 {
            emit(.popDropGuard(count: activeGuards))
        }
        for v in frame.vars.reversed() {
            if v.isCaptured || !v.needsDrop { continue }
            if let excl = excludingReg, v.reg == excl { continue }
            if let flag = v.moveFlagReg {
                emitDropIfLive(src: v.reg, flag: flag)
            } else {
                emitDrop(v.reg)
            }
        }
    }

    func emitCleanupAllScopes(excludingReg: IRReg?, downToScopeCount: Int = 0) {
        for frame in scopeStack[downToScopeCount...].reversed() {
            emitScopeCleanup(frame, excludingReg: excludingReg)
        }
    }

    func pushTempFrame() {
        stmtTempStack.append([])
    }

    func recordTemp(_ reg: IRReg, needsDrop: Bool) {
        guard needsDrop, !stmtTempStack.isEmpty else { return }
        stmtTempStack[stmtTempStack.count - 1].append(TempRecord(reg: reg, conditionFlag: nil))
    }

    func takeCurrentTempFrame() -> [TempRecord] {
        stmtTempStack.popLast() ?? []
    }

    /// Relocates conditionally evaluated temporary registers into outer registers
    /// defined in `preBlock` (in a dominating block), so merge-block drop guards
    /// never observe undefined SSA registers when the RHS did not execute.
    func projectConditionalTemps(_ temps: [TempRecord], flag: IRReg, preBlock: IRBlockID) -> [TempRecord] {
        var projected: [TempRecord] = []
        projected.reserveCapacity(temps.count)
        for t in temps {
            let ty = localType(t.reg)
            let outer = allocReg(type: ty)
            emit(.copy(dst: outer, src: t.reg))
            blocks[preBlock].instructions.append(.loadConst(dst: outer, value: .uninitialized))
            blockInstructionSpans[preBlock].append(currentSourceSpan)
            projected.append(TempRecord(reg: outer, conditionFlag: t.conditionFlag ?? flag))
        }
        return projected
    }

    func appendConditionalTemps(_ temps: [TempRecord], flag: IRReg) {
        guard !stmtTempStack.isEmpty else { return }
        for t in temps {
            stmtTempStack[stmtTempStack.count - 1].append(TempRecord(reg: t.reg, conditionFlag: t.conditionFlag ?? flag))
        }
    }

    private func emitTempDrop(_ record: TempRecord, excludingReg: IRReg?) {
        if let excl = excludingReg, record.reg == excl { return }
        if let flag = record.conditionFlag {
            emitDropIfLive(src: record.reg, flag: flag)
        } else {
            emitDrop(record.reg)
        }
    }

    func flushCurrentTempFrame(excludingReg: IRReg? = nil) {
        guard let temps = stmtTempStack.popLast() else { return }
        for record in temps.reversed() {
            emitTempDrop(record, excludingReg: excludingReg)
        }
    }

    func guardTempBufferNotEscaping(_ reg: IRReg, context: String) throws {
        if tempBufferBackedRegs.contains(reg) {
            throw LilaIRLowererError.unsupportedConstruct(
                "pointer into a materialized temporary buffer cannot escape via \(context); bind the buffer to a local variable first"
            )
        }
    }

    func pushPartialTemp(_ reg: IRReg, needsDrop: Bool) {
        guard needsDrop else { return }
        activePartialTemps.append(reg)
        emit(.pushDropGuard(reg: reg))
    }

    func pushOwnedTransferPartialTemp(_ reg: IRReg, needsDrop: Bool) {
        guard needsDrop else { return }
        pushPartialTemp(reg, needsDrop: true)
        callArgOwnedTempCollector?.append(reg)
    }

    func popPartialTemps(downTo savedCount: Int) {
        let count = activePartialTemps.count - savedCount
        guard count > 0 else { return }
        activePartialTemps.removeLast(count)
        emit(.popDropGuard(count: count))
    }

    /// Unwind sequence for `try` early-exit: pop runtime drop guards first so explicit drops
    /// below don't double-drop, then drop partial temps -> stmt temps -> scopes -> unlock monitors.
    func emitUnwindCleanup(excludingReg: IRReg? = nil) {
        if !activePartialTemps.isEmpty {
            emit(.popDropGuard(count: activePartialTemps.count))
        }
        for reg in activePartialTemps.reversed() {
            if let excl = excludingReg, reg == excl { continue }
            emitDrop(reg)
        }
        for frame in stmtTempStack.reversed() {
            for record in frame.reversed() {
                emitTempDrop(record, excludingReg: excludingReg)
            }
        }
        emitCleanupAllScopes(excludingReg: excludingReg)
        emitUnlockHeldMonitors()
    }

    func emitUnlockHeldMonitors() {
        for mon in heldMonitors.reversed() {
            emit(.unlockMonitor(syncObj: mon))
        }
    }

    func emitVoidReturn() {
        terminate(.returnValue(emitConst(.void, type: .void)))
    }

    func localType(_ reg: IRReg) -> IRType {
        guard reg >= 0 && reg < locals.count else { return .void }
        return locals[reg].type
    }

    func emitDrop(_ reg: IRReg) {
        let ty = localType(reg)
        emit(.dropValue(src: reg, drop: lowerer.module.dropRecord(for: ty)))
    }

    func emitDropIfLive(src: IRReg, flag: IRReg) {
        let ty = localType(src)
        emit(.dropIfLive(src: src, flag: flag, drop: lowerer.module.dropRecord(for: ty)))
    }

    @discardableResult
    func emitConst(_ value: IRConst, type: IRType) -> IRReg {
        let r = allocReg(type: type)
        emit(.loadConst(dst: r, value: value))
        return r
    }

    func emitLoadVar(_ slot: VarSlot) -> IRReg {
        if slot.isCaptured {
            let dst = allocReg(type: slot.irType)
            emit(.loadCell(dst: dst, cell: slot.reg))
            return dst
        }
        return slot.reg
    }

    /// Registers an owned temporary in the innermost lexical scope so scope cleanup
    /// drops it on early `return`/`break`/`continue` paths. Returns its slot index so the
    /// owner can emit the normal-path drop and remove the slot after its construct ends.
    func bindHiddenDropSlot(irType: IRType, valueReg: IRReg, moveFlagReg: IRReg? = nil) -> Int {
        let frameIndex = scopeStack.count - 1
        let slotIndex = scopeStack[frameIndex].vars.count
        scopeStack[frameIndex].vars.append(VarSlot(
            name: "",
            lilaType: .void,
            irType: irType,
            reg: valueReg,
            moveFlagReg: moveFlagReg,
            isCaptured: false,
            needsDrop: true
        ))
        return slotIndex
    }

    func removeHiddenDropSlot(at slotIndex: Int) -> Bool {
        let frameIndex = scopeStack.count - 1
        guard slotIndex >= 0, slotIndex < scopeStack[frameIndex].vars.count else { return false }
        scopeStack[frameIndex].vars.remove(at: slotIndex)
        return true
    }

    func bindLocalSlot(
        name: String,
        lilaType: LilaType,
        irType: IRType,
        valueReg: IRReg,
        needsDrop: Bool,
        reuseUnownedReg: Bool = false
    ) {
        // 1-based depth matches `CaptureVisitor` frame index.
        let depth = scopeStack.count
        let frame = scopeStack[scopeStack.count - 1]
        let isCap = capturedKeys.contains(CaptureKey(
            scopeNamespace: funcID,
            scopeID: frame.id,
            scopeDepth: depth,
            name: name
        ))
        // Captured locals transfer ownership to the heap capture cell, so they are not scope-dropped or move-flagged.
        let effectiveNeedsDrop = !isCap && needsDrop
        let storageReg: IRReg
        let flagReg: IRReg?
        let hasGuard: Bool
        if isCap {
            let cell = allocReg(name: "\(name)_cell", type: .captureCell(irType))
            emit(.allocCell(dst: cell, initial: valueReg))
            storageReg = cell
            flagReg = nil
            hasGuard = false
        } else {
            if reuseUnownedReg {
                storageReg = valueReg
            } else {
                let slot = allocReg(name: name, type: irType, needsDrop: effectiveNeedsDrop)
                emit(.copy(dst: slot, src: valueReg))
                storageReg = slot
            }
            if effectiveNeedsDrop {
                let need = dropFlagNeeds[name] ?? .needsFlag
                switch need {
                case .alwaysLive, .alwaysMovedTopOfScope:
                    flagReg = nil
                    emit(.pushDropGuard(reg: storageReg))
                case .needsFlag:
                    let f = emitMoveFlag(name: name)
                    flagReg = f
                    emit(.pushConditionalDropGuard(reg: storageReg, flag: f))
                }
                hasGuard = true
            } else {
                flagReg = nil
                hasGuard = false
            }
        }
        scopeStack[scopeStack.count - 1].vars.append(VarSlot(
            name: name,
            lilaType: lilaType,
            irType: irType,
            reg: storageReg,
            moveFlagReg: flagReg,
            isCaptured: isCap,
            needsDrop: effectiveNeedsDrop,
            hasDropGuard: hasGuard
        ))
    }

    /// Resolves a name through the lexical scope stack, treating variables and nested
    /// functions as one binding namespace so inner declarations shadow outer ones across kinds.
    func lookupBinding(_ name: String) -> LexicalBinding? {
        for frame in scopeStack.reversed() {
            if let v = frame.vars.last(where: { $0.name == name }) {
                return .variable(v)
            }
            if let fn = frame.nestedFuncs[name] {
                return .nestedFunc(fn)
            }
        }
        return nil
    }

    /// Variant of `lookupBinding` used while lowering expressions that may be
    /// callee-scoped default arguments; skips caller local variables so module
    /// globals and functions resolve cleanly.
    func lookupBindingForCurrentExpr(_ name: String) -> LexicalBinding? {
        guard isLoweringDefaultArg else {
            return lookupBinding(name)
        }
        for frame in scopeStack.reversed() {
            if let fn = frame.nestedFuncs[name] {
                return .nestedFunc(fn)
            }
        }
        return nil
    }

    func lookupVar(_ name: String) -> VarSlot? {
        if case .variable(let slot) = lookupBinding(name) {
            return slot
        }
        return nil
    }

    func lookupNestedFunc(_ name: String) -> NestedFuncBinding? {
        if case .nestedFunc(let fn) = lookupBinding(name) {
            return fn
        }
        return nil
    }

    /// Resolves a capture descriptor key exactly, preferring a boxed binding in the
    /// matching local lexical scope over an incoming capture cell from an enclosing function.
    func captureCellReg(for key: CaptureKey) -> IRReg? {
        if key.scopeNamespace == funcID, key.scopeDepth > 0 {
            let frameIndex = key.scopeDepth - 1
            if frameIndex >= 0, frameIndex < scopeStack.count,
               scopeStack[frameIndex].id == key.scopeID,
               let slot = scopeStack[frameIndex].vars.last(where: { $0.name == key.name && $0.isCaptured }) {
                return slot.reg
            }
        }
        return captureRegByKey[key]
    }

}
