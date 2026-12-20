// IRVerifier.swift
//
// Structural, bounds, def-before-use, and drop-guard / monitor / region balance
// verifier for lowered `IRModule` graphs before bytecode compilation or native codegen.

import Foundation

public enum IRVerificationError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidModuleIndex(kind: String, index: Int, count: Int, detail: String)
    case mismatchedID(kind: String, expected: Int, actual: Int)
    case emptyFunctionCFG(funcID: IRFuncID, name: String)
    case duplicateParamRegister(funcID: IRFuncID, name: String, reg: IRReg)
    case outOfBoundsRegister(funcID: IRFuncID, name: String, blockID: IRBlockID?, reg: IRReg, count: Int)
    case outOfBoundsBlock(funcID: IRFuncID, name: String, fromBlock: IRBlockID, targetBlock: IRBlockID, count: Int)
    case outOfBoundsOperandID(funcID: IRFuncID, name: String, blockID: IRBlockID, kind: String, id: Int, count: Int)
    case undefinedRegisterUse(funcID: IRFuncID, name: String, blockID: IRBlockID, reg: IRReg)
    case unbalancedDropGuard(funcID: IRFuncID, name: String, blockID: IRBlockID, detail: String)
    case unbalancedMonitor(funcID: IRFuncID, name: String, blockID: IRBlockID, detail: String)
    case unbalancedRegion(funcID: IRFuncID, name: String, blockID: IRBlockID, detail: String)

    public var description: String {
        switch self {
        case .invalidModuleIndex(let kind, let index, let count, let detail):
            return "IR verification error: invalid \(kind) index \(index) (count \(count)) in \(detail)"
        case .mismatchedID(let kind, let expected, let actual):
            return "IR verification error: \(kind) has mismatched id \(actual) (expected \(expected))"
        case .emptyFunctionCFG(let funcID, let name):
            return "IR verification error: function '\(name)' (#\(funcID)) has no basic blocks"
        case .duplicateParamRegister(let funcID, let name, let reg):
            return "IR verification error: function '\(name)' (#\(funcID)) lists duplicate parameter register %r\(reg)"
        case .outOfBoundsRegister(let funcID, let name, let blockID, let reg, let count):
            let loc = blockID.map { "bb\($0)" } ?? "signature"
            return "IR verification error: register %r\(reg) out of bounds (locals \(count)) in '\(name)' (#\(funcID)) at \(loc)"
        case .outOfBoundsBlock(let funcID, let name, let fromBlock, let targetBlock, let count):
            return "IR verification error: target bb\(targetBlock) out of bounds (blocks \(count)) in '\(name)' (#\(funcID)) from bb\(fromBlock)"
        case .outOfBoundsOperandID(let funcID, let name, let blockID, let kind, let id, let count):
            return "IR verification error: \(kind) id \(id) out of bounds (count \(count)) in '\(name)' (#\(funcID)) at bb\(blockID)"
        case .undefinedRegisterUse(let funcID, let name, let blockID, let reg):
            return "IR verification error: use of undefined register %r\(reg) in '\(name)' (#\(funcID)) at bb\(blockID)"
        case .unbalancedDropGuard(let funcID, let name, let blockID, let detail):
            return "IR verification error: unbalanced drop guard in '\(name)' (#\(funcID)) at bb\(blockID): \(detail)"
        case .unbalancedMonitor(let funcID, let name, let blockID, let detail):
            return "IR verification error: unbalanced monitor lock in '\(name)' (#\(funcID)) at bb\(blockID): \(detail)"
        case .unbalancedRegion(let funcID, let name, let blockID, let detail):
            return "IR verification error: unbalanced region in '\(name)' (#\(funcID)) at bb\(blockID): \(detail)"
        }
    }
}

public enum IRVerifier {
    public static func verify(_ module: IRModule, startingAtFunction: Int = 0) throws {
        try verifyModuleMetadata(module)
        let start = max(0, startingAtFunction)
        guard start < module.functions.count else { return }
        for fid in start..<module.functions.count {
            try verify(function: module.functions[fid], in: module)
        }
    }

    public static func verify(function fn: IRFunction, in module: IRModule) throws {
        guard !fn.blocks.isEmpty else {
            throw IRVerificationError.emptyFunctionCFG(funcID: fn.id, name: fn.name)
        }

        for (idx, block) in fn.blocks.enumerated() where block.id != idx {
            throw IRVerificationError.mismatchedID(kind: "block in '\(fn.name)'", expected: idx, actual: block.id)
        }

        for (idx, local) in fn.locals.enumerated() where local.reg != idx {
            throw IRVerificationError.mismatchedID(kind: "local register in '\(fn.name)'", expected: idx, actual: local.reg)
        }

        let regCount = fn.locals.count
        var seenParamRegs = Set<IRReg>()
        for reg in fn.paramRegs {
            guard reg >= 0 && reg < regCount else {
                throw IRVerificationError.outOfBoundsRegister(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: nil,
                    reg: reg,
                    count: regCount
                )
            }
            guard seenParamRegs.insert(reg).inserted else {
                throw IRVerificationError.duplicateParamRegister(funcID: fn.id, name: fn.name, reg: reg)
            }
        }

        // 1. Validate bounds for all instructions and terminators in every block.
        for block in fn.blocks {
            for inst in block.instructions {
                try verifyOperandBounds(inst, in: fn, blockID: block.id, module: module)
            }
            try verifyTerminatorBounds(block.terminator, in: fn, blockID: block.id, module: module)
        }

        // 2. Forward dataflow over reachable blocks starting at bb0.
        try verifyCFGDataflow(function: fn)
    }

    // MARK: - Module Metadata Verification

    private static func checkModuleIndex(
        _ index: Int,
        count: Int,
        kind: String,
        detail: @autoclosure () -> String
    ) throws {
        guard index >= 0 && index < count else {
            throw IRVerificationError.invalidModuleIndex(
                kind: kind,
                index: index,
                count: count,
                detail: detail()
            )
        }
    }

    private static func checkOptionalFuncID(
        _ funcID: IRFuncID?,
        funcCount: Int,
        detail: @autoclosure () -> String
    ) throws {
        guard let funcID else { return }
        try checkModuleIndex(funcID, count: funcCount, kind: "funcID", detail: detail())
    }

    private static func verifyObjectMetadata(_ obj: IRObjectLayout, funcCount: Int) throws {
        try checkOptionalFuncID(obj.initFunc, funcCount: funcCount, detail: "object '\(obj.name)' initFunc")
        try checkOptionalFuncID(obj.deinitFunc, funcCount: funcCount, detail: "object '\(obj.name)' deinitFunc")
        for field in obj.fields {
            try checkOptionalFuncID(
                field.defaultFunc,
                funcCount: funcCount,
                detail: "object '\(obj.name)' field '\(field.name)' defaultFunc"
            )
        }
        // Sort so diagnostics for malformed IR do not depend on Dictionary iteration order.
        for method in obj.methods.values.sorted(by: { $0.name < $1.name }) {
            try checkModuleIndex(
                method.funcID,
                count: funcCount,
                kind: "funcID",
                detail: "object '\(obj.name)' method '\(method.name)'"
            )
        }
    }

    private static func verifyUnionMetadata(_ union: IRUnionLayout, funcCount: Int) throws {
        for method in union.methods.values.sorted(by: { $0.name < $1.name }) {
            try checkModuleIndex(
                method.funcID,
                count: funcCount,
                kind: "funcID",
                detail: "union '\(union.name)' method '\(method.name)'"
            )
        }
    }

    private static func verifyModuleMetadata(_ module: IRModule) throws {
        let funcCount = module.functions.count
        let globalCount = module.globals.count

        if let mainID = module.mainFuncID {
            try checkModuleIndex(mainID, count: funcCount, kind: "mainFuncID", detail: "module.mainFuncID")
        }

        for gid in module.globalInitOrder {
            try checkModuleIndex(gid, count: globalCount, kind: "globalID", detail: "module.globalInitOrder")
        }

        for (idx, st) in module.structs.enumerated() {
            guard st.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "struct", expected: idx, actual: st.id)
            }
            try checkOptionalFuncID(st.deinitFunc, funcCount: funcCount, detail: "struct '\(st.name)' deinitFunc")
        }

        for (idx, obj) in module.objects.enumerated() {
            guard obj.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "object", expected: idx, actual: obj.id)
            }
            try verifyObjectMetadata(obj, funcCount: funcCount)
        }

        for (idx, union) in module.unions.enumerated() {
            guard union.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "union", expected: idx, actual: union.id)
            }
            try verifyUnionMetadata(union, funcCount: funcCount)
        }

        for (idx, g) in module.globals.enumerated() {
            guard g.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "global", expected: idx, actual: g.id)
            }
            try checkOptionalFuncID(g.initFunc, funcCount: funcCount, detail: "global '\(g.name)' initFunc")
        }

        for (idx, fn) in module.functions.enumerated() where fn.id != idx {
            throw IRVerificationError.mismatchedID(kind: "function", expected: idx, actual: fn.id)
        }
    }

    // MARK: - Operand Bounds Verification

    private static func checkReg(_ reg: IRReg, in fn: IRFunction, blockID: IRBlockID) throws {
        guard reg >= 0 && reg < fn.locals.count else {
            throw IRVerificationError.outOfBoundsRegister(
                funcID: fn.id,
                name: fn.name,
                blockID: blockID,
                reg: reg,
                count: fn.locals.count
            )
        }
    }

    private static func checkID(_ id: Int, count: Int, kind: String, in fn: IRFunction, blockID: IRBlockID) throws {
        guard id >= 0 && id < count else {
            throw IRVerificationError.outOfBoundsOperandID(
                funcID: fn.id,
                name: fn.name,
                blockID: blockID,
                kind: kind,
                id: id,
                count: count
            )
        }
    }

    private static func verifyOperandBounds(
        _ inst: IRInst,
        in fn: IRFunction,
        blockID: IRBlockID,
        module: IRModule
    ) throws {
        let (uses, defs) = regsUsedAndDefined(inst)
        for r in uses { try checkReg(r, in: fn, blockID: blockID) }
        for r in defs { try checkReg(r, in: fn, blockID: blockID) }

        switch inst {
        case .loadGlobal(_, let gid), .storeGlobal(let gid, _), .takeGlobal(_, let gid, _),
             .markGlobalMoved(let gid, _), .refGlobal(_, let gid):
            try checkID(gid, count: module.globals.count, kind: "globalID", in: fn, blockID: blockID)

        case .makeClosure(_, let fid, _), .callDirect(_, let fid, _), .createInvocation(_, let fid, _, _):
            try checkID(fid, count: module.functions.count, kind: "funcID", in: fn, blockID: blockID)

        case .loadCapture(_, let index):
            try checkID(index, count: fn.captureCount, kind: "captureIndex", in: fn, blockID: blockID)

        case .constructStruct(_, let typeID, _):
            try checkID(typeID, count: module.structs.count, kind: "structTypeID", in: fn, blockID: blockID)

        case .constructObject(_, let typeID, _),
             .constructSyncObject(_, let typeID, _):
            try checkID(typeID, count: module.objects.count, kind: "objectTypeID", in: fn, blockID: blockID)

        case .constructUnion(_, let typeID, let variantIndex, _):
            try checkID(typeID, count: module.unions.count, kind: "unionTypeID", in: fn, blockID: blockID)
            try checkID(variantIndex, count: module.unions[typeID].variants.count, kind: "variantIndex", in: fn, blockID: blockID)

        case .getField(_, let target, let fieldIndex):
            try validateAggregateFieldIndex(fieldIndex, targetReg: target, in: fn, blockID: blockID, module: module)

        case .getUnionField(_, let target, let fieldIndex):
            try validateUnionFieldIndex(fieldIndex, targetReg: target, in: fn, blockID: blockID, module: module)

        case .refField(_, let baseRef, let fieldIndex, _):
            try validateAggregateFieldIndex(fieldIndex, targetReg: baseRef, in: fn, blockID: blockID, module: module)

        case .loadConst, .copy, .unary, .binary, .numericConvert,
             .allocCell, .loadCell, .storeCell,
             .constructBuffer, .getUnionTag,
             .refLocal, .refCell, .refPointer, .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
             .allocPointer, .convertPointer, .derefPointer,
             .initMoveFlag, .markMoved, .markLive, .checkNotMoved, .dropValue, .dropIfLive,
             .pushDropGuard, .popDropGuard, .pushRegion, .popRegion,
             .callIndirect, .lockMonitor, .unlockMonitor, .intrinsic, .compileError,
             .reflect, .reflectMethod:
            break
        }
    }

    private static func nominalIRType(_ type: IRType) -> IRType? {
        switch type {
        case .structType, .objectType, .syncObjectType, .unionType:
            return type
        case .pointer(_, let inner), .ref(let inner), .captureCell(let inner):
            return nominalIRType(inner)
        default:
            return nil
        }
    }

    private static func validateAggregateFieldIndex(
        _ fieldIndex: Int,
        targetReg: IRReg,
        in fn: IRFunction,
        blockID: IRBlockID,
        module: IRModule
    ) throws {
        let targetType = fn.locals[targetReg].type
        guard let nominal = nominalIRType(targetType) else { return }
        switch nominal {
        case .structType(let id):
            guard module.structs.indices.contains(id) else { return }
            try checkID(fieldIndex, count: module.structs[id].fields.count, kind: "fieldIndex", in: fn, blockID: blockID)
        case .objectType(let id), .syncObjectType(let id):
            guard module.objects.indices.contains(id) else { return }
            try checkID(fieldIndex, count: module.objects[id].fields.count, kind: "fieldIndex", in: fn, blockID: blockID)
        default:
            return
        }
    }

    private static func validateUnionFieldIndex(
        _ fieldIndex: Int,
        targetReg: IRReg,
        in fn: IRFunction,
        blockID: IRBlockID,
        module: IRModule
    ) throws {
        let targetType = fn.locals[targetReg].type
        guard let nominal = nominalIRType(targetType),
              case .unionType(let id) = nominal,
              module.unions.indices.contains(id) else {
            return
        }
        let maxFields = module.unions[id].variants.map(\.fields.count).max() ?? 0
        try checkID(fieldIndex, count: maxFields, kind: "fieldIndex", in: fn, blockID: blockID)
    }

    private static func checkBlockTarget(
        _ target: IRBlockID,
        in fn: IRFunction,
        fromBlock: IRBlockID
    ) throws {
        let blockCount = fn.blocks.count
        guard target >= 0 && target < blockCount else {
            throw IRVerificationError.outOfBoundsBlock(
                funcID: fn.id,
                name: fn.name,
                fromBlock: fromBlock,
                targetBlock: target,
                count: blockCount
            )
        }
    }

    private static func verifyTerminatorBounds(
        _ term: IRTerminator,
        in fn: IRFunction,
        blockID: IRBlockID,
        module: IRModule
    ) throws {
        switch term {
        case .jump(let target):
            try checkBlockTarget(target, in: fn, fromBlock: blockID)
        case .branch(let cond, let thenBlock, let elseBlock):
            try checkReg(cond, in: fn, blockID: blockID)
            try checkBlockTarget(thenBlock, in: fn, fromBlock: blockID)
            try checkBlockTarget(elseBlock, in: fn, fromBlock: blockID)
        case .switchTag(let tag, let cases, let defaultBlock):
            try checkReg(tag, in: fn, blockID: blockID)
            if let nominal = nominalIRType(fn.locals[tag].type),
               case .unionType(let id) = nominal,
               module.unions.indices.contains(id) {
                let variantCount = module.unions[id].variants.count
                for c in cases {
                    try checkID(c.variantIndex, count: variantCount, kind: "variantIndex", in: fn, blockID: blockID)
                }
            }
            for c in cases {
                try checkBlockTarget(c.block, in: fn, fromBlock: blockID)
            }
            try checkBlockTarget(defaultBlock, in: fn, fromBlock: blockID)
        case .returnValue(let reg):
            if let reg {
                try checkReg(reg, in: fn, blockID: blockID)
            }
        case .unreachable:
            break
        }
    }

    // MARK: - Forward Dataflow & Stack Balance

    private struct BlockEntryState {
        var defined: Set<IRReg>
        let dropGuardDepth: Int
        let monitorStack: [IRReg]
        let regionDepth: Int
    }

    private static func undefinedUseError(
        _ reg: IRReg,
        in fn: IRFunction,
        blockID: IRBlockID
    ) -> IRVerificationError {
        IRVerificationError.undefinedRegisterUse(
            funcID: fn.id,
            name: fn.name,
            blockID: blockID,
            reg: reg
        )
    }

    private static func applyInstructionEffects(
        _ inst: IRInst,
        blockID: IRBlockID,
        fn: IRFunction,
        defined: inout Set<IRReg>,
        dropGuardDepth: inout Int,
        monitorStack: inout [IRReg],
        regionDepth: inout Int
    ) throws {
        let (uses, defs) = regsUsedAndDefined(inst)
        for reg in uses where !defined.contains(reg) {
            throw undefinedUseError(reg, in: fn, blockID: blockID)
        }

        switch inst {
        case .pushDropGuard:
            dropGuardDepth += 1
        case .popDropGuard(let count):
            guard count >= 0 && dropGuardDepth >= count else {
                throw IRVerificationError.unbalancedDropGuard(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "popDropGuard(\(count)) with active depth \(dropGuardDepth)"
                )
            }
            dropGuardDepth -= count
        case .lockMonitor(let syncObj):
            monitorStack.append(syncObj)
        case .unlockMonitor(let syncObj):
            guard let top = monitorStack.last, top == syncObj else {
                let expected = monitorStack.last.map { "%r\($0)" } ?? "<empty>"
                throw IRVerificationError.unbalancedMonitor(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "unlockMonitor(%r\(syncObj)) does not match active top \(expected)"
                )
            }
            monitorStack.removeLast()
        case .pushRegion:
            regionDepth += 1
        case .popRegion:
            guard regionDepth > 0 else {
                throw IRVerificationError.unbalancedRegion(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "popRegion with active region depth 0"
                )
            }
            regionDepth -= 1
        case .loadConst, .copy, .unary, .binary, .numericConvert,
             .loadGlobal, .storeGlobal, .takeGlobal, .markGlobalMoved,
             .allocCell, .loadCell, .storeCell, .makeClosure, .loadCapture,
             .constructStruct, .constructObject, .constructSyncObject, .constructUnion,
             .constructBuffer, .getField, .getUnionTag, .getUnionField,
             .refLocal, .refGlobal, .refCell, .refPointer, .refField,
             .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
             .allocPointer, .convertPointer, .derefPointer,
             .initMoveFlag, .markMoved, .markLive, .checkNotMoved,
             .dropValue, .dropIfLive,
             .callDirect, .callIndirect, .createInvocation, .intrinsic,
             .compileError, .reflect, .reflectMethod:
            break
        }

        defined.formUnion(defs)
    }

    private static func dataflowSuccessors(
        of terminator: IRTerminator,
        blockID: IRBlockID,
        fn: IRFunction,
        defined: Set<IRReg>,
        dropGuardDepth: Int,
        monitorStack: [IRReg],
        regionDepth: Int
    ) throws -> [IRBlockID] {
        switch terminator {
        case .jump(let target):
            return [target]
        case .branch(let cond, let thenBlock, let elseBlock):
            guard defined.contains(cond) else {
                throw undefinedUseError(cond, in: fn, blockID: blockID)
            }
            return [thenBlock, elseBlock]
        case .switchTag(let tag, let cases, let defaultBlock):
            guard defined.contains(tag) else {
                throw undefinedUseError(tag, in: fn, blockID: blockID)
            }
            return cases.map(\.block) + [defaultBlock]
        case .returnValue(let reg):
            if let reg, !defined.contains(reg) {
                throw undefinedUseError(reg, in: fn, blockID: blockID)
            }
            if dropGuardDepth != 0 {
                throw IRVerificationError.unbalancedDropGuard(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "return with dropGuardDepth \(dropGuardDepth) (expected 0)"
                )
            }
            if !monitorStack.isEmpty {
                throw IRVerificationError.unbalancedMonitor(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "return with \(monitorStack.count) active monitor lock(s)"
                )
            }
            if regionDepth != 0 {
                throw IRVerificationError.unbalancedRegion(
                    funcID: fn.id,
                    name: fn.name,
                    blockID: blockID,
                    detail: "return with regionDepth \(regionDepth) (expected 0)"
                )
            }
            return []
        case .unreachable:
            return []
        }
    }

    private static func verifyCFGDataflow(function fn: IRFunction) throws {
        var entryStates = Array<BlockEntryState?>(repeating: nil, count: fn.blocks.count)
        entryStates[0] = BlockEntryState(
            defined: Set(fn.paramRegs),
            dropGuardDepth: 0,
            monitorStack: [],
            regionDepth: 0
        )

        var worklist: [IRBlockID] = [0]
        var inWorklist = Set<IRBlockID>([0])

        while !worklist.isEmpty {
            let blockID = worklist.removeFirst()
            inWorklist.remove(blockID)

            guard let entry = entryStates[blockID] else { continue }
            var defined = entry.defined
            var dropGuardDepth = entry.dropGuardDepth
            var monitorStack = entry.monitorStack
            var regionDepth = entry.regionDepth

            let block = fn.blocks[blockID]
            for inst in block.instructions {
                try applyInstructionEffects(
                    inst,
                    blockID: blockID,
                    fn: fn,
                    defined: &defined,
                    dropGuardDepth: &dropGuardDepth,
                    monitorStack: &monitorStack,
                    regionDepth: &regionDepth
                )
            }

            let successors = try dataflowSuccessors(
                of: block.terminator,
                blockID: blockID,
                fn: fn,
                defined: defined,
                dropGuardDepth: dropGuardDepth,
                monitorStack: monitorStack,
                regionDepth: regionDepth
            )

            for succ in successors {
                if let existing = entryStates[succ] {
                    if existing.dropGuardDepth != dropGuardDepth {
                        throw IRVerificationError.unbalancedDropGuard(
                            funcID: fn.id,
                            name: fn.name,
                            blockID: succ,
                            detail: "predecessor bb\(blockID) has depth \(dropGuardDepth), expected \(existing.dropGuardDepth)"
                        )
                    }
                    if existing.monitorStack != monitorStack {
                        throw IRVerificationError.unbalancedMonitor(
                            funcID: fn.id,
                            name: fn.name,
                            blockID: succ,
                            detail: "predecessor bb\(blockID) monitor stack mismatch"
                        )
                    }
                    if existing.regionDepth != regionDepth {
                        throw IRVerificationError.unbalancedRegion(
                            funcID: fn.id,
                            name: fn.name,
                            blockID: succ,
                            detail: "predecessor bb\(blockID) has region depth \(regionDepth), expected \(existing.regionDepth)"
                        )
                    }
                    let narrowed = existing.defined.intersection(defined)
                    guard narrowed != existing.defined else { continue }
                    entryStates[succ] = BlockEntryState(
                        defined: narrowed,
                        dropGuardDepth: existing.dropGuardDepth,
                        monitorStack: existing.monitorStack,
                        regionDepth: existing.regionDepth
                    )
                } else {
                    entryStates[succ] = BlockEntryState(
                        defined: defined,
                        dropGuardDepth: dropGuardDepth,
                        monitorStack: monitorStack,
                        regionDepth: regionDepth
                    )
                }
                if inWorklist.insert(succ).inserted {
                    worklist.append(succ)
                }
            }
        }
    }

    private static func regsUsedAndDefined(_ inst: IRInst) -> (uses: [IRReg], defs: [IRReg]) {
        switch inst {
        case .loadConst(let dst, _), .loadGlobal(let dst, _), .takeGlobal(let dst, _, _),
             .loadCapture(let dst, _), .refGlobal(let dst, _), .initMoveFlag(let dst, _):
            return ([], [dst])

        case .markGlobalMoved, .popDropGuard, .popRegion:
            return ([], [])

        case .copy(let dst, let src), .unary(let dst, _, let src), .numericConvert(let dst, _, let src),
             .allocCell(let dst, let src), .loadCell(let dst, let src), .getField(let dst, let src, _),
             .getUnionTag(let dst, let src), .getUnionField(let dst, let src, _),
             .refLocal(let dst, let src), .refCell(let dst, let src), .refPointer(let dst, let src),
             .refField(let dst, let src, _, _), .loadRef(let dst, let src),
             .makeLocalPtrFromRef(let dst, _, let src), .allocPointer(let dst, _, let src),
             .convertPointer(let dst, _, let src), .derefPointer(let dst, let src):
            return ([src], [dst])

        case .binary(let dst, _, let lhs, let rhs), .swapRef(let dst, let lhs, let rhs):
            return ([lhs, rhs], [dst])

        case .storeGlobal(_, let src), .markMoved(let src), .markLive(let src),
             .checkNotMoved(let src, _), .dropValue(let src), .pushDropGuard(let src),
             .pushRegion(let src),
             .lockMonitor(let src), .unlockMonitor(let src),
             .compileError(let src):
            return ([src], [])

        case .storeCell(let lhs, let rhs, _), .storeRef(let lhs, let rhs, _), .dropIfLive(let lhs, let rhs):
            return ([lhs, rhs], [])

        case .makeClosure(let dst, _, let regs),
             .constructStruct(let dst, _, let regs),
             .constructObject(let dst, _, let regs),
             .constructSyncObject(let dst, _, let regs),
             .constructUnion(let dst, _, _, let regs),
             .constructBuffer(let dst, let regs, _),
             .callDirect(let dst, _, let regs),
             .intrinsic(let dst, _, _, let regs),
             .reflect(let dst, _, _, let regs):
            return (regs, [dst])

        case .callIndirect(let dst, let first, let rest), .reflectMethod(let dst, let first, _, let rest):
            return ([first] + rest, [dst])

        case .createInvocation(let dst, _, let captures, let args):
            return (captures + args, [dst])
        }
    }
}
