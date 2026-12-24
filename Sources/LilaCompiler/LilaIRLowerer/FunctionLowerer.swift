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
    private var locals: [IRLocal] = []
    private var paramRegs: [IRReg] = []
    var selfReg: IRReg? = nil
    var captureRegByKey: [CaptureKey: IRReg] = [:]

    // Scope & Cleanup tracking
    struct VarSlot {
        let name: String
        let lilaType: LilaType
        let irType: IRType
        let reg: IRReg
        let moveFlagReg: IRReg?
        let isCaptured: Bool
        let needsDrop: Bool
    }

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
    private var stmtTempStack: [[IRReg]] = []
    var activePartialTemps: [IRReg] = []
    var callArgTempCollector: [IRReg]? = nil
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
            } else if selfContext.mode != .readOnly {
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
            let signature = lowerer.module.functions[funcID].signature
            let selfFnReg = allocReg(name: selfClosureName, type: .function(signature))
            emit(.makeClosure(dst: selfFnReg, funcID: funcID, captures: loadedCapRegs))
            paramScope.nestedFuncs[selfClosureName] = NestedFuncBinding(
                reg: selfFnReg,
                funcID: funcID,
                captureRegs: loadedCapRegs
            )
        }
    }

    private func setupParamPrologue(into paramScope: inout ScopeFrame) throws {
        for p in params {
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

            let passMode = lowerer.module.paramPassMode(for: p)
            let needsDrop = !isCap && passMode.calleeOwnsParameter && lowerer.module.typeNeedsDrop(p.type)
            let flagReg: IRReg? = needsDrop ? emitMoveFlag(name: p.name) : nil
            paramScope.vars.append(VarSlot(
                name: p.name,
                lilaType: p.type,
                irType: irT,
                reg: storageReg,
                moveFlagReg: flagReg,
                isCaptured: isCap,
                needsDrop: needsDrop
            ))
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
        stmtTempStack[stmtTempStack.count - 1].append(reg)
    }

    func flushCurrentTempFrame(excludingReg: IRReg? = nil) {
        guard let temps = stmtTempStack.popLast() else { return }
        for reg in temps.reversed() {
            if let excl = excludingReg, reg == excl { continue }
            emitDrop(reg)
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
            for reg in frame.reversed() {
                if let excl = excludingReg, reg == excl { continue }
                emitDrop(reg)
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
        if isCap {
            let cell = allocReg(name: "\(name)_cell", type: .captureCell(irType))
            emit(.allocCell(dst: cell, initial: valueReg))
            storageReg = cell
            flagReg = nil
        } else {
            if reuseUnownedReg {
                storageReg = valueReg
            } else {
                let slot = allocReg(name: name, type: irType, needsDrop: effectiveNeedsDrop)
                emit(.copy(dst: slot, src: valueReg))
                storageReg = slot
            }
            flagReg = effectiveNeedsDrop ? emitMoveFlag(name: name) : nil
        }
        scopeStack[scopeStack.count - 1].vars.append(VarSlot(
            name: name,
            lilaType: lilaType,
            irType: irType,
            reg: storageReg,
            moveFlagReg: flagReg,
            isCaptured: isCap,
            needsDrop: effectiveNeedsDrop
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
