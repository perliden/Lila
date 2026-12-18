// StatementLowering.swift
//
// Statement lowering (`lowerStatement`, loops, `match`, resource drops) and
// pattern matching IR emission (`enterMatchArmAndBind`, `emitPatternCheck`).

import Foundation

extension FunctionLowerer {
    struct PatternBinding {
        let name: String
        let reg: IRReg
        let lilaType: LilaType
        let irType: IRType
    }

    // MARK: - Statements

    func lowerStatements(_ stmts: [LoweredStmt]) throws {
        // Nested functions are lowered at their declaration site in statement order, matching runtime execution order.
        for stmt in stmts {
            if isCurrentBlockTerminated { break }
            try lowerStatement(stmt)
        }
    }

    func lowerStatement(_ stmt: LoweredStmt) throws {
        switch stmt {
        case .letDecl(_, let name, let type, let valueExpr):
            try lowerVarBinding(name: name, type: type, valueExpr: valueExpr, isLet: true)

        case .varDecl(let name, let type, let valueExpr):
            try lowerVarBinding(name: name, type: type, valueExpr: valueExpr, isLet: false)

        case .assignment(let name, let valueExpr):
            try lowerAssignment(name: name, valueExpr: valueExpr)

        case .memberAssignment(let target, let member, let valueExpr):
            pushTempFrame()
            let (valReg, _) = try lowerExpr(valueExpr)
            flushCurrentTempFrame(excludingReg: valReg)
            let (fieldRef, fieldLilaType) = try resolveMemberRef(target: target, member: member)
            let dropOld = fieldLilaType.map { lowerer.module.typeNeedsDrop($0) } ?? true
            emit(.storeRef(ref: fieldRef, src: valReg, dropOld: dropOld))

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            try lowerIfElse(condExpr: condExpr, thenBranch: thenBranch, elseBranch: elseBranch)

        case .whileLoop(let condExpr, let body):
            try lowerWhileLoop(condExpr: condExpr, body: body)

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
            try lowerReturnStmt(expr)

        case .matchStmt(let subjectExpr, let arms):
            try lowerMatchStmt(subjectExpr: subjectExpr, arms: arms)

        case .funcDecl(_, let annotations, let isComptime, let name, let fnParams, let fnRet, let fnBody):
            try lowerNestedFuncDecl(
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                params: fnParams,
                returnType: fnRet,
                body: fnBody
            )

        case .comptimeBlock(let body), .block(let body):
            pushScope()
            try lowerStatements(body)
            let bodyTerminated = isCurrentBlockTerminated
            popScope(emitCleanup: !bodyTerminated)

        case .structDecl, .unionDecl, .objectDecl:
            break

        case .expr(let expr):
            pushTempFrame()
            _ = try lowerExpr(expr, recordIfTemp: true)
            flushCurrentTempFrame()
        }
    }

    // MARK: - Statement Case Helpers

    private func lowerVarBinding(name: String, type: LilaType, valueExpr: LoweredExpr, isLet: Bool) throws {
        pushTempFrame()
        let (valReg, valIRType) = isLet
            ? try lowerLetValue(type: type, valueExpr: valueExpr)
            : try lowerExpr(valueExpr)
        flushCurrentTempFrame(excludingReg: valReg)
        let resolvedType = (type != .void) ? type : inferLilaType(from: valIRType)
        let irType = (valIRType != .any) ? valIRType : lowerer.module.lowerType(resolvedType)
        bindLocalSlot(
            name: name,
            lilaType: resolvedType,
            irType: irType,
            valueReg: valReg,
            needsDrop: lowerer.module.typeNeedsDrop(resolvedType)
        )
    }

    private func lowerAssignment(name: String, valueExpr: LoweredExpr) throws {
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
    }

    private func lowerIfElse(condExpr: LoweredExpr, thenBranch: [LoweredStmt], elseBranch: [LoweredStmt]?) throws {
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
            // Both branches exited; mergeBlock stays unreachable.
            switchToBlock(mergeBlock)
            terminate(.unreachable)
        } else {
            switchToBlock(mergeBlock)
        }
    }

    private func lowerWhileLoop(condExpr: LoweredExpr, body: [LoweredStmt]) throws {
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
    }

    private func lowerReturnStmt(_ expr: LoweredExpr?) throws {
        if let expr {
            pushTempFrame()
            let retReg: IRReg
            if case .pointer(.local(isMutable: false), _) = returnType, !isPointerTypedExpr(expr) {
                (retReg, _) = try lowerLetValue(type: returnType, valueExpr: expr)
            } else {
                (retReg, _) = try lowerExpr(expr)
            }
            flushCurrentTempFrame(excludingReg: retReg)
            emitCleanupAllScopes(excludingReg: retReg)
            emitUnlockHeldMonitors()
            terminate(.returnValue(retReg))
        } else {
            emitCleanupAllScopes(excludingReg: nil)
            emitUnlockHeldMonitors()
            emitVoidReturn()
        }
    }

    private func lowerMatchStmt(subjectExpr: LoweredExpr, arms: [LoweredMatchArm]) throws {
        let (subjectReg, subjectIRType, dropUnusedRvalueSubject) = try lowerMatchSubject(subjectExpr)
        let mergeBlock = newBlock(label: "match_end")
        var allArmsTerminated = true

        var nextTestBlock = newBlock(label: "match_arm0_test")
        terminate(.jump(nextTestBlock))

        let subjectLilaType = lowerer.exprTypes[subjectExpr.id].flatMap {
            let unwrapped = $0.pointeeType ?? $0
            return unwrapped != .void ? unwrapped : nil
        } ?? inferLilaType(from: subjectIRType)

        for (armIdx, arm) in arms.enumerated() {
            switchToBlock(nextTestBlock)
            let armMatchBlock = newBlock(label: "match_arm\(armIdx)_match")
            let failBlock = (armIdx + 1 < arms.count)
                ? newBlock(label: "match_arm\(armIdx + 1)_test")
                : newBlock(label: "match_trap")

            var bindings: [PatternBinding] = []
            try emitPatternCheck(
                pattern: arm.pattern,
                valueReg: subjectReg,
                valueIRType: subjectIRType,
                valueLilaType: subjectLilaType,
                onMatch: armMatchBlock,
                onFail: failBlock,
                bindings: &bindings
            )

            switchToBlock(armMatchBlock)
            try enterMatchArmAndBind(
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
    }

    private func lowerNestedFuncDecl(
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt]
    ) throws {
        let myNestedIdx = nextNestedFuncIndex
        nextNestedFuncIndex += 1
        let capList = capturesByNestedFuncIndex[myNestedIdx] ?? []

        let hoistedName = "\(lowerer.module.functions[funcID].name).__nested_\(name)_\(myNestedIdx)"
        let hoistedID = lowerer.allocateFunctionStub(
            name: hoistedName,
            displayName: name,
            params: lowerer.lowerParams(params),
            returnType: returnType,
            returnIRType: lowerer.module.lowerType(returnType),
            effects: annotations.effectiveEffects(default: .outside),
            isPure: annotations.isPure,
            annotations: annotations,
            captureCount: capList.count,
            isComptimeOnly: isComptime
        )

        // Resolve capture cell registers from current scope stack
        var capCellRegs: [IRReg] = []
        capCellRegs.reserveCapacity(capList.count)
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
                lilaType: .function(params: params.map(\.type), returnType: returnType),
                irType: .function,
                reg: cellReg,
                moveFlagReg: nil,
                isCaptured: true,
                needsDrop: false
            ))
        } else {
            scopeStack[scopeStack.count - 1].nestedFuncs[name] = NestedFuncBinding(reg: closureReg, funcID: hoistedID)
        }

        // Lower the hoisted nested function immediately
        let nestedLowerer = FunctionLowerer(
            lowerer: lowerer,
            funcID: hoistedID,
            params: params,
            returnType: returnType,
            selfContext: nil,
            captures: capList,
            comptimeInvParams: [:],
            selfClosureName: name
        )
        try nestedLowerer.lowerFunctionBody(body)
    }

    // MARK: - Pattern Matching Lowering

    private func enterMatchArmAndBind(
        labelPrefix: String,
        bindings: [PatternBinding],
        borrowedBindings: [String: LilaType],
        guardExpr: LoweredExpr?,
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
                if case .pointer(.local(isMutable: true), let ptIR) = b.irType, borrowKind == .local(isMutable: false) {
                    (boundReg, slotIRType) = emitConvertPointer(src: b.reg, pointeeIR: ptIR, kind: .local(isMutable: false))
                } else if case .pointer(.multiple(isMutable: true), let ptIR) = b.irType,
                          borrowKind == .local(isMutable: false),
                          case .pointer(.local(isMutable: false), let targetPt) = borrowedType,
                          !targetPt.isPointer {
                    (boundReg, slotIRType) = emitConvertPointer(src: b.reg, pointeeIR: ptIR, kind: .local(isMutable: false))
                } else {
                    (boundReg, slotIRType) = emitMakeLocalPtrFromValue(reg: b.reg, irType: b.irType, kind: borrowKind)
                }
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
            // Emit cleanup for the top scope without popping `scopeStack`: the scope stays active
            // for `armBodyBlock` and is popped once after lowering `arm.body`.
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
        bindings: inout [PatternBinding]
    ) throws {
        switch pattern {
        case .wildcard:
            terminate(.jump(onMatch))

        case .binding(let name), .mutableBinding(let name), .identifier(let name):
            let bReg = allocReg(name: name, type: valueIRType)
            emit(.copy(dst: bReg, src: valueReg))
            bindings.append(PatternBinding(name: name, reg: bReg, lilaType: valueLilaType, irType: valueIRType))
            terminate(.jump(onMatch))

        case .intLiteral(let v):
            let irConst = try Self.exactIntPatternConst(v, for: valueIRType)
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

    private static func exactIntPatternConst(_ v: Int64, for irType: IRType) throws -> IRConst {
        switch irType {
        case .int8:
            guard let exact = Int8(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .int8(exact)
        case .int16:
            guard let exact = Int16(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .int16(exact)
        case .int32:
            guard let exact = Int32(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .int32(exact)
        case .int64:
            return .int64(v)
        case .uint8:
            guard let exact = UInt8(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .uint8(exact)
        case .uint16:
            guard let exact = UInt16(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .uint16(exact)
        case .uint32:
            guard let exact = UInt32(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .uint32(exact)
        case .uint64:
            guard let exact = UInt64(exactly: v) else {
                throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
            }
            return .uint64(exact)
        default:
            throw LilaIRLowererError.unsupportedConstruct("integer pattern for non-integer IR type '\(irType)'")
        }
    }

    // MARK: - Statement Lowering Helpers

    private func lowerLetValue(type: LilaType, valueExpr: LoweredExpr) throws -> (IRReg, IRType) {
        guard case .pointer(.local(let isMut), let pointeeType) = type else {
            return try lowerExpr(valueExpr)
        }
        let kind: LilaPointerKind = .local(isMutable: isMut)
        if case .mutBorrow(let inner) = valueExpr.kind {
            if !pointeeType.isPointer && isPointerTypedExpr(inner) {
                let (rawReg, rawType) = try lowerExpr(inner)
                let (baseReg, baseType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: false)
                return emitConvertPointer(src: baseReg, pointeeIR: Self.pointeeIRType(of: baseType), kind: kind)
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
                    return emitConvertPointer(src: rawReg, pointeeIR: Self.pointeeIRType(of: rawType), kind: kind)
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
        startExpr: LoweredExpr,
        endExpr: LoweredExpr,
        isInclusive: Bool,
        body: [LoweredStmt]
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
            lilaType: lowerer.exprTypes[startExpr.id] ?? inferLilaType(from: startIRType),
            irType: startIRType,
            valueReg: curReg,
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
        func emitStepIncrement() throws {
            let oneReg = emitConst(try typedOneConstant(for: startIRType), type: startIRType)
            let nextVal = allocReg(type: startIRType)
            emit(.binary(dst: nextVal, op: .add, lhs: curReg, rhs: oneReg))
            emit(.copy(dst: curReg, src: nextVal))
        }
        if isInclusive {
            // Check `cur == bound` before incrementing so inclusive loops up to `T.max` do not overflow.
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: .equal, lhs: curReg, rhs: boundReg))
            let incBlock = newBlock(label: "for_inc")
            terminate(.branch(cond: eqReg, thenBlock: exitBlock, elseBlock: incBlock))
            switchToBlock(incBlock)
            try emitStepIncrement()
            terminate(.jump(checkBlock))
        } else {
            try emitStepIncrement()
            let condStepReg = allocReg(type: .bool)
            emit(.binary(dst: condStepReg, op: .lessThan, lhs: curReg, rhs: boundReg))
            terminate(.branch(cond: condStepReg, thenBlock: checkBlock, elseBlock: exitBlock))
        }

        switchToBlock(exitBlock)
    }

    private func lowerMatchSubject(_ subjectExpr: LoweredExpr) throws -> (subjectReg: IRReg, subjectIRType: IRType, dropUnusedRvalueSubject: Bool) {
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
        let wasPointer: Bool = { if case .pointer = rawSubjectIRType { return true }; return false }()
        let dropUnused = !wasPointer && !Self.isAddressableExpr(subjectExpr) && needsDropForIRType(subjectIRType)
        return (subjectReg, subjectIRType, dropUnused)
    }

    private func emitMatchTrap() {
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
