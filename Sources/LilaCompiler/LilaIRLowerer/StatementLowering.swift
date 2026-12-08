// StatementLowering.swift
//
// Statement lowering (`lowerStatement`, loops, `match`, resource drops) and
// pattern matching IR emission (`enterMatchArmAndBind`, `emitPatternCheck`).

import Foundation

extension FunctionLowerer {
    // MARK: - Statements

    func lowerStatements(_ stmts: [LilaStmt]) throws {
        // Pre-declare nested functions in this block? No, declare at their statement site
        // (matching interpreter, EXCEPT forward calls inside same block? Wait: in interpreter, nested functions are defined when executed in order, unless hoisted).
        for stmt in stmts {
            if isCurrentBlockTerminated { break }
            try lowerStatement(stmt)
        }
    }

    func lowerStatement(_ stmt: LilaStmt) throws {
        switch stmt {
        case .letDecl(_, let name, let type, let valueExpr):
            pushTempFrame()
            let (valReg, valIRType) = try lowerLetValue(type: type, valueExpr: valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            let resolvedType = type ?? inferLilaType(from: valIRType)
            let irType = (valIRType != .any) ? valIRType : lowerer.module.lowerType(resolvedType)
            bindLocalSlot(
                name: name,
                lilaType: resolvedType,
                irType: irType,
                valueReg: valReg,
                isMutable: false,
                needsDrop: lowerer.module.typeNeedsDrop(resolvedType)
            )

        case .varDecl(let name, let type, let valueExpr):
            pushTempFrame()
            let (valReg, valIRType) = try lowerExpr(valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            let resolvedType = type ?? inferLilaType(from: valIRType)
            let irType = (valIRType != .any) ? valIRType : lowerer.module.lowerType(resolvedType)
            bindLocalSlot(
                name: name,
                lilaType: resolvedType,
                irType: irType,
                valueReg: valReg,
                isMutable: true,
                needsDrop: lowerer.module.typeNeedsDrop(resolvedType)
            )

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
            try lowerForRangeLoop(varName: varName, startExpr: startExpr, endExpr: endExpr, isInclusive: true, body: body)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            try lowerForRangeLoop(varName: varName, startExpr: startExpr, endExpr: endExpr, isInclusive: isInclusive, body: body)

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
                terminate(.returnValue(emitConst(.void, type: .void)))
            }

        case .matchStmt(let subjectExpr, let arms):
            let (subjectReg, subjectIRType, dropUnusedRvalueSubject) = try lowerMatchSubject(subjectExpr)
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
            emitMatchTrap()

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
                annotations: annotations,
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
                    needsDrop: false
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
                selfContext: nil,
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

    func enterMatchArmAndBind(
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
            let borrowedType = borrowedBindings[b.name]
            let slotLilaType: LilaType
            let slotIRType: IRType
            let boundReg: IRReg
            let needsDrop: Bool
            if let borrowedType {
                let borrowKind = borrowedType.pointerKind ?? .local(isMutable: false)
                (boundReg, slotIRType) = emitMakeLocalPtrFromValue(reg: b.reg, irType: b.irType, kind: borrowKind)
                slotLilaType = borrowedType
                needsDrop = false
            } else {
                slotLilaType = b.lilaType
                slotIRType = b.irType
                boundReg = b.reg
                needsDrop = lowerer.module.typeNeedsDrop(b.lilaType)
            }
            bindLocalSlot(
                name: b.name,
                lilaType: slotLilaType,
                irType: slotIRType,
                valueReg: boundReg,
                isMutable: false,
                needsDrop: needsDrop,
                reuseUnownedReg: true
            )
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

    func emitPatternCheck(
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
            emitBranchEqualConst(valueReg: valueReg, const: irConst, type: valueIRType, onMatch: onMatch, onFail: onFail)

        case .boolLiteral(let b):
            emitBranchEqualConst(valueReg: valueReg, const: .bool(b), type: .bool, onMatch: onMatch, onFail: onFail)

        case .stringLiteral(let s):
            emitBranchEqualConst(valueReg: valueReg, const: .string(s), type: .string, onMatch: onMatch, onFail: onFail)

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
            terminate(.switchTag(tag: tagReg, cases: [IRSwitchCase(variantIndex: vIdx, block: subTestBlock)], defaultBlock: onFail))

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

    // MARK: - Statement Lowering Helpers

    private func lowerLetValue(type: LilaType?, valueExpr: LilaExpr) throws -> (IRReg, IRType) {
        guard let type, case .pointer(.local(let isMut), let pointeeType) = type else {
            return try lowerExpr(valueExpr)
        }
        let kind: LilaPointerKind = .local(isMutable: isMut)
        if case .mutBorrow(let inner) = valueExpr {
            if !pointeeType.isPointer && isPointerTypedExpr(inner) {
                let (rawReg, rawType) = try lowerExpr(inner)
                let (baseReg, baseType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: false)
                let innerPointee: IRType = if case .pointer(_, let pt) = baseType { pt } else { baseType }
                return emitConvertPointer(src: baseReg, pointeeIR: innerPointee, kind: kind)
            } else if Self.isAddressableExpr(inner) {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(inner, allowShallowPointerDeref: !pointeeType.isPointer)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: kind)
            } else {
                let (rawReg, rawType) = try lowerExpr(inner)
                return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: kind)
            }
        } else if pointeeType.isPointer && isPointerTypedExpr(valueExpr) {
            if Self.isAddressableExpr(valueExpr) {
                if case .pointer(_, let inner) = exprLilaType(valueExpr), inner.isPointer {
                    let (rawReg, rawType) = try lowerExpr(valueExpr)
                    let innerIR: IRType = if case .pointer(_, let pt) = rawType { pt } else { rawType }
                    return emitConvertPointer(src: rawReg, pointeeIR: innerIR, kind: kind)
                }
                let (refReg, targetIR, _) = try resolveMutableRefTyped(valueExpr, allowShallowPointerDeref: false)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: kind)
            } else {
                let (rawReg, rawType) = try lowerExpr(valueExpr)
                if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                    return emitConvertPointer(src: rawReg, pointeeIR: innerIR, kind: kind)
                }
                return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: kind)
            }
        } else if !isPointerTypedExpr(valueExpr) {
            if Self.isAddressableExpr(valueExpr) {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(valueExpr)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: kind)
            }
            let (rawReg, rawType) = try lowerExpr(valueExpr)
            if needsDropForIRType(rawType) {
                recordTemp(rawReg, needsDrop: true)
            }
            return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: kind)
        }
        return try lowerExpr(valueExpr)
    }

    private func lowerForRangeLoop(
        varName: String,
        startExpr: LilaExpr,
        endExpr: LilaExpr,
        isInclusive: Bool,
        body: [LilaStmt]
    ) throws {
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

        let cmpOp: LilaBinaryOp = isInclusive ? .lessThanOrEqual : .lessThan
        let condInitReg = allocReg(type: .bool)
        emit(.binary(dst: condInitReg, op: cmpOp, lhs: curReg, rhs: boundReg))
        terminate(.branch(cond: condInitReg, thenBlock: checkBlock, elseBlock: exitBlock))

        switchToBlock(checkBlock)
        let entryDepth = scopeStack.count
        loopStack.append(LoopContext(scopeDepthAtEntry: entryDepth, continueBlock: stepBlock, breakBlock: exitBlock))
        pushScope()
        bindLocalSlot(
            name: varName,
            lilaType: inferLilaType(from: startIRType),
            irType: startIRType,
            valueReg: curReg,
            isMutable: false,
            needsDrop: false
        )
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
        func emitStepIncrement() {
            let oneReg = emitConst(typedOneConstant(for: startIRType), type: startIRType)
            let nextVal = allocReg(type: startIRType)
            emit(.binary(dst: nextVal, op: .add, lhs: curReg, rhs: oneReg))
            emit(.copy(dst: curReg, src: nextVal))
        }
        if isInclusive {
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: curReg, rhs: boundReg))
            let incBlock = newBlock(label: "for_inc")
            terminate(.branch(cond: eqReg, thenBlock: exitBlock, elseBlock: incBlock))
            switchToBlock(incBlock)
            emitStepIncrement()
            terminate(.jump(checkBlock))
        } else {
            emitStepIncrement()
            let condStepReg = allocReg(type: .bool)
            emit(.binary(dst: condStepReg, op: .lessThan, lhs: curReg, rhs: boundReg))
            terminate(.branch(cond: condStepReg, thenBlock: checkBlock, elseBlock: exitBlock))
        }

        switchToBlock(exitBlock)
    }

    func lowerMatchSubject(_ subjectExpr: LilaExpr) throws -> (subjectReg: IRReg, subjectIRType: IRType, dropUnusedRvalueSubject: Bool) {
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
        let dropUnused = !Self.isAddressableExpr(subjectExpr) && needsDropForIRType(subjectIRType)
        return (subjectReg, subjectIRType, dropUnused)
    }

    func emitMatchTrap() {
        let msgReg = emitConst(.string("non-exhaustive match at runtime"), type: .string)
        let trapOut = allocReg(type: .void)
        emit(.intrinsic(dst: trapOut, op: .trap, args: [msgReg]))
        terminate(.unreachable)
    }

    private func emitBranchEqualConst(
        valueReg: IRReg,
        const: IRConst,
        type: IRType,
        onMatch: IRBlockID,
        onFail: IRBlockID
    ) {
        let constReg = emitConst(const, type: type)
        let eqReg = allocReg(type: .bool)
        emit(.binary(dst: eqReg, op: .equal, lhs: valueReg, rhs: constReg))
        terminate(.branch(cond: eqReg, thenBlock: onMatch, elseBlock: onFail))
    }

}
