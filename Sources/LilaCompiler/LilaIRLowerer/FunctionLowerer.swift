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
    let params: [LilaParam]
    let returnType: LilaType
    let returnIRType: IRType
    let selfContext: SelfContext?
    let captures: [CaptureDescriptor]
    let comptimeInvParams: [String: InvocationDescriptor]
    let selfClosureName: String?

    var blocks: [IRBasicBlock] = []
    var currentBlockID: IRBlockID = 0
    var locals: [IRLocal] = []
    var paramRegs: [IRReg] = []
    var selfReg: IRReg? = nil
    var captureRegByKey: [CaptureKey: IRReg] = [:]

    // Scope & Cleanup tracking
    struct VarSlot {
        let name: String
        let lilaType: LilaType
        let irType: IRType
        let reg: IRReg
        let moveFlagReg: IRReg?
        let isMutable: Bool
        let isCaptured: Bool
        let needsDrop: Bool
    }

    struct ScopeFrame {
        var vars: [VarSlot] = []
        var nestedFuncs: [String: (reg: IRReg, funcID: IRFuncID)] = [:]
    }

    struct LoopContext {
        let scopeDepthAtEntry: Int
        let continueBlock: IRBlockID
        let breakBlock: IRBlockID
    }

    var scopeStack: [ScopeFrame] = []
    var loopStack: [LoopContext] = []
    var stmtTempStack: [[IRReg]] = []
    var activePartialTemps: [IRReg] = []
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
        selfContext: SelfContext? = nil,
        captures: [CaptureDescriptor],
        comptimeInvParams: [String: InvocationDescriptor],
        selfClosureName: String? = nil
    ) {
        self.lowerer = lowerer
        self.funcID = funcID
        self.params = params
        self.returnType = returnType
        self.returnIRType = returnIRType
        self.selfContext = selfContext
        self.captures = captures
        self.comptimeInvParams = comptimeInvParams
        self.selfClosureName = selfClosureName
        _ = newBlock(label: "entry")
    }

    // MARK: - Body Lowering Entry Points

    func lowerFunctionBody(_ body: [LoweredStmt]) throws {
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

    func lowerExprReturnBody(_ expr: LoweredExpr) throws {
        setupPrologue(body: [])
        pushTempFrame()
        let (valReg, _) = try lowerExpr(expr)
        flushCurrentTempFrame(excludingReg: valReg)
        emitCleanupAllScopes(excludingReg: valReg)
        terminate(.returnValue(valReg))
        finish(terminator: nil)
    }

    func lowerInteractiveBody(_ stmts: [LoweredStmt], initGlobalIDs: [IRGlobalID] = []) throws -> IRReg? {
        setupPrologue(body: stmts)
        for gid in initGlobalIDs {
            if let initFn = lowerer.module.globals[gid].initFunc {
                let valReg = allocReg(type: lowerer.module.globals[gid].irType)
                emit(.callDirect(dst: valReg, funcID: initFn, args: []))
                emit(.storeGlobal(globalID: gid, src: valReg))
            }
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

    func setupPrologue(body: [LoweredStmt]) {
        // Analyze captures
        let analysis = CaptureAnalyzer.analyze(params: params, body: body)
        self.capturedKeys = analysis.capturedKeys
        self.capturesByNestedFuncIndex = analysis.capturesByNestedFuncIndex

        var paramScope = ScopeFrame()

        // Reserve self param register if method/init/deinit
        if let selfContext {
            switch selfContext.target {
            case .object(let selfObjID):
                let objLayout = lowerer.module.objects[selfObjID]
                let sType: IRType
                if objLayout.isSynchronized {
                    sType = .syncObjectType(selfObjID)
                } else if selfContext.mode != .readOnly {
                    sType = .ref(.objectType(selfObjID))
                } else {
                    sType = .objectType(selfObjID)
                }
                selfReg = allocReg(name: "self", type: sType)
            case .struct(let selfStructID):
                selfReg = allocReg(name: "self", type: .ref(.structType(selfStructID)))
            case .union(let selfUnionID):
                selfReg = allocReg(name: "self", type: .unionType(selfUnionID))
            }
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
                needsDrop: false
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
                needsDrop: needsDrop
            ))
        }

        // Inject comptime invocation descriptors if any
        for (pName, desc) in comptimeInvParams {
            let infoReg = allocReg(name: pName, type: .invocationInfo)
            emit(.loadConst(dst: infoReg, value: .invocationInfo(desc)))
            let existingType = paramScope.vars.first(where: { $0.name == pName })?.lilaType ?? .void
            let slot = VarSlot(
                name: pName,
                lilaType: existingType,
                irType: .invocationInfo,
                reg: infoReg,
                moveFlagReg: nil,
                isMutable: false,
                isCaptured: false,
                needsDrop: false
            )
            if let idx = paramScope.vars.firstIndex(where: { $0.name == pName }) {
                paramScope.vars[idx] = slot
            } else {
                paramScope.vars.append(slot)
            }
        }

        scopeStack.append(paramScope)
    }

    // MARK: - Scope & Temp Helpers

    func pushScope() {
        scopeStack.append(ScopeFrame())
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
                emit(.dropIfLive(src: v.reg, flag: flag))
            } else {
                emit(.dropValue(src: v.reg))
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
            emit(.dropValue(src: reg))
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

    func emitUnwindCleanup(excludingReg: IRReg? = nil) {
        if !activePartialTemps.isEmpty {
            emit(.popDropGuard(count: activePartialTemps.count))
        }
        for reg in activePartialTemps.reversed() {
            if let excl = excludingReg, reg == excl { continue }
            emit(.dropValue(src: reg))
        }
        for frame in stmtTempStack.reversed() {
            for reg in frame.reversed() {
                if let excl = excludingReg, reg == excl { continue }
                emit(.dropValue(src: reg))
            }
        }
        emitCleanupAllScopes(excludingReg: excludingReg)
        for mon in heldMonitors.reversed() {
            emit(.unlockMonitor(syncObj: mon))
        }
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

    func bindLocalSlot(
        name: String,
        lilaType: LilaType,
        irType: IRType,
        valueReg: IRReg,
        isMutable: Bool,
        needsDrop: Bool,
        reuseUnownedReg: Bool = false
    ) {
        let depth = scopeStack.count
        let isCap = capturedKeys.contains(CaptureKey(scopeDepth: depth, name: name))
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
            if effectiveNeedsDrop {
                let f = allocReg(name: "\(name)_moved", type: .bool, isMoveFlag: true)
                emit(.initMoveFlag(flag: f, isMoved: false))
                flagReg = f
            } else {
                flagReg = nil
            }
        }
        scopeStack[scopeStack.count - 1].vars.append(VarSlot(
            name: name,
            lilaType: lilaType,
            irType: irType,
            reg: storageReg,
            moveFlagReg: flagReg,
            isMutable: isMutable,
            isCaptured: isCap,
            needsDrop: effectiveNeedsDrop
        ))
    }

    func lookupVar(_ name: String) -> VarSlot? {
        for frame in scopeStack.reversed() {
            if let v = frame.vars.last(where: { $0.name == name }) {
                return v
            }
        }
        return nil
    }

    func lookupNestedFunc(_ name: String) -> (reg: IRReg, funcID: IRFuncID)? {
        for frame in scopeStack.reversed() {
            if let fn = frame.nestedFuncs[name] {
                return fn
            }
        }
        return nil
    }

}
