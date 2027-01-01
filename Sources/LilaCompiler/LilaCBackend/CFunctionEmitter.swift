// CFunctionEmitter.swift
//
// Emits global storage, closure thunks, reachable LILA function bodies, and
// the C `main(int argc, char** argv)` entry point for `LilaCBackend`.

import Foundation

final class CFunctionEmitter {
    private let ctx: CBackendContext
    private(set) var usedClosureThunkFuncIDs = Set<IRFuncID>()
    private(set) var usedRawFnThunkFuncIDs = Set<IRFuncID>()
    private(set) var usedInvocationFuncIDs = Set<IRFuncID>()
    private var tmpCounter = 0
    private lazy var intrinsicEmitter = CIntrinsicEmitter(
        context: ctx,
        freshTmp: { [unowned self] in self.freshTmp() },
        emitAssign: { [unowned self] dst, expr, type, retainNew, lines in
            self.emitAssign(dst: dst, expr: expr, type: type, retainNew: retainNew, into: &lines)
        }
    )

    init(context: CBackendContext) {
        self.ctx = context
    }

    private func freshTmp() -> String {
        let name = "_t\(tmpCounter)"
        tmpCounter += 1
        return name
    }

    func emitGlobalsFunctionsAndMain() throws -> String {
        var lines: [String] = []
        emitGlobals(into: &lines)

        var fnBodyLines: [String] = []
        for fid in ctx.orderedReachableFuncIDs {
            try emitFunction(ctx.module.functions[fid], into: &fnBodyLines)
        }
        for fid in usedClosureThunkFuncIDs.sorted() {
            emitClosureThunk(ctx.module.functions[fid], into: &fnBodyLines)
        }
        for fid in usedRawFnThunkFuncIDs.sorted() {
            emitRawFnThunk(ctx.module.functions[fid], into: &fnBodyLines)
        }
        lines.append(contentsOf: intrinsicEmitter.helperDecls)
        lines.append(contentsOf: fnBodyLines)
        try emitMain(into: &lines)
        return lines.joined(separator: "\n")
    }

    // MARK: - Globals & Main

    private func emitGlobals(into lines: inout [String]) {
        lines.append("/* Globals */")
        var gcGlobals: [String] = []
        for g in ctx.module.globals where !ctx.isComptimeOnlyType(g.irType) {
            let ct = ctx.cTypeName(for: g.irType)
            lines.append("static \(ct) \(ctx.globalName(g.id));")
            lines.append("static bool \(ctx.globalMovedName(g.id)) = false;")
            if ctx.mayReachRegionSlot(g.irType) {
                let key = ctx.typeKey(for: g.irType)
                gcGlobals.append("    { &\(ctx.globalName(g.id)), &\(ctx.globalMovedName(g.id)), lila_trace_\(key) },")
            }
        }
        if !gcGlobals.isEmpty {
            lines.append("static const LilaGcGlobalRoot lila_gc_global_roots[] = {")
            lines.append(contentsOf: gcGlobals)
            lines.append("};")
        }
        lines.append("")
    }

    private func emitMain(into lines: inout [String]) throws {
        guard let mainID = ctx.module.mainFuncID,
              ctx.module.functions.indices.contains(mainID) else {
            throw LilaCBackendError.missingEntryPoint("main")
        }
        let mainFn = ctx.module.functions[mainID]
        lines.append("int main(int argc, char** argv) {")
        lines.append("    lila_runtime_init(argc, argv);")
        let hasGcGlobals = ctx.module.globals.contains {
            !ctx.isComptimeOnlyType($0.irType) && ctx.mayReachRegionSlot($0.irType)
        }
        if hasGcGlobals {
            lines.append("    lila_gc_register_globals(lila_gc_global_roots, sizeof(lila_gc_global_roots) / sizeof(lila_gc_global_roots[0]));")
        }
        var initializedGroups = Set<Int>()
        for gid in ctx.module.globalInitOrder {
            guard ctx.module.globals.indices.contains(gid) else { continue }
            let g = ctx.module.globals[gid]
            guard !ctx.isComptimeOnlyType(g.irType) else { continue }
            if let groupID = g.initGroupID {
                guard initializedGroups.insert(groupID).inserted else { continue }
                if let initFn = g.initFunc, ctx.reachableFuncIDs.contains(initFn) {
                    lines.append("    \(ctx.funcName(initFn))();")
                }
                continue
            }
            if let initFn = g.initFunc, ctx.reachableFuncIDs.contains(initFn) {
                lines.append("    \(ctx.globalName(gid)) = \(ctx.funcName(initFn))();")
            }
        }
        switch mainFn.returnIRType {
        case .void:
            lines.append("    \(ctx.funcName(mainID))();")
            lines.append("    return 0;")
        case .int32:
            lines.append("    return (int)\(ctx.funcName(mainID))();")
        case .int64:
            lines.append("    return (int)lila_conv_i64_to_i32(\(ctx.funcName(mainID))());")
        case .int8, .int16,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure,
             .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            throw LilaCBackendError.unsupportedConstruct("unsupported main() return type '\(mainFn.returnIRType.displayName)'")
        }
        lines.append("}")
    }

    // MARK: - Closure Thunks

    private func emitClosureThunk(_ fn: IRFunction, into lines: inout [String]) {
        let ret = ctx.cTypeName(for: fn.returnIRType, isReturn: true)
        var params: [String] = ["LilaClosureEnv* _env"]
        var callArgs: [String] = []
        if fn.captureCount > 0 {
            callArgs.append("_env")
        }
        for (idx, param) in fn.params.enumerated() {
            params.append("\(ctx.cTypeName(for: param.irType)) p\(idx)")
            if ctx.isPassedByConstPtr(param) {
                callArgs.append("&p\(idx)")
            } else {
                callArgs.append("p\(idx)")
            }
        }
        lines.append("static \(ret) \(ctx.thunkName(fn.id))(\(params.joined(separator: ", "))) {")
        let callExpr = "\(ctx.funcName(fn.id))(\(callArgs.joined(separator: ", ")))"
        if fn.returnIRType == .void {
            lines.append("    (void)_env;")
            lines.append("    \(callExpr);")
        } else {
            lines.append("    (void)_env;")
            lines.append("    return \(callExpr);")
        }
        lines.append("}")
        lines.append("")
    }

    private func emitRawFnThunk(_ fn: IRFunction, into lines: inout [String]) {
        let ret = ctx.cTypeName(for: fn.returnIRType, isReturn: true)
        var params: [String] = []
        var callArgs: [String] = []
        for (idx, param) in fn.params.enumerated() {
            params.append("\(ctx.cTypeName(for: param.irType)) p\(idx)")
            if ctx.isPassedByConstPtr(param) {
                callArgs.append("&p\(idx)")
            } else {
                callArgs.append("p\(idx)")
            }
        }
        let paramList = params.isEmpty ? "void" : params.joined(separator: ", ")
        lines.append("static \(ret) \(ctx.rawThunkName(fn.id))(\(paramList)) {")
        let callExpr = "\(ctx.funcName(fn.id))(\(callArgs.joined(separator: ", ")))"
        if fn.returnIRType == .void {
            lines.append("    \(callExpr);")
        } else {
            lines.append("    return \(callExpr);")
        }
        lines.append("}")
        lines.append("")
    }

    // MARK: - Function Emission

    private struct FunctionEmitState {
        let fn: IRFunction
        let hasGcFrame: Bool
        let hasIsoRegionPush: Bool
        let hasTrapFrame: Bool
        let guardCapacity: Int
        let monitorCapacity: Int
        let hasMonitorTracking: Bool
        let usesRegionStack: Bool
        let rcCleanupRegs: [(reg: IRReg, type: IRType)]
        let paramPtrExpr: [IRReg: String]

        func localType(_ reg: IRReg) -> IRType {
            guard fn.locals.indices.contains(reg) else { return .void }
            return fn.locals[reg].type
        }
    }

    private func emitFunction(_ fn: IRFunction, into lines: inout [String]) throws {
        let helper = CTypeAndHelperEmitter(context: ctx)
        lines.append("/* func \(fn.name) */")
        lines.append("static \(helper.functionSignature(fn, name: ctx.funcName(fn.id))) {")

        let isoRegionPushExpr: String? = {
            guard fn.isIsolatedObjectMethod, let selfReg = fn.paramRegs.first else { return nil }
            return extractRegionPointerExpr(reg: selfReg, type: fn.locals[selfReg].type)
        }()
        let hasIsoRegionPush = isoRegionPushExpr != nil
        var pushGuardSites = 0
        var lockSites = 0
        var hasRegionPushInst = false
        for block in fn.blocks {
            for inst in block.instructions {
                switch inst {
                case .pushDropGuard, .pushConditionalDropGuard:
                    pushGuardSites += 1
                case .lockMonitor:
                    lockSites += 1
                case .pushRegion:
                    hasRegionPushInst = true
                default:
                    break
                }
            }
        }
        let usesRegionStack = hasIsoRegionPush || hasRegionPushInst
        let gcLocals = fn.locals.filter { ctx.mayReachRegionSlot($0.type) }
        let hasGcFrame = !gcLocals.isEmpty
        let needsTrapFrame = pushGuardSites > 0 || lockSites > 0 || hasGcFrame || usesRegionStack
        let guardCapacity = max(1, pushGuardSites)
        let hasMonitorTracking = needsTrapFrame && lockSites > 0
        let monitorCapacity = max(1, lockSites)

        // Declare all locals zero-initialized.
        for local in fn.locals {
            let ct = ctx.cTypeName(for: local.type)
            let zero = ctx.zeroExpr(for: local.type)
            lines.append("    \(ct) \(ctx.regName(local.reg)) = \(zero);")
        }

        if needsTrapFrame {
            lines.append("    LilaDropGuard _lila_drop_guards[\(guardCapacity)];")
            lines.append("    int64_t _lila_drop_guard_count = 0;")
            lines.append("    LilaTrapFrame _lila_trap;")
            lines.append("    char* _lila_trap_msg = NULL;")
            if usesRegionStack {
                lines.append("    int64_t _lila_region_depth = lila_region_stack_depth();")
            }
            if hasMonitorTracking {
                lines.append("    void* _lila_monitors[\(monitorCapacity)];")
                lines.append("    int64_t _lila_monitor_count = 0;")
            }
        }

        // Bind C parameters to param registers, retaining C-managed RC params.
        var paramPtrExpr: [IRReg: String] = [:]
        for (idx, paramReg) in fn.paramRegs.enumerated() where idx < fn.params.count {
            let param = fn.params[idx]
            let pType = param.irType
            let rName = ctx.regName(paramReg)
            let pExpr: String
            if ctx.isPassedByConstPtr(param) {
                paramPtrExpr[paramReg] = "p\(idx)"
                pExpr = "(*p\(idx))"
            } else {
                pExpr = "p\(idx)"
            }
            let shouldRetain: Bool
            if case .erasedClosure = pType {
                shouldRetain = param.passMode != .ownedTransfer
            } else {
                shouldRetain = ctx.isCManagedRC(pType)
            }
            if shouldRetain {
                lines.append("    \(rName) = lila_retain_\(ctx.typeKey(for: pType))(\(pExpr));")
            } else {
                lines.append("    \(rName) = \(pExpr);")
            }
        }

        // Isolated object method region push.
        if let regionExpr = isoRegionPushExpr {
            lines.append("    LilaRegion* _iso_region = \(regionExpr);")
            lines.append("    lila_region_push(_iso_region);")
        }

        // Shadow-root frame (only for functions with locals that may reach region slots).
        if hasGcFrame {
            lines.append("    LilaGcRootEntry _gc_entries[\(gcLocals.count)] = {")
            for local in gcLocals {
                let key = ctx.typeKey(for: local.type)
                lines.append("        { &\(ctx.regName(local.reg)), lila_trace_\(key) },")
            }
            lines.append("    };")
            lines.append("    LilaGcRootFrame _gc_frame = { NULL, \(gcLocals.count), _gc_entries };")
            lines.append("    lila_gc_push_frame(&_gc_frame);")
        }

        let rcCleanupRegs = fn.locals.compactMap { local -> (reg: IRReg, type: IRType)? in
            if ctx.isCManagedRC(local.type) {
                return (reg: local.reg, type: local.type)
            }
            return nil
        }

        let state = FunctionEmitState(
            fn: fn,
            hasGcFrame: hasGcFrame,
            hasIsoRegionPush: hasIsoRegionPush,
            hasTrapFrame: needsTrapFrame,
            guardCapacity: guardCapacity,
            monitorCapacity: monitorCapacity,
            hasMonitorTracking: hasMonitorTracking,
            usesRegionStack: usesRegionStack,
            rcCleanupRegs: rcCleanupRegs,
            paramPtrExpr: paramPtrExpr
        )

        if needsTrapFrame {
            lines.append("    lila_trap_push(&_lila_trap);")
            lines.append("    if (setjmp(_lila_trap.env) == 0) {")
        }

        for block in fn.blocks {
            lines.append("bb_\(block.id):")
            var blockPtrExpr: [IRReg: String] = [:]
            for inst in block.instructions {
                try emitInst(inst, state: state, blockPtrExpr: &blockPtrExpr, into: &lines)
            }
            emitTerminator(block.terminator, state: state, into: &lines)
        }

        if needsTrapFrame {
            lines.append("    } else {")
            lines.append("        _lila_trap_msg = lila_trap_detach(&_lila_trap);")
            lines.append("        lila_drop_guards_unwind(_lila_drop_guards, _lila_drop_guard_count);")
            lines.append("        _lila_drop_guard_count = 0;")
            if hasMonitorTracking {
                lines.append("        for (int64_t _lmi = _lila_monitor_count - 1; _lmi >= 0; --_lmi) { lila_monitor_exit(_lila_monitors[_lmi]); }")
                lines.append("        _lila_monitor_count = 0;")
            }
            if hasGcFrame {
                lines.append("        lila_gc_pop_frame();")
            }
            if usesRegionStack {
                lines.append("        lila_region_stack_restore(_lila_region_depth);")
            }
            lines.append("        lila_trap_raise_owned(_lila_trap_msg);")
            lines.append("    }")
        }

        lines.append("}")
        lines.append("")
    }

    private func emitDropGuardPush(
        reg: IRReg,
        flagReg: IRReg?,
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        let ty = state.localType(reg)
        let needsDrop = ctx.module.typeNeedsDrop(ty)
            || ctx.needsCRelease(ty)
            || CBackendContext.isInvocationOrThreadHandle(ty)
        let dropFn = needsDrop ? "lila_drop_void_\(ctx.typeKey(for: ty))" : "NULL"
        let flagExpr = flagReg.map { "(bool*)&\(ctx.regName($0))" } ?? "NULL"
        lines.append("    if (_lila_drop_guard_count < \(state.guardCapacity)) {")
        lines.append("        _lila_drop_guards[_lila_drop_guard_count].slot = (void*)&\(ctx.regName(reg));")
        lines.append("        _lila_drop_guards[_lila_drop_guard_count].drop_fn = \(dropFn);")
        lines.append("        _lila_drop_guards[_lila_drop_guard_count].moved_flag = \(flagExpr);")
        lines.append("        _lila_drop_guard_count += 1;")
        lines.append("    }")
    }

    private func extractRegionPointerExpr(reg: IRReg, type: IRType) -> String? {
        let r = ctx.regName(reg)
        switch type {
        case .objectType(let oid):
            guard ctx.module.objects.indices.contains(oid), ctx.module.objects[oid].isIsolated else { return nil }
            return "\(r)._region"
        case .ref(.objectType(let oid)):
            guard ctx.module.objects.indices.contains(oid), ctx.module.objects[oid].isIsolated else { return nil }
            return "(\(r) ? \(r)->_region : NULL)"
        case .pointer(let kind, .objectType(let oid)):
            guard ctx.module.objects.indices.contains(oid), ctx.module.objects[oid].isIsolated else { return nil }
            switch kind {
            case .local:
                return "(\(r) ? \(r)->_region : NULL)"
            case .single, .multiple(isMutable: false):
                return "(\(r) ? \(r)->value._region : NULL)"
            case .multiple(isMutable: true):
                return "((\(r) && \(r)->header.alive) ? \(r)->value._region : NULL)"
            case .sync:
                return nil
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .syncObjectType, .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle,
             .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref:
            return nil
        case .captureCell:
            return nil
        }
    }

    // MARK: - Assignment / Release Helpers

    private func emitAssign(dst: IRReg, expr: String, type: IRType, retainNew: Bool, into lines: inout [String]) {
        let d = ctx.regName(dst)
        if ctx.isCManagedRC(type) {
            let key = ctx.typeKey(for: type)
            let ct = ctx.cTypeName(for: type)
            let tmp = freshTmp()
            if retainNew {
                lines.append("    { \(ct) \(tmp) = lila_retain_\(key)(\(expr)); lila_release_\(key)(&\(d)); \(d) = \(tmp); }")
            } else {
                lines.append("    { \(ct) \(tmp) = \(expr); lila_release_\(key)(&\(d)); \(d) = \(tmp); }")
            }
        } else {
            lines.append("    \(d) = \(expr);")
        }
    }

    // MARK: - Terminators

    private func emitTerminator(_ term: IRTerminator, state: FunctionEmitState, into lines: inout [String]) {
        switch term {
        case .jump(let target):
            lines.append("    goto bb_\(target);")
        case .branch(let cond, let thenBlock, let elseBlock):
            lines.append("    if (\(ctx.regName(cond))) goto bb_\(thenBlock); else goto bb_\(elseBlock);")
        case .switchTag(let tag, let cases, let defaultBlock):
            lines.append("    switch (\(ctx.regName(tag))) {")
            for c in cases {
                lines.append("    case \(c.variantIndex): goto bb_\(c.block);")
            }
            lines.append("    default: goto bb_\(defaultBlock);")
            lines.append("    }")
        case .returnValue(let reg):
            emitReturnEpilogue(reg: reg, state: state, into: &lines)
        case .unreachable:
            lines.append("    lila_panic(\"executed unreachable instruction\");")
        }
    }

    private func emitReturnEpilogue(reg: IRReg?, state: FunctionEmitState, into lines: inout [String]) {
        let retType = state.fn.returnIRType
        let retCT = ctx.cTypeName(for: retType, isReturn: true)
        var movedReturnReg: IRReg? = nil
        lines.append("    {")
        if retType != .void, let reg {
            let r = ctx.regName(reg)
            let rType = state.localType(reg)
            if ctx.isCManagedRC(rType) {
                movedReturnReg = reg
                lines.append("        \(retCT) _ret = \(r);")
                lines.append("        \(r) = \(ctx.zeroExpr(for: rType));")
            } else {
                lines.append("        \(retCT) _ret = \(r);")
            }
        }
        for entry in state.rcCleanupRegs where entry.reg != movedReturnReg {
            lines.append("        lila_release_\(ctx.typeKey(for: entry.type))(&\(ctx.regName(entry.reg)));")
        }
        if state.hasGcFrame {
            lines.append("        lila_gc_pop_frame();")
        }
        if state.hasIsoRegionPush {
            lines.append("        lila_region_pop();")
        }
        if state.hasTrapFrame {
            lines.append("        lila_trap_pop(&_lila_trap);")
        }
        if retType == .void {
            lines.append("        return;")
        } else if reg != nil {
            lines.append("        return _ret;")
        } else {
            lines.append("        return \(ctx.zeroExpr(for: retType));")
        }
        lines.append("    }")
    }

    // MARK: - Instruction Emission (Exhaustive)

    private func emitInst(
        _ inst: IRInst,
        state: FunctionEmitState,
        blockPtrExpr: inout [IRReg: String],
        into lines: inout [String]
    ) throws {
        if let written = destinationReg(of: inst) {
            let wName = ctx.regName(written)
            blockPtrExpr.removeValue(forKey: written)
            blockPtrExpr = blockPtrExpr.filter { $0.value != wName }
        }
        switch inst {
        case .loadConst(let dst, let value):
            if case .methodReference(let key) = value {
                throw LilaCBackendError.unsupportedConstruct("method reference '\(key)' cannot be emitted in C backend")
            }
            emitLoadConst(dst: dst, value: value, type: state.localType(dst), into: &lines)
        case .copy(let dst, let src):
            emitAssign(dst: dst, expr: ctx.regName(src), type: state.localType(dst), retainNew: true, into: &lines)
        case .unary(let dst, let op, let src):
            emitUnary(dst: dst, op: op, src: src, state: state, into: &lines)
        case .binary(let dst, let op, let lhs, let rhs):
            emitBinary(dst: dst, op: op, lhs: lhs, rhs: rhs, state: state, into: &lines)
        case .numericConvert(let dst, let target, let src):
            emitNumericConvert(dst: dst, target: target, src: src, state: state, into: &lines)
        case .loadGlobal(let dst, let gid):
            let gType = ctx.module.globals[gid].irType
            let gTmp = freshTmp()
            lines.append("    lila_globals_lock();")
            if ctx.isCManagedRC(gType) {
                lines.append("    \(ctx.cTypeName(for: gType)) \(gTmp) = lila_retain_\(ctx.typeKey(for: gType))(\(ctx.globalName(gid)));")
            } else {
                lines.append("    \(ctx.cTypeName(for: gType)) \(gTmp) = \(ctx.globalName(gid));")
            }
            lines.append("    lila_globals_unlock();")
            emitAssign(dst: dst, expr: gTmp, type: state.localType(dst), retainNew: false, into: &lines)
        case .storeGlobal(let gid, let src):
            let gType = ctx.module.globals[gid].irType
            let gName = ctx.globalName(gid)
            lines.append("    lila_globals_lock();")
            if ctx.isCManagedRC(gType) {
                let key = ctx.typeKey(for: gType)
                let tmp = freshTmp()
                lines.append("    { \(ctx.cTypeName(for: gType)) \(tmp) = lila_retain_\(key)(\(ctx.regName(src))); lila_release_\(key)(&\(gName)); \(gName) = \(tmp); }")
            } else {
                lines.append("    \(gName) = \(ctx.regName(src));")
            }
            lines.append("    \(ctx.globalMovedName(gid)) = false;")
            lines.append("    lila_globals_unlock();")
        case .takeGlobal(let dst, let gid, let name):
            let escaped = CTypeAndHelperEmitter.escapeCString(name)
            let gType = ctx.module.globals[gid].irType
            let gTmp = freshTmp()
            lines.append("    lila_globals_lock();")
            lines.append("    lila_check_not_moved(\(ctx.globalMovedName(gid)), \"\(escaped)\");")
            lines.append("    \(ctx.globalMovedName(gid)) = true;")
            lines.append("    \(ctx.cTypeName(for: gType)) \(gTmp) = \(ctx.globalName(gid));")
            if ctx.isCManagedRC(gType) {
                lines.append("    \(ctx.globalName(gid)) = \(ctx.zeroExpr(for: gType));")
            }
            lines.append("    lila_globals_unlock();")
            emitAssign(dst: dst, expr: gTmp, type: state.localType(dst), retainNew: false, into: &lines)
        case .markGlobalMoved(let gid, let name):
            let escaped = CTypeAndHelperEmitter.escapeCString(name)
            lines.append("    lila_globals_lock();")
            lines.append("    lila_check_not_moved(\(ctx.globalMovedName(gid)), \"\(escaped)\");")
            lines.append("    \(ctx.globalMovedName(gid)) = true;")
            lines.append("    lila_globals_unlock();")
        case .allocCell(let dst, let initial):
            emitAllocCell(dst: dst, initial: initial, state: state, into: &lines)
        case .loadCell(let dst, let cell):
            emitAssign(dst: dst, expr: "\(ctx.regName(cell))->value", type: state.localType(dst), retainNew: true, into: &lines)
        case .storeCell(let cell, let src, let dropOld):
            emitStoreCell(cell: cell, src: src, dropOld: dropOld, state: state, into: &lines)
        case .makeClosure(let dst, let funcID, let captures):
            emitMakeClosure(dst: dst, funcID: funcID, captures: captures, state: state, into: &lines)
        case .loadCapture(let dst, let index):
            let ct = ctx.cTypeName(for: state.localType(dst))
            emitAssign(dst: dst, expr: "(\(ct))lila_cell_retain(_env->cells[\(index)])", type: state.localType(dst), retainNew: false, into: &lines)
        case .constructStruct(let dst, let typeID, let fields):
            emitConstructStruct(dst: dst, typeID: typeID, fields: fields, state: state, into: &lines)
        case .constructObject(let dst, let typeID, let fields):
            emitConstructObject(dst: dst, typeID: typeID, fields: fields, state: state, into: &lines)
        case .constructSyncObject(let dst, let typeID, let fields):
            emitConstructSyncObject(dst: dst, typeID: typeID, fields: fields, state: state, into: &lines)
        case .constructUnion(let dst, let typeID, let variantIndex, let fields):
            emitConstructUnion(dst: dst, typeID: typeID, variantIndex: variantIndex, fields: fields, state: state, into: &lines)
        case .constructBuffer(let dst, let elements, let capacity):
            emitConstructBuffer(dst: dst, elements: elements, capacity: capacity, state: state, into: &lines)
        case .getField(let dst, let target, let fieldIndex):
            if case .syncObjectType = state.localType(target) {
                let dstType = state.localType(dst)
                let tmp = freshTmp()
                lines.append("    lila_sync_fields_lock(\(ctx.regName(target)));")
                if ctx.isCManagedRC(dstType) {
                    lines.append("    \(ctx.cTypeName(for: dstType)) \(tmp) = lila_retain_\(ctx.typeKey(for: dstType))(\(ctx.regName(target))->f\(fieldIndex));")
                } else {
                    lines.append("    \(ctx.cTypeName(for: dstType)) \(tmp) = \(ctx.regName(target))->f\(fieldIndex);")
                }
                lines.append("    lila_sync_fields_unlock(\(ctx.regName(target)));")
                emitAssign(dst: dst, expr: tmp, type: dstType, retainNew: false, into: &lines)
            } else {
                emitAssign(dst: dst, expr: "\(ctx.regName(target)).f\(fieldIndex)", type: state.localType(dst), retainNew: true, into: &lines)
            }
        case .getUnionTag(let dst, let target):
            lines.append("    \(ctx.regName(dst)) = (int64_t)\(ctx.regName(target)).tag;")
        case .getUnionField(let dst, let target, let fieldIndex):
            emitGetUnionField(dst: dst, target: target, fieldIndex: fieldIndex, state: state, into: &lines)
        case .refLocal(let dst, let target):
            if let ptr = state.paramPtrExpr[target] {
                lines.append("    \(ctx.regName(dst)) = \(ptr);")
            } else {
                lines.append("    \(ctx.regName(dst)) = &\(ctx.regName(target));")
            }
        case .refGlobal(let dst, let gid):
            lines.append("    \(ctx.regName(dst)) = &\(ctx.globalName(gid));")
        case .refCell(let dst, let cell):
            lines.append("    \(ctx.regName(dst)) = &\(ctx.regName(cell))->value;")
        case .refPointer(let dst, let ptr):
            let expr = pointerValueAddressExpr(ptrReg: ptr, ptrType: state.localType(ptr))
            lines.append("    \(ctx.regName(dst)) = \(expr);")
        case .refField(let dst, let baseRef, let fieldIndex, let autoDeref):
            try emitRefField(dst: dst, baseRef: baseRef, fieldIndex: fieldIndex, autoDeref: autoDeref, state: state, into: &lines)
        case .loadRef(let dst, let ref):
            blockPtrExpr[dst] = ctx.regName(ref)
            emitAssign(dst: dst, expr: "*\(ctx.regName(ref))", type: state.localType(dst), retainNew: true, into: &lines)
        case .storeRef(let ref, let src, let dropOld):
            emitStoreRef(ref: ref, src: src, dropOld: dropOld, state: state, into: &lines)
        case .swapRef(let dst, let ref, let src):
            let innerType = state.localType(dst)
            let tmp = freshTmp()
            lines.append("    { \(ctx.cTypeName(for: innerType)) \(tmp) = *\(ctx.regName(ref)); *\(ctx.regName(ref)) = \(ctx.regName(src)); \(ctx.regName(dst)) = \(tmp); }")
        case .makeLocalPtrFromRef(let dst, _, let ref):
            lines.append("    \(ctx.regName(dst)) = \(ctx.regName(ref));")
        case .allocPointer(let dst, let kind, let src):
            emitAllocPointer(dst: dst, kind: kind, src: src, state: state, into: &lines)
        case .convertPointer(let dst, let kind, let src):
            emitConvertPointer(dst: dst, kind: kind, src: src, state: state, into: &lines)
        case .derefPointer(let dst, let ptr):
            blockPtrExpr[dst] = pointerValueAddressExpr(ptrReg: ptr, ptrType: state.localType(ptr))
            emitDerefPointer(dst: dst, ptr: ptr, state: state, into: &lines)
        case .initMoveFlag(let flag, let isMoved):
            lines.append("    \(ctx.regName(flag)) = \(isMoved ? "true" : "false");")
        case .markMoved(let flag):
            lines.append("    \(ctx.regName(flag)) = true;")
        case .markLive(let flag):
            lines.append("    \(ctx.regName(flag)) = false;")
        case .checkNotMoved(let flag, let name):
            let escaped = CTypeAndHelperEmitter.escapeCString(name)
            lines.append("    lila_check_not_moved(\(ctx.regName(flag)), \"\(escaped)\");")
        case .dropValue(let src, let drop):
            emitDropValue(src: src, dropType: drop.type, into: &lines)
        case .dropIfLive(let src, let flag, let drop):
            lines.append("    if (!\(ctx.regName(flag))) {")
            emitDropValue(src: src, dropType: drop.type, into: &lines, indent: "        ")
            lines.append("    }")
        case .pushDropGuard(let reg):
            emitDropGuardPush(reg: reg, flagReg: nil, state: state, into: &lines)
        case .pushConditionalDropGuard(let reg, let flagReg):
            emitDropGuardPush(reg: reg, flagReg: flagReg, state: state, into: &lines)
        case .popDropGuard(let count):
            if count > 0 {
                lines.append("    _lila_drop_guard_count -= \(count);")
                lines.append("    if (_lila_drop_guard_count < 0) _lila_drop_guard_count = 0;")
            }
        case .pushRegion(let obj):
            if let regionExpr = extractRegionPointerExpr(reg: obj, type: state.localType(obj)) {
                lines.append("    lila_region_push(\(regionExpr));")
            }
        case .popRegion:
            lines.append("    lila_region_pop();")
        case .callDirect(let dst, let funcID, let args):
            emitCallDirect(dst: dst, funcID: funcID, args: args, state: state, blockPtrExpr: blockPtrExpr, into: &lines)
        case .callIndirect(let dst, let callee, let args):
            emitCallIndirect(dst: dst, callee: callee, args: args, state: state, into: &lines)
        case .lockMonitor(let syncObjReg):
            lines.append("    lila_monitor_enter(\(ctx.regName(syncObjReg)));")
            if state.hasMonitorTracking {
                lines.append("    if (_lila_monitor_count < \(state.monitorCapacity)) { _lila_monitors[_lila_monitor_count++] = (void*)\(ctx.regName(syncObjReg)); }")
            }
        case .unlockMonitor(let syncObjReg):
            lines.append("    lila_monitor_exit(\(ctx.regName(syncObjReg)));")
            if state.hasMonitorTracking {
                let monExpr = "(void*)\(ctx.regName(syncObjReg))"
                lines.append("    for (int64_t _lmi = _lila_monitor_count - 1; _lmi >= 0; --_lmi) {")
                lines.append("        if (_lila_monitors[_lmi] == \(monExpr)) {")
                lines.append("            for (int64_t _lmj = _lmi; _lmj + 1 < _lila_monitor_count; ++_lmj) _lila_monitors[_lmj] = _lila_monitors[_lmj + 1];")
                lines.append("            _lila_monitor_count -= 1;")
                lines.append("            break;")
                lines.append("        }")
                lines.append("    }")
            }
        case .createInvocation(let dst, let funcID, let capRegs, let argRegs):
            emitCreateInvocation(dst: dst, funcID: funcID, capRegs: capRegs, argRegs: argRegs, state: state, into: &lines)
        case .intrinsic(let dst, let op, _, let args):
            try intrinsicEmitter.emit(dst: dst, op: op, args: args, fn: state.fn, into: &lines)
        case .compileError:
            throw LilaCBackendError.unsupportedConstruct("compileError cannot be emitted in C backend")
        case .reflect:
            throw LilaCBackendError.unsupportedConstruct("reflect.* cannot be emitted in C backend")
        case .reflectMethod:
            throw LilaCBackendError.unsupportedConstruct("reflectMethod cannot be emitted in C backend")
        }
    }

    // MARK: - Instruction Helpers

    private func emitLoadConst(dst: IRReg, value: IRConst, type: IRType, into lines: inout [String]) {
        let r = ctx.regName(dst)
        switch value {
        case .int8(let v): lines.append("    \(r) = (int8_t)\(v == Int8.min ? "INT8_MIN" : String(v));")
        case .int16(let v): lines.append("    \(r) = (int16_t)\(v == Int16.min ? "INT16_MIN" : String(v));")
        case .int32(let v): lines.append("    \(r) = (int32_t)\(v == Int32.min ? "INT32_MIN" : String(v));")
        case .int64(let v): lines.append("    \(r) = \(v == Int64.min ? "INT64_MIN" : "(int64_t)\(v)LL");")
        case .uint8(let v): lines.append("    \(r) = (uint8_t)\(v)u;")
        case .uint16(let v): lines.append("    \(r) = (uint16_t)\(v)u;")
        case .uint32(let v): lines.append("    \(r) = (uint32_t)\(v)u;")
        case .uint64(let v): lines.append("    \(r) = (uint64_t)\(v)ULL;")
        case .float32(let v):
            lines.append("    \(r) = \(formatCFloat(Double(v), isFloat32: true));")
        case .float64(let v):
            lines.append("    \(r) = \(formatCFloat(v, isFloat32: false));")
        case .string(let s):
            let sym = ctx.internStringLiteral(s)
            emitAssign(dst: dst, expr: sym, type: type, retainNew: false, into: &lines)
        case .bool(let b): lines.append("    \(r) = \(b ? "true" : "false");")
        case .void: lines.append("    \(r) = (LilaUnit){0};")
        case .uninitialized:
            if case .unionType(let uid) = type {
                lines.append("    \(r) = (lila_union_\(uid)){ .tag = 0xFFFFFFFFu };")
            } else {
                lines.append("    \(r) = \(ctx.zeroExpr(for: type));")
            }
        case .invocationInfo:
            lines.append("    \(r) = (LilaUnit){0};")
        case .methodReference:
            lines.append("    \(r) = \(ctx.zeroExpr(for: type));")
        }
    }

    private func formatCFloat(_ v: Double, isFloat32: Bool) -> String {
        if v.isNaN { return isFloat32 ? "((float)NAN)" : "((double)NAN)" }
        if v.isInfinite {
            let sign = v < 0 ? "-" : ""
            return isFloat32 ? "((float)\(sign)INFINITY)" : "((double)\(sign)INFINITY)"
        }
        if v == 0.0 {
            return v.sign == .minus ? (isFloat32 ? "-0.0f" : "-0.0") : (isFloat32 ? "0.0f" : "0.0")
        }
        var digits = isFloat32 ? String(format: "%.9g", v) : String(format: "%.17g", v)
        if !digits.contains(".") && !digits.contains("e") && !digits.contains("E") {
            digits += ".0"
        }
        return isFloat32 ? "\(digits)f" : digits
    }

    private func emitUnary(dst: IRReg, op: IRUnaryOp, src: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        let d = ctx.regName(dst)
        let s = ctx.regName(src)
        let ty = state.localType(src)
        switch op {
        case .not:
            lines.append("    \(d) = !\(s);")
        case .bitNot:
            lines.append("    \(d) = (\(ctx.cTypeName(for: ty)))(~\(s));")
        case .negate:
            if ctx.isFloatType(ty) {
                lines.append("    \(d) = -\(s);")
            } else if let sfx = ctx.numericSuffix(for: ty) {
                lines.append("    \(d) = lila_neg_\(sfx)(\(s));")
            } else {
                lines.append("    \(d) = -\(s);")
            }
        }
    }

    private func emitBinary(
        dst: IRReg,
        op: IRBinaryOp,
        lhs: IRReg,
        rhs: IRReg,
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        let d = ctx.regName(dst)
        let l = ctx.regName(lhs)
        let r = ctx.regName(rhs)
        let lType = state.localType(lhs)
        let sfx = ctx.numericSuffix(for: lType)
        switch op {
        case .add:
            if ctx.isFloatType(lType) { lines.append("    \(d) = \(l) + \(r);") }
            else if let sfx { lines.append("    \(d) = lila_add_\(sfx)(\(l), \(r));") }
        case .subtract:
            if ctx.isFloatType(lType) { lines.append("    \(d) = \(l) - \(r);") }
            else if let sfx { lines.append("    \(d) = lila_sub_\(sfx)(\(l), \(r));") }
        case .multiply:
            if ctx.isFloatType(lType) { lines.append("    \(d) = \(l) * \(r);") }
            else if let sfx { lines.append("    \(d) = lila_mul_\(sfx)(\(l), \(r));") }
        case .divide:
            if lType == .float32 { lines.append("    \(d) = lila_fdiv_f32(\(l), \(r));") }
            else { lines.append("    \(d) = lila_fdiv_f64(\(l), \(r));") }
        case .intDivide:
            if let sfx { lines.append("    \(d) = lila_div_\(sfx)(\(l), \(r));") }
        case .intModulo:
            if let sfx { lines.append("    \(d) = lila_mod_\(sfx)(\(l), \(r));") }
        case .concat:
            emitAssign(dst: dst, expr: "lila_string_concat(\(l), \(r))", type: .string, retainNew: false, into: &lines)
        case .equal:
            ctx.requestEqHelper(for: lType)
            lines.append("    \(d) = lila_eq_\(ctx.typeKey(for: lType))(\(l), \(r));")
        case .notEqual:
            ctx.requestEqHelper(for: lType)
            lines.append("    \(d) = !lila_eq_\(ctx.typeKey(for: lType))(\(l), \(r));")
        case .lessThan:
            lines.append("    \(d) = \(lType == .string ? "lila_string_cmp(\(l), \(r)) < 0" : "\(l) < \(r)");")
        case .lessThanOrEqual:
            lines.append("    \(d) = \(lType == .string ? "lila_string_cmp(\(l), \(r)) <= 0" : "\(l) <= \(r)");")
        case .greaterThan:
            lines.append("    \(d) = \(lType == .string ? "lila_string_cmp(\(l), \(r)) > 0" : "\(l) > \(r)");")
        case .greaterThanOrEqual:
            lines.append("    \(d) = \(lType == .string ? "lila_string_cmp(\(l), \(r)) >= 0" : "\(l) >= \(r)");")
        case .logicalAnd:
            lines.append("    \(d) = \(l) && \(r);")
        case .logicalOr:
            lines.append("    \(d) = \(l) || \(r);")
        case .logicalXor:
            lines.append("    \(d) = (bool)(\(l) != \(r));")
        case .bitAnd:
            lines.append("    \(d) = (\(ctx.cTypeName(for: lType)))(\(l) & \(r));")
        case .bitOr:
            lines.append("    \(d) = (\(ctx.cTypeName(for: lType)))(\(l) | \(r));")
        case .bitXor:
            lines.append("    \(d) = (\(ctx.cTypeName(for: lType)))(\(l) ^ \(r));")
        case .shl:
            if let sfx { lines.append("    \(d) = lila_shl_\(sfx)(\(l), \(r));") }
        case .shr:
            if let sfx { lines.append("    \(d) = lila_shr_\(sfx)(\(l), \(r));") }
        }
    }

    private func emitNumericConvert(
        dst: IRReg,
        target: IRType,
        src: IRReg,
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        let d = ctx.regName(dst)
        let s = ctx.regName(src)
        let srcType = state.localType(src)
        if srcType == target {
            lines.append("    \(d) = \(s);")
            return
        }
        guard let srcSfx = ctx.numericSuffix(for: srcType),
              let dstSfx = ctx.numericSuffix(for: target) else {
            lines.append("    \(d) = (\(ctx.cTypeName(for: target)))\(s);")
            return
        }
        if ctx.isIntegerType(srcType) && ctx.isFloatType(target) {
            lines.append("    \(d) = (\(ctx.cTypeName(for: target)))\(s);")
        } else if srcType == .float32 && target == .float64 {
            lines.append("    \(d) = (double)\(s);")
        } else {
            lines.append("    \(d) = lila_conv_\(srcSfx)_to_\(dstSfx)(\(s));")
        }
    }

    private func emitAllocCell(dst: IRReg, initial: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        let inner = state.localType(initial)
        let key = ctx.typeKey(for: inner)
        let dropFn = (ctx.module.typeNeedsDrop(inner) || ctx.needsCRelease(inner) || CBackendContext.isInvocationOrThreadHandle(inner)) ? "lila_drop_void_\(key)" : "NULL"
        let traceFn = ctx.mayReachRegionSlot(inner) ? "lila_trace_\(key)" : "NULL"
        let tmp = freshTmp()
        lines.append("    LilaCell_\(key)* \(tmp) = (LilaCell_\(key)*)lila_cell_alloc(sizeof(LilaCell_\(key)), (uint32_t)offsetof(LilaCell_\(key), value), \(dropFn), \(traceFn));")
        if ctx.isCManagedRC(inner) {
            lines.append("    \(tmp)->value = lila_retain_\(key)(\(ctx.regName(initial)));")
        } else {
            lines.append("    \(tmp)->value = \(ctx.regName(initial));")
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitStoreCell(cell: IRReg, src: IRReg, dropOld: Bool, state: FunctionEmitState, into lines: inout [String]) {
        let inner = state.localType(src)
        let key = ctx.typeKey(for: inner)
        let c = ctx.regName(cell)
        let s = ctx.regName(src)
        if ctx.isCManagedRC(inner) {
            let tmp = freshTmp()
            lines.append("    { \(ctx.cTypeName(for: inner)) \(tmp) = lila_retain_\(key)(\(s)); lila_release_\(key)(&\(c)->value); \(c)->value = \(tmp); }")
        } else if dropOld && (ctx.module.typeNeedsDrop(inner) || ctx.needsCRelease(inner) || CBackendContext.isInvocationOrThreadHandle(inner)) {
            lines.append("    lila_drop_\(key)(&\(c)->value);")
            lines.append("    \(c)->value = \(s);")
        } else {
            lines.append("    \(c)->value = \(s);")
        }
    }

    private func emitMakeClosure(
        dst: IRReg,
        funcID: IRFuncID,
        captures: [IRReg],
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        let dstType = state.localType(dst)
        if case .function = dstType {
            usedRawFnThunkFuncIDs.insert(funcID)
            emitAssign(dst: dst, expr: ctx.rawThunkName(funcID), type: dstType, retainNew: false, into: &lines)
            return
        }
        usedClosureThunkFuncIDs.insert(funcID)
        let tmp = freshTmp()
        if captures.isEmpty {
            emitAssign(dst: dst, expr: "(LilaClosure){ (void*)\(ctx.thunkName(funcID)), NULL }", type: dstType, retainNew: false, into: &lines)
        } else {
            lines.append("    LilaClosureEnv* \(tmp) = lila_closure_env_alloc(\(captures.count));")
            for (idx, capReg) in captures.enumerated() {
                lines.append("    \(tmp)->cells[\(idx)] = lila_cell_retain(&\(ctx.regName(capReg))->header);")
            }
            emitAssign(dst: dst, expr: "(LilaClosure){ (void*)\(ctx.thunkName(funcID)), \(tmp) }", type: dstType, retainNew: false, into: &lines)
        }
    }

    private func emitConstructStruct(dst: IRReg, typeID: IRTypeID, fields: [IRReg], state: FunctionEmitState, into lines: inout [String]) {
        let tmp = freshTmp()
        lines.append("    lila_struct_\(typeID) \(tmp) = {0};")
        let st = ctx.module.structs[typeID]
        for (idx, fReg) in fields.enumerated() where idx < st.fields.count {
            let fType = st.fields[idx].irType
            if ctx.isCManagedRC(fType) {
                lines.append("    \(tmp).f\(idx) = lila_retain_\(ctx.typeKey(for: fType))(\(ctx.regName(fReg)));")
            } else {
                lines.append("    \(tmp).f\(idx) = \(ctx.regName(fReg));")
            }
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitConstructObject(dst: IRReg, typeID: IRTypeID, fields: [IRReg], state: FunctionEmitState, into lines: inout [String]) {
        let tmp = freshTmp()
        let obj = ctx.module.objects[typeID]
        lines.append("    lila_obj_\(typeID) \(tmp) = {0};")
        if obj.isIsolated {
            lines.append("    \(tmp)._region = lila_region_create();")
        }
        for (idx, fReg) in fields.enumerated() where idx < obj.fields.count {
            let fType = obj.fields[idx].irType
            if ctx.isCManagedRC(fType) {
                lines.append("    \(tmp).f\(idx) = lila_retain_\(ctx.typeKey(for: fType))(\(ctx.regName(fReg)));")
            } else {
                lines.append("    \(tmp).f\(idx) = \(ctx.regName(fReg));")
            }
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitConstructSyncObject(dst: IRReg, typeID: IRTypeID, fields: [IRReg], state: FunctionEmitState, into lines: inout [String]) {
        let tmp = freshTmp()
        let obj = ctx.module.objects[typeID]
        lines.append("    lila_sync_\(typeID)* \(tmp) = (lila_sync_\(typeID)*)calloc(1, sizeof(lila_sync_\(typeID)));")
        lines.append("    if (!\(tmp)) lila_panic(\"out of memory\");")
        lines.append("    lila_sync_init_header(&\(tmp)->_hdr, lila_sync_drop_\(typeID), NULL);")
        for (idx, fReg) in fields.enumerated() where idx < obj.fields.count {
            let fType = obj.fields[idx].irType
            if ctx.isCManagedRC(fType) {
                lines.append("    \(tmp)->f\(idx) = lila_retain_\(ctx.typeKey(for: fType))(\(ctx.regName(fReg)));")
            } else {
                lines.append("    \(tmp)->f\(idx) = \(ctx.regName(fReg));")
            }
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitCreateInvocation(
        dst: IRReg,
        funcID: IRFuncID,
        capRegs: [IRReg],
        argRegs: [IRReg],
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        usedInvocationFuncIDs.insert(funcID)
        let fnMeta = ctx.module.functions[funcID]
        let payloadName = "LilaInvPayload_\(funcID)"
        let pTmp = freshTmp()
        let invTmp = freshTmp()
        let boxTmp = freshTmp()
        lines.append("    \(payloadName)* \(pTmp) = (\(payloadName)*)calloc(1, sizeof(\(payloadName)));")
        lines.append("    if (!\(pTmp)) lila_panic(\"out of memory\");")
        if fnMeta.captureCount > 0 {
            lines.append("    \(pTmp)->env = lila_closure_env_alloc(\(capRegs.count));")
            for (idx, capReg) in capRegs.enumerated() {
                lines.append("    \(pTmp)->env->cells[\(idx)] = lila_cell_retain(&\(ctx.regName(capReg))->header);")
            }
        }
        for (idx, argReg) in argRegs.enumerated() where idx < fnMeta.params.count {
            let pType = fnMeta.params[idx].irType
            if ctx.isCManagedRC(pType) {
                lines.append("    \(pTmp)->a\(idx) = lila_retain_\(ctx.typeKey(for: pType))(\(ctx.regName(argReg)));")
            } else {
                lines.append("    \(pTmp)->a\(idx) = \(ctx.regName(argReg));")
            }
        }
        let retDropFn: String
        if fnMeta.returnIRType != .void && (ctx.module.typeNeedsDrop(fnMeta.returnIRType) || ctx.needsCRelease(fnMeta.returnIRType) || CBackendContext.isInvocationOrThreadHandle(fnMeta.returnIRType)) {
            retDropFn = "lila_drop_void_\(ctx.typeKey(for: fnMeta.returnIRType))"
        } else {
            retDropFn = "NULL"
        }
        let retSize = fnMeta.returnIRType == .void ? "0" : "sizeof(\(ctx.cTypeName(for: fnMeta.returnIRType)))"
        lines.append("    LilaInvocation* \(invTmp) = lila_invocation_create(\(pTmp), lila_inv_run_\(funcID), lila_inv_drop_unconsumed_\(funcID), \(retDropFn), \(retSize));")
        lines.append("    LilaBox_inv* \(boxTmp) = (LilaBox_inv*)calloc(1, sizeof(LilaBox_inv));")
        lines.append("    if (!\(boxTmp)) lila_panic(\"out of memory\");")
        lines.append("    atomic_init(&\(boxTmp)->header.rc, 1u);")
        lines.append("    \(boxTmp)->value = \(invTmp);")
        emitAssign(dst: dst, expr: boxTmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitConstructUnion(
        dst: IRReg,
        typeID: IRTypeID,
        variantIndex: Int,
        fields: [IRReg],
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        let tmp = freshTmp()
        let variant = ctx.module.unions[typeID].variants[variantIndex]
        lines.append("    lila_union_\(typeID) \(tmp) = {0};")
        lines.append("    \(tmp).tag = \(variantIndex)u;")
        for (idx, fReg) in fields.enumerated() where idx < variant.fields.count {
            let fType = variant.fields[idx].irType
            if ctx.isBoxedUnionField(unionID: typeID, variantIndex: variantIndex, fieldIndex: idx) {
                let box = ctx.recBoxTypeName(for: fType)
                let fKey = ctx.typeKey(for: fType)
                let boxTmp = freshTmp()
                lines.append("    \(box)* \(boxTmp) = (\(box)*)calloc(1, sizeof(\(box)));")
                lines.append("    \(boxTmp)->rc = 1;")
                if ctx.isCManagedRC(fType) {
                    lines.append("    \(boxTmp)->value = lila_retain_\(fKey)(\(ctx.regName(fReg)));")
                } else {
                    lines.append("    \(boxTmp)->value = \(ctx.regName(fReg));")
                }
                lines.append("    \(tmp).payload.v\(variantIndex).f\(idx) = \(boxTmp);")
            } else if ctx.isCManagedRC(fType) {
                lines.append("    \(tmp).payload.v\(variantIndex).f\(idx) = lila_retain_\(ctx.typeKey(for: fType))(\(ctx.regName(fReg)));")
            } else {
                lines.append("    \(tmp).payload.v\(variantIndex).f\(idx) = \(ctx.regName(fReg));")
            }
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitConstructBuffer(
        dst: IRReg,
        elements: [IRReg],
        capacity: Int,
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        if elements.isEmpty && capacity == 0 {
            emitAssign(dst: dst, expr: "lila_buffer_empty()", type: state.localType(dst), retainNew: false, into: &lines)
            return
        }
        let elemType: IRType
        if case .buffer(let inner) = state.localType(dst) {
            elemType = inner
        } else {
            elemType = .void
        }
        let eKey = ctx.typeKey(for: elemType)
        let eCT = ctx.cTypeName(for: elemType)
        let finalCap = max(capacity, elements.count)
        let retainFn = ctx.isCManagedRC(elemType) ? "lila_retain_void_\(eKey)" : "NULL"
        let dropFn = (ctx.module.typeNeedsDrop(elemType) || ctx.needsCRelease(elemType) || CBackendContext.isInvocationOrThreadHandle(elemType)) ? "lila_drop_void_\(eKey)" : "NULL"
        let traceFn = ctx.mayReachRegionSlot(elemType) ? "lila_trace_\(eKey)" : "NULL"
        let tmp = freshTmp()
        lines.append("    LilaBuffer* \(tmp) = lila_buffer_alloc(\(finalCap), sizeof(\(eCT)), \(retainFn), \(dropFn), \(traceFn));")
        for (idx, reg) in elements.enumerated() {
            if ctx.isCManagedRC(elemType) {
                lines.append("    ((\(eCT)*)\(tmp)->data)[\(idx)] = lila_retain_\(eKey)(\(ctx.regName(reg)));")
            } else {
                lines.append("    ((\(eCT)*)\(tmp)->data)[\(idx)] = \(ctx.regName(reg));")
            }
            lines.append("    \(tmp)->init_flags[\(idx)] = 1;")
        }
        emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
    }

    private func emitGetUnionField(dst: IRReg, target: IRReg, fieldIndex: Int, state: FunctionEmitState, into lines: inout [String]) {
        guard case .unionType(let uid) = state.localType(target) else { return }
        let u = ctx.module.unions[uid]
        let dstType = state.localType(dst)
        let matches = u.variants.enumerated().filter { _, v in
            v.fields.indices.contains(fieldIndex) && v.fields[fieldIndex].irType == dstType
        }
        func fieldExpr(_ vIdx: Int) -> String {
            let base = "\(ctx.regName(target)).payload.v\(vIdx).f\(fieldIndex)"
            return ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fieldIndex)
                ? "\(base)->value"
                : base
        }
        if matches.count == 1 {
            let vIdx = matches[0].offset
            emitAssign(dst: dst, expr: fieldExpr(vIdx), type: dstType, retainNew: true, into: &lines)
            return
        }
        lines.append("    switch (\(ctx.regName(target)).tag) {")
        for (vIdx, _) in matches {
            lines.append("    case \(vIdx)u:")
            emitAssign(dst: dst, expr: fieldExpr(vIdx), type: dstType, retainNew: true, into: &lines)
            lines.append("        break;")
        }
        lines.append("    default: lila_panic(\"invalid union variant tag\");")
        lines.append("    }")
    }

    private func pointerValueAddressExpr(ptrReg: IRReg, ptrType: IRType) -> String {
        let p = ctx.regName(ptrReg)
        guard case .pointer(let kind, _) = ptrType else { return p }
        switch kind {
        case .local:
            return p
        case .single, .multiple(isMutable: false):
            return "&(\(p)->value)"
        case .multiple(isMutable: true):
            return "(lila_region_check_alive(&(\(p)->header)), &(\(p)->value))"
        case .sync:
            return p
        }
    }

    private func emitRefField(
        dst: IRReg,
        baseRef: IRReg,
        fieldIndex: Int,
        autoDeref: Bool,
        state: FunctionEmitState,
        into lines: inout [String]
    ) throws {
        guard case .ref(let baseType) = state.localType(baseRef) else {
            throw LilaCBackendError.unsupportedConstruct("refField on non-ref register")
        }
        let b = ctx.regName(baseRef)
        let d = ctx.regName(dst)

        func emitDirectFieldAddr(fieldType: IRType, addrExpr: String) {
            if autoDeref, case .pointer(let kind, _) = fieldType {
                switch kind {
                case .local:
                    lines.append("    \(d) = *(\(addrExpr));")
                case .single, .multiple(isMutable: false):
                    lines.append("    \(d) = &((*(\(addrExpr)))->value);")
                case .multiple(isMutable: true):
                    lines.append("    { \(ctx.cTypeName(for: fieldType)) _sp = *(\(addrExpr)); lila_region_check_alive(&_sp->header); \(d) = &_sp->value; }")
                case .sync:
                    lines.append("    \(d) = (\(ctx.cTypeName(for: state.localType(dst))))*(\(addrExpr));")
                }
            } else {
                lines.append("    \(d) = \(addrExpr);")
            }
        }

        switch baseType {
        case .structType(let sid):
            emitDirectFieldAddr(fieldType: ctx.module.structs[sid].fields[fieldIndex].irType, addrExpr: "&(\(b)->f\(fieldIndex))")
        case .objectType(let oid):
            emitDirectFieldAddr(fieldType: ctx.module.objects[oid].fields[fieldIndex].irType, addrExpr: "&(\(b)->f\(fieldIndex))")
        case .syncObjectType(let oid):
            emitDirectFieldAddr(fieldType: ctx.module.objects[oid].fields[fieldIndex].irType, addrExpr: "&((*\(b))->f\(fieldIndex))")
        case .unionType(let uid):
            guard case .ref(let dstInner) = state.localType(dst) else {
                throw LilaCBackendError.unsupportedConstruct("refField union result must be Ref")
            }
            let u = ctx.module.unions[uid]
            let matches = u.variants.enumerated().filter { _, v in
                guard v.fields.indices.contains(fieldIndex) else { return false }
                let fType = v.fields[fieldIndex].irType
                if autoDeref, case .pointer(_, let pointee) = fType { return pointee == dstInner }
                return fType == dstInner
            }
            lines.append("    switch (\(b)->tag) {")
            for (vIdx, v) in matches {
                lines.append("    case \(vIdx)u:")
                let addrExpr: String
                if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fieldIndex) {
                    addrExpr = "&(\(b)->payload.v\(vIdx).f\(fieldIndex)->value)"
                } else {
                    addrExpr = "&(\(b)->payload.v\(vIdx).f\(fieldIndex))"
                }
                emitDirectFieldAddr(fieldType: v.fields[fieldIndex].irType, addrExpr: addrExpr)
                lines.append("        break;")
            }
            lines.append("    default: lila_panic(\"invalid union variant tag in refField\");")
            lines.append("    }")
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            throw LilaCBackendError.unsupportedConstruct("refField on unsupported base type '\(baseType.displayName)'")
        }
    }

    private func emitStoreRef(ref: IRReg, src: IRReg, dropOld: Bool, state: FunctionEmitState, into lines: inout [String]) {
        let inner = state.localType(src)
        let key = ctx.typeKey(for: inner)
        let r = ctx.regName(ref)
        let s = ctx.regName(src)
        if ctx.isCManagedRC(inner) {
            let tmp = freshTmp()
            lines.append("    { \(ctx.cTypeName(for: inner)) \(tmp) = lila_retain_\(key)(\(s)); lila_release_\(key)(\(r)); *\(r) = \(tmp); }")
        } else if dropOld && (ctx.module.typeNeedsDrop(inner) || ctx.needsCRelease(inner) || CBackendContext.isInvocationOrThreadHandle(inner)) {
            lines.append("    lila_drop_\(key)(\(r));")
            lines.append("    *\(r) = \(s);")
        } else {
            lines.append("    *\(r) = \(s);")
        }
    }

    private func emitAllocPointer(dst: IRReg, kind: IRPointerKind, src: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        let pointee = state.localType(src)
        let pKey = ctx.typeKey(for: pointee)
        let d = ctx.regName(dst)
        let s = ctx.regName(src)
        switch kind {
        case .single, .multiple(isMutable: false):
            let tmp = freshTmp()
            lines.append("    LilaBox_\(pKey)* \(tmp) = (LilaBox_\(pKey)*)calloc(1, sizeof(LilaBox_\(pKey)));")
            lines.append("    if (!\(tmp)) lila_panic(\"out of memory\");")
            lines.append("    atomic_init(&\(tmp)->header.rc, 1u);")
            if ctx.isCManagedRC(pointee) {
                lines.append("    \(tmp)->value = lila_retain_\(pKey)(\(s));")
            } else {
                lines.append("    \(tmp)->value = \(s);")
            }
            emitAssign(dst: dst, expr: tmp, type: state.localType(dst), retainNew: false, into: &lines)
        case .multiple(isMutable: true):
            let dropFn = (ctx.module.typeNeedsDrop(pointee) || ctx.needsCRelease(pointee) || CBackendContext.isInvocationOrThreadHandle(pointee)) ? "lila_drop_void_\(pKey)" : "NULL"
            let traceFn = ctx.mayReachRegionSlot(pointee) ? "lila_trace_\(pKey)" : "NULL"
            let rTmp = freshTmp()
            let sTmp = freshTmp()
            lines.append("    LilaRegion* \(rTmp) = lila_region_top();")
            lines.append("    LilaSlot_\(pKey)* \(sTmp) = (LilaSlot_\(pKey)*)lila_region_alloc_slot(\(rTmp), sizeof(LilaSlot_\(pKey)), (uint32_t)offsetof(LilaSlot_\(pKey), value), \(traceFn), \(dropFn));")
            if ctx.isCManagedRC(pointee) {
                lines.append("    \(sTmp)->value = lila_retain_\(pKey)(\(s));")
            } else {
                lines.append("    \(sTmp)->value = \(s);")
            }
            // Root newly allocated slot in `dst` BEFORE potentially triggering GC.
            lines.append("    \(d) = \(sTmp);")
            lines.append("    lila_region_maybe_gc(\(rTmp));")
        case .local, .sync:
            lines.append("    \(d) = &\(s);")
        }
    }

    private func emitConvertPointer(dst: IRReg, kind: IRPointerKind, src: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        let srcType = state.localType(src)
        guard case .pointer(let srcKind, let pointee) = srcType else { return }
        let pKey = ctx.typeKey(for: pointee)
        let d = ctx.regName(dst)
        let s = ctx.regName(src)

        if kind == .multiple(isMutable: true), srcKind == .single(isMutable: true) {
            // Absorb single mut ptr into active region heap without dropping inner value.
            let rTmp = freshTmp()
            let sTmp = freshTmp()
            lines.append("    if (!\(s) || \(s)->header.cleaned_up) lila_panic(\"use of moved 'single mut ptr' during absorption\");")
            lines.append("    LilaRegion* \(rTmp) = lila_region_top();")
            lines.append("    LilaSlot_\(pKey)* \(sTmp) = (LilaSlot_\(pKey)*)lila_region_alloc_slot(\(rTmp), sizeof(LilaSlot_\(pKey)), (uint32_t)offsetof(LilaSlot_\(pKey), value), \(ctx.mayReachRegionSlot(pointee) ? "lila_trace_\(pKey)" : "NULL"), \((ctx.module.typeNeedsDrop(pointee) || ctx.needsCRelease(pointee)) ? "lila_drop_void_\(pKey)" : "NULL"));")
            lines.append("    \(sTmp)->value = \(s)->value;")
            lines.append("    \(s)->header.cleaned_up = 1;")
            lines.append("    if (atomic_fetch_sub_explicit(&\(s)->header.rc, 1u, memory_order_acq_rel) == 1u) free(\(s));")
            lines.append("    \(d) = \(sTmp);")
            lines.append("    lila_region_maybe_gc(\(rTmp));")
            return
        }

        if kind.isLocal {
            lines.append("    \(d) = \(pointerValueAddressExpr(ptrReg: src, ptrType: srcType));")
            return
        }

        if kind == .multiple(isMutable: false), srcKind.isSingle {
            // Ownership transfers directly into the shared RC box (`rc` is already 1).
            emitAssign(dst: dst, expr: s, type: state.localType(dst), retainNew: false, into: &lines)
            return
        }

        if kind == .multiple(isMutable: false), srcKind == .multiple(isMutable: false) {
            emitAssign(dst: dst, expr: s, type: state.localType(dst), retainNew: true, into: &lines)
            return
        }

        lines.append("    \(d) = \(s);")
    }

    private func emitDerefPointer(dst: IRReg, ptr: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        let ptrType = state.localType(ptr)
        let dstType = state.localType(dst)
        let p = ctx.regName(ptr)
        guard case .pointer(let kind, _) = ptrType else { return }
        let expr: String
        switch kind {
        case .local:
            expr = "*\(p)"
        case .single, .multiple(isMutable: false):
            expr = "\(p)->value"
        case .multiple(isMutable: true):
            lines.append("    lila_region_check_alive(&\(p)->header);")
            expr = "\(p)->value"
        case .sync:
            expr = "*\(p)"
        }
        emitAssign(dst: dst, expr: expr, type: dstType, retainNew: true, into: &lines)
    }

    private func emitDropValue(src: IRReg, dropType: IRType, into lines: inout [String], indent: String = "    ") {
        let key = ctx.typeKey(for: dropType)
        if ctx.module.typeNeedsDrop(dropType) || ctx.needsCRelease(dropType) || CBackendContext.isInvocationOrThreadHandle(dropType) {
            lines.append("\(indent)lila_drop_\(key)(&\(ctx.regName(src)));")
        }
    }

    private func emitDisarmDropGuard(reg: IRReg, state: FunctionEmitState, into lines: inout [String]) {
        guard state.hasTrapFrame else { return }
        let addr = "(void*)&\(ctx.regName(reg))"
        lines.append("    for (int64_t _dgi = 0; _dgi < _lila_drop_guard_count; ++_dgi) {")
        lines.append("        if (_lila_drop_guards[_dgi].slot == \(addr)) { _lila_drop_guards[_dgi].drop_fn = NULL; }")
        lines.append("    }")
    }

    private func emitCallDirect(
        dst: IRReg,
        funcID: IRFuncID,
        args: [IRReg],
        state: FunctionEmitState,
        blockPtrExpr: [IRReg: String],
        into lines: inout [String]
    ) {
        let callee = ctx.module.functions[funcID]
        for (idx, argReg) in args.enumerated()
        where idx < callee.params.count && callee.params[idx].passMode == .ownedTransfer {
            emitDisarmDropGuard(reg: argReg, state: state, into: &lines)
        }
        let callArgs = args.enumerated().map { idx, argReg -> String in
            if idx < callee.params.count && ctx.isPassedByConstPtr(callee.params[idx]) {
                return blockPtrExpr[argReg] ?? state.paramPtrExpr[argReg] ?? "&\(ctx.regName(argReg))"
            }
            return ctx.regName(argReg)
        }.joined(separator: ", ")
        let callExpr = "\(ctx.funcName(funcID))(\(callArgs))"
        if callee.returnIRType == .void {
            lines.append("    \(callExpr);")
        } else {
            emitAssign(dst: dst, expr: callExpr, type: state.localType(dst), retainNew: false, into: &lines)
        }
    }

    private func destinationReg(of inst: IRInst) -> IRReg? {
        switch inst {
        case .loadConst(let d, _), .copy(let d, _), .unary(let d, _, _), .binary(let d, _, _, _),
             .numericConvert(let d, _, _), .loadGlobal(let d, _), .takeGlobal(let d, _, _),
             .allocCell(let d, _), .loadCell(let d, _), .makeClosure(let d, _, _), .loadCapture(let d, _),
             .constructStruct(let d, _, _), .constructObject(let d, _, _), .constructSyncObject(let d, _, _),
             .constructUnion(let d, _, _, _), .constructBuffer(let d, _, _),
             .getField(let d, _, _), .getUnionTag(let d, _), .getUnionField(let d, _, _),
             .refLocal(let d, _), .refGlobal(let d, _), .refCell(let d, _), .refPointer(let d, _),
             .refField(let d, _, _, _), .loadRef(let d, _), .swapRef(let d, _, _),
             .makeLocalPtrFromRef(let d, _, _), .allocPointer(let d, _, _), .convertPointer(let d, _, _),
             .derefPointer(let d, _), .initMoveFlag(let d, _),
             .callDirect(let d, _, _), .callIndirect(let d, _, _),
             .createInvocation(let d, _, _, _), .intrinsic(let d, _, _, _),
             .reflect(let d, _, _, _), .reflectMethod(let d, _, _, _, _):
            return d
        case .storeGlobal, .markGlobalMoved, .storeCell, .storeRef,
             .markMoved, .markLive, .checkNotMoved,
             .dropValue, .dropIfLive, .pushDropGuard, .pushConditionalDropGuard, .popDropGuard,
             .pushRegion, .popRegion, .lockMonitor, .unlockMonitor, .compileError:
            return nil
        }
    }

    private func emitCallIndirect(
        dst: IRReg,
        callee: IRReg,
        args: [IRReg],
        state: FunctionEmitState,
        into lines: inout [String]
    ) {
        var calleeType = state.localType(callee)
        var calleeExpr = ctx.regName(callee)
        while case .pointer(let kind, let pointee) = calleeType {
            switch kind {
            case .local, .sync:
                calleeExpr = "(*(\(calleeExpr)))"
            case .single, .multiple(isMutable: false):
                calleeExpr = "((\(calleeExpr))->value)"
            case .multiple(isMutable: true):
                lines.append("    lila_region_check_alive(&(\(calleeExpr))->header);")
                calleeExpr = "((\(calleeExpr))->value)"
            }
            calleeType = pointee
        }
        let closureExpr: String
        let sig: IRFunctionSignature
        switch calleeType {
        case .function(let fnSig):
            let callExpr = "(\(calleeExpr))(\(args.map { ctx.regName($0) }.joined(separator: ", ")))"
            if fnSig.returnType == .void {
                lines.append("    \(callExpr);")
            } else {
                emitAssign(dst: dst, expr: callExpr, type: state.localType(dst), retainNew: false, into: &lines)
            }
            return
        case .erasedClosure(let s):
            closureExpr = calleeExpr
            sig = s
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            lines.append("    lila_panic(\"callIndirect on non-function value\");")
            return
        }
        let retCT = ctx.cTypeName(for: sig.returnType, isReturn: true)
        let fnParamTypes = (["LilaClosureEnv*"] + sig.params.map { ctx.cTypeName(for: $0) }).joined(separator: ", ")
        let tmp = freshTmp()
        lines.append("    LilaClosure \(tmp) = \(closureExpr);")
        let callArgs = (["\(tmp).env"] + args.map { ctx.regName($0) }).joined(separator: ", ")
        let callExpr = "((\(retCT) (*)(\(fnParamTypes)))\(tmp).fn)(\(callArgs))"
        if sig.returnType == .void {
            lines.append("    \(callExpr);")
        } else {
            emitAssign(dst: dst, expr: callExpr, type: state.localType(dst), retainNew: false, into: &lines)
        }
    }

}

private extension IRType {
    var isFunctionType: Bool {
        if case .function = self { return true }
        if case .erasedClosure = self { return true }
        return false
    }
}
