// StatementLowering.swift
//
// Statement lowering (`lowerStatement`, loops, `match`, resource drops) and
// pattern matching IR emission (`enterMatchArmAndBind`, `emitPatternCheck`).

import Foundation

extension FunctionLowerer {
    private struct PatternBinding {
        let name: String
        let reg: IRReg
        let lilaType: LilaType
        let irType: IRType
        /// True when `reg` already holds the final borrowed pointer (field-reference
        /// view) rather than an owned/copied subject value.
        let isResolvedBorrow: Bool

        init(name: String, reg: IRReg, lilaType: LilaType, irType: IRType, isResolvedBorrow: Bool = false) {
            self.name = name
            self.reg = reg
            self.lilaType = lilaType
            self.irType = irType
            self.isResolvedBorrow = isResolvedBorrow
        }
    }

    /// Lowered match subject (after multi-layer pointer deref, if applicable) plus
    /// ownership metadata used to drop unconsumed rvalue subjects.
    private struct MatchSubject {
        let reg: IRReg
        let irType: IRType
        let lilaType: LilaType
        /// Reference to the subject's original storage for read-only borrowed
        /// pattern bindings (nil for non-addressable rvalues).
        let storageRef: IRReg?
        /// True for a non-pointer rvalue union whose unbound fields must be dropped per matching arm.
        let dropUnusedRvalue: Bool
        /// Rvalue pointer subject whose owned pointer storage must be dropped after the match.
        let ownedPointerSubject: OwnedMatchPointerSubject?
    }

    private struct OwnedMatchPointerSubject {
        let reg: IRReg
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

        case .letDestructure(_, let pattern, let type, let valueExpr, let bindingTypes):
            try lowerLetDestructure(
                pattern: pattern,
                sourceType: type,
                valueExpr: valueExpr,
                bindingTypes: bindingTypes
            )

        case .varDecl(let name, let type, let valueExpr):
            try lowerVarBinding(name: name, type: type, valueExpr: valueExpr, isLet: false)

        case .assignment(let name, let valueExpr):
            try lowerAssignment(name: name, valueExpr: valueExpr)

        case .memberAssignment(let target, let member, let valueExpr):
            try lowerMemberAssignment(target: target, member: member, valueExpr: valueExpr)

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
            if case .intrinsicCall(let name, _, _) = expr.kind,
               name == IRIntrinsic.debugNoOp.rawValue {
                break
            }
            pushTempFrame()
            _ = try lowerExpr(expr, recordIfTemp: true)
            flushCurrentTempFrame()
        }
    }

    // MARK: - Statement Case Helpers

    private func lowerMemberAssignment(target: LoweredExpr, member: String, valueExpr: LoweredExpr) throws {
        pushTempFrame()
        let (valReg, valType) = try lowerExpr(valueExpr)
        try guardTempBufferNotEscaping(valReg, context: "member assignment")
        let savedPartial = activePartialTemps.count
        // Keep the rvalue being stored guarded while the target expression evaluates;
        // the target may unwind via `try` or fail at runtime.
        pushPartialTempIfRvalue(valReg, expr: valueExpr, irType: valType)
        let (fieldRef, fieldIRType, fieldLilaType) = try resolveMemberRef(target: target, member: member)
        let valIsPointer: Bool
        if case .pointer = valType {
            valIsPointer = true
        } else {
            valIsPointer = false
        }
        if case .pointer(.local(isMutable: true), let pointeeType) = fieldLilaType,
           case .pointer(.local(isMutable: true), let pointeeIR) = fieldIRType,
           !valIsPointer {
            let ptrReg = allocReg(type: fieldIRType)
            emit(.loadRef(dst: ptrReg, ref: fieldRef))
            let pointeeRef = allocReg(type: .ref(pointeeIR))
            emit(.refPointer(dst: pointeeRef, ptr: ptrReg))
            emit(.storeRef(ref: pointeeRef, src: valReg, dropOld: lowerer.module.typeNeedsDrop(pointeeType)))
        } else {
            let fieldNeedsDrop = fieldLilaType.map { lowerer.module.typeNeedsDrop($0) } ?? true
            if selfContext?.mode == .initializing,
               case .selfRef = target.kind,
               let initFlag = objectInitFieldFlags[member] {
                // Object fields without a default initializer start uninitialized.
                // Drop the previous value only when this field has actually been
                // initialized on the current path; runtime flags handle conditional
                // initialization across branches/loops.
                if fieldNeedsDrop {
                    let dropOldBlock = newBlock(label: "init_field_drop_old")
                    let storeBlock = newBlock(label: "init_field_store")
                    terminate(.branch(cond: initFlag, thenBlock: dropOldBlock, elseBlock: storeBlock))

                    switchToBlock(dropOldBlock)
                    emit(.storeRef(ref: fieldRef, src: valReg, dropOld: true))
                    terminate(.jump(storeBlock))

                    switchToBlock(storeBlock)
                    emit(.storeRef(ref: fieldRef, src: valReg, dropOld: false))
                    emit(.loadConst(dst: initFlag, value: .bool(true)))
                } else {
                    emit(.storeRef(ref: fieldRef, src: valReg, dropOld: false))
                }
            } else {
                emit(.storeRef(ref: fieldRef, src: valReg, dropOld: fieldNeedsDrop))
            }
        }
        popPartialTemps(downTo: savedPartial)
        flushCurrentTempFrame(excludingReg: valReg)
    }

    private func lowerVarBinding(name: String, type: LilaType, valueExpr: LoweredExpr, isLet: Bool) throws {
        pushTempFrame()
        let (valReg, valIRType) = isLet
            ? try lowerLetValue(type: type, valueExpr: valueExpr)
            : try lowerExpr(valueExpr)
        try guardTempBufferNotEscaping(valReg, context: "binding '\(name)'")
        flushCurrentTempFrame(excludingReg: valReg)
        let resolvedType = (type != .void) ? type : inferLilaType(from: valIRType)
        let irType = valIRType
        bindLocalSlot(
            name: name,
            lilaType: resolvedType,
            irType: irType,
            valueReg: valReg,
            needsDrop: lowerer.module.typeNeedsDrop(resolvedType)
        )
    }

    private func lowerLetDestructure(
        pattern: LilaPattern,
        sourceType: LilaType,
        valueExpr: LoweredExpr,
        bindingTypes: [String: LilaType]
    ) throws {
        pushTempFrame()
        let (valueReg, valueIRType) = try lowerExpr(valueExpr)
        flushCurrentTempFrame(excludingReg: valueReg)
        if case .pointer(let pk, let pointeeType) = sourceType,
           pk.isLocal,
           case .tuple = pointeeType {
            let (baseRef, targetIR) = try emitRefPointerToInnermostPointee(
                ptrReg: valueReg,
                ptrIRType: valueIRType
            )
            if pk.isMutable {
                try bindPointerDestructure(
                    pattern: pattern,
                    tupleType: pointeeType,
                    refReg: baseRef,
                    tupleIRType: targetIR,
                    bindingTypes: bindingTypes
                )
            } else {
                try bindReadOnlyPointerDestructure(
                    pattern: pattern,
                    tupleType: pointeeType,
                    refReg: baseRef,
                    tupleIRType: targetIR,
                    bindingTypes: bindingTypes
                )
            }
            return
        }
        var discarded: [(reg: IRReg, type: LilaType)] = []
        try bindValueDestructure(
            pattern: pattern,
            tupleType: sourceType,
            valueReg: valueReg,
            tupleIRType: valueIRType,
            bindingTypes: bindingTypes,
            discarded: &discarded
        )
        for item in discarded.reversed() where lowerer.module.typeNeedsDrop(item.type) {
            emitDrop(item.reg)
        }
    }

    func lowerTopLevelDestructureBody(
        pattern: LilaPattern,
        sourceType: LilaType,
        valueExpr: LoweredExpr,
        bindingGlobalIDs: [String: IRGlobalID],
        bindingTypes: [String: LilaType]
    ) throws {
        try setupPrologue(body: [])
        pushTempFrame()
        let (valueReg, valueIRType) = try lowerExpr(valueExpr)
        try guardTempBufferNotEscaping(valueReg, context: "file-scope destructuring")
        flushCurrentTempFrame(excludingReg: valueReg)
        var discarded: [(reg: IRReg, type: LilaType)] = []
        try storeTopLevelDestructurePattern(
            pattern: pattern,
            valueReg: valueReg,
            valueIRType: valueIRType,
            valueLilaType: sourceType,
            bindingGlobalIDs: bindingGlobalIDs,
            bindingTypes: bindingTypes,
            discarded: &discarded
        )
        for item in discarded.reversed() where lowerer.module.typeNeedsDrop(item.type) {
            emitDrop(item.reg)
        }
        terminate(.returnValue(emitConst(.void, type: .void)))
        finish()
    }

    private func storeTopLevelDestructurePattern(
        pattern: LilaPattern,
        valueReg: IRReg,
        valueIRType: IRType,
        valueLilaType: LilaType,
        bindingGlobalIDs: [String: IRGlobalID],
        bindingTypes: [String: LilaType],
        discarded: inout [(reg: IRReg, type: LilaType)]
    ) throws {
        switch pattern {
        case .wildcard:
            discarded.append((valueReg, valueLilaType))
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            guard let gid = bindingGlobalIDs[name] else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "missing global for file-scope destructuring binding '\(name)'"
                )
            }
            guard let expectedType = bindingTypes[name],
                  try lowerer.module.lowerType(expectedType) == valueIRType else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "file-scope destructuring binding '\(name)' type mismatch at IR lowering"
                )
            }
            emit(.storeGlobal(globalID: gid, src: valueReg))
        case .tuple(let subpatterns):
            guard case .tuple = valueLilaType else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "file-scope destructuring tuple pattern on non-tuple type '\(valueLilaType.descriptionName)'"
                )
            }
            guard let subs = tupleSubpatterns(pattern), subs.count == subpatterns.count else {
                throw LilaIRLowererError.unsupportedConstruct("file-scope destructuring tuple pattern arity mismatch")
            }
            for (index, subpattern) in subpatterns.enumerated() {
                let field = try tupleFieldLayout(tupleIRType: valueIRType, index: index, context: valueLilaType.descriptionName)
                let fieldReg = allocReg(type: field.fieldIRType)
                emit(.getField(dst: fieldReg, target: valueReg, fieldIndex: field.fieldIndex))
                try storeTopLevelDestructurePattern(
                    pattern: subpattern,
                    valueReg: fieldReg,
                    valueIRType: field.fieldIRType,
                    valueLilaType: field.fieldLilaType,
                    bindingGlobalIDs: bindingGlobalIDs,
                    bindingTypes: bindingTypes,
                    discarded: &discarded
                )
            }
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
            throw LilaIRLowererError.unsupportedConstruct("refutable pattern in file-scope destructuring")
        }
    }

    private func emitDerefType(of pointerIRType: IRType) throws -> IRType {
        if case .pointer(_, let pointee) = pointerIRType { return pointee }
        throw LilaIRLowererError.unsupportedConstruct("expected pointer type for dereference, found \(pointerIRType.displayName)")
    }

    private func tupleFieldLayout(
        tupleIRType: IRType,
        index: Int,
        context: String
    ) throws -> (fieldIndex: Int, fieldIRType: IRType, fieldLilaType: LilaType) {
        guard case .structType(let sid) = tupleIRType else {
            throw LilaIRLowererError.unsupportedConstruct("tuple destructuring on non-tuple IR type \(context)")
        }
        let layout = lowerer.module.structs[sid]
        guard layout.isTuple else {
            throw LilaIRLowererError.unsupportedConstruct("tuple destructuring on non-tuple layout \(layout.name)")
        }
        guard let fieldIndex = layout.fieldIndex(named: String(index)) else {
            throw LilaIRLowererError.unsupportedConstruct("missing tuple field .\(index) on '\(layout.name)'")
        }
        let field = layout.fields[fieldIndex]
        return (fieldIndex, field.irType, field.type.toLilaType())
    }

    private func bindValueDestructure(
        pattern: LilaPattern,
        tupleType: LilaType,
        valueReg: IRReg,
        tupleIRType: IRType,
        bindingTypes: [String: LilaType],
        discarded: inout [(reg: IRReg, type: LilaType)]
    ) throws {
        guard case .tuple(let elementTypes) = tupleType else {
            throw LilaIRLowererError.unsupportedConstruct("let destructuring requires tuple type, found \(tupleType.descriptionName)")
        }
        guard let subpatterns = tupleSubpatterns(pattern) else {
            throw LilaIRLowererError.unsupportedConstruct("let destructuring pattern is not a tuple")
        }
        guard subpatterns.count == elementTypes.count else {
            throw LilaIRLowererError.unsupportedConstruct("tuple pattern arity mismatch")
        }
        for (index, subpattern) in subpatterns.enumerated() {
            let field = try tupleFieldLayout(tupleIRType: tupleIRType, index: index, context: tupleType.descriptionName)
            let fieldReg = allocReg(type: field.fieldIRType)
            emit(.getField(dst: fieldReg, target: valueReg, fieldIndex: field.fieldIndex))
            try bindValuePattern(
                pattern: subpattern,
                lilaType: field.fieldLilaType,
                reg: fieldReg,
                irType: field.fieldIRType,
                bindingTypes: bindingTypes,
                discarded: &discarded
            )
        }
    }

    private func bindValuePattern(
        pattern: LilaPattern,
        lilaType: LilaType,
        reg: IRReg,
        irType: IRType,
        bindingTypes: [String: LilaType],
        discarded: inout [(reg: IRReg, type: LilaType)]
    ) throws {
        switch pattern {
        case .wildcard:
            discarded.append((reg, lilaType))
        case .binding(let name), .mutableBinding(let name), .identifier(let name):
            guard let bindingType = bindingTypes[name] else {
                throw LilaIRLowererError.unsupportedConstruct("missing binding type for '\(name)' in let destructuring")
            }
            let bindingIRType = try lowerer.module.lowerType(bindingType)
            if case .pointer(let pk, _) = bindingType, pk.isLocal, bindingIRType != irType {
                let ptrReg = allocReg(type: bindingIRType)
                let (madeReg, madeType) = emitMakeLocalPtrFromValue(reg: reg, irType: irType, kind: pk)
                if madeType != bindingIRType {
                    throw LilaIRLowererError.unsupportedConstruct("borrowed tuple element pointer type mismatch for '\(name)'")
                }
                emit(.copy(dst: ptrReg, src: madeReg))
                bindLocalSlot(
                    name: name,
                    lilaType: bindingType,
                    irType: bindingIRType,
                    valueReg: ptrReg,
                    needsDrop: false
                )
            } else {
                bindLocalSlot(
                    name: name,
                    lilaType: bindingType,
                    irType: irType,
                    valueReg: reg,
                    needsDrop: lowerer.module.typeNeedsDrop(bindingType)
                )
            }
        case .tuple(let subs):
            guard case .tuple = lilaType else {
                throw LilaIRLowererError.unsupportedConstruct("nested tuple pattern on non-tuple type \(lilaType.descriptionName)")
            }
            try bindValueDestructure(
                pattern: .tuple(subs),
                tupleType: lilaType,
                valueReg: reg,
                tupleIRType: irType,
                bindingTypes: bindingTypes,
                discarded: &discarded
            )
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
            throw LilaIRLowererError.unsupportedConstruct("refutable pattern in let destructuring")
        }
    }

    private func bindPointerDestructure(
        pattern: LilaPattern,
        tupleType: LilaType,
        refReg: IRReg,
        tupleIRType: IRType,
        bindingTypes: [String: LilaType]
    ) throws {
        guard case .tuple(let elementTypes) = tupleType else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed tuple pattern on non-tuple type")
        }
        guard let subpatterns = tupleSubpatterns(pattern) else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed let destructuring pattern is not a tuple")
        }
        guard subpatterns.count == elementTypes.count else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed tuple pattern arity mismatch")
        }
        for (index, subpattern) in subpatterns.enumerated() {
            let field = try tupleFieldLayout(tupleIRType: tupleIRType, index: index, context: tupleType.descriptionName)
            let fieldRef = allocReg(type: .ref(field.fieldIRType))
            emit(.refField(
                dst: fieldRef,
                baseRef: refReg,
                fieldIndex: field.fieldIndex,
                autoDerefPointer: false
            ))
            switch subpattern {
            case .tuple:
                try bindPointerDestructure(
                    pattern: subpattern,
                    tupleType: field.fieldLilaType,
                    refReg: fieldRef,
                    tupleIRType: field.fieldIRType,
                    bindingTypes: bindingTypes
                )
            case .wildcard:
                break
            case .binding(let name), .mutableBinding(let name), .identifier(let name):
                guard let bindingType = bindingTypes[name] else {
                    throw LilaIRLowererError.unsupportedConstruct("missing binding type for '\(name)' in borrowed let destructuring")
                }
                if case .pointer(let pk, _) = bindingType, pk.isLocal {
                    let ptrIRType = try lowerer.module.lowerType(bindingType)
                    let ptrReg = allocReg(type: ptrIRType)
                    emit(.makeLocalPtrFromRef(dst: ptrReg, kind: IRPointerKind(pk), ref: fieldRef))
                    bindLocalSlot(
                        name: name,
                        lilaType: bindingType,
                        irType: ptrIRType,
                        valueReg: ptrReg,
                        needsDrop: false
                    )
                } else {
                    let valueReg = allocReg(type: field.fieldIRType)
                    emit(.loadRef(dst: valueReg, ref: fieldRef))
                    bindLocalSlot(
                        name: name,
                        lilaType: bindingType,
                        irType: field.fieldIRType,
                        valueReg: valueReg,
                        needsDrop: lowerer.module.typeNeedsDrop(bindingType)
                    )
                }
            case .variant, .intLiteral, .boolLiteral, .stringLiteral:
                throw LilaIRLowererError.unsupportedConstruct("refutable pattern in borrowed let destructuring")
            }
        }
    }

    /// Destructures a read-only `view (tuple)` source directly through field
    /// references, so non-copyable element views point at the original storage
    /// rather than at copied field registers.
    private func bindReadOnlyPointerDestructure(
        pattern: LilaPattern,
        tupleType: LilaType,
        refReg: IRReg,
        tupleIRType: IRType,
        bindingTypes: [String: LilaType]
    ) throws {
        guard case .tuple(let elementTypes) = tupleType else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed tuple pattern on non-tuple type")
        }
        guard let subpatterns = tupleSubpatterns(pattern) else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed let destructuring pattern is not a tuple")
        }
        guard subpatterns.count == elementTypes.count else {
            throw LilaIRLowererError.unsupportedConstruct("borrowed tuple pattern arity mismatch")
        }
        for (index, subpattern) in subpatterns.enumerated() {
            let field = try tupleFieldLayout(tupleIRType: tupleIRType, index: index, context: tupleType.descriptionName)
            let fieldRef = allocReg(type: .ref(field.fieldIRType))
            emit(.refField(
                dst: fieldRef,
                baseRef: refReg,
                fieldIndex: field.fieldIndex,
                autoDerefPointer: false
            ))
            switch subpattern {
            case .tuple:
                try bindReadOnlyPointerDestructure(
                    pattern: subpattern,
                    tupleType: field.fieldLilaType,
                    refReg: fieldRef,
                    tupleIRType: field.fieldIRType,
                    bindingTypes: bindingTypes
                )
            case .wildcard:
                break
            case .binding(let name), .mutableBinding(let name), .identifier(let name):
                guard let bindingType = bindingTypes[name] else {
                    throw LilaIRLowererError.unsupportedConstruct(
                        "missing binding type for '\(name)' in borrowed let destructuring"
                    )
                }
                if case .pointer(let pk, _) = bindingType, pk.isLocal {
                    let ptrIRType = try lowerer.module.lowerType(bindingType)
                    let ptrReg = allocReg(type: ptrIRType)
                    emit(.makeLocalPtrFromRef(dst: ptrReg, kind: IRPointerKind(pk), ref: fieldRef))
                    bindLocalSlot(
                        name: name,
                        lilaType: bindingType,
                        irType: ptrIRType,
                        valueReg: ptrReg,
                        needsDrop: false
                    )
                } else {
                    let valueReg = allocReg(type: field.fieldIRType)
                    emit(.loadRef(dst: valueReg, ref: fieldRef))
                    bindLocalSlot(
                        name: name,
                        lilaType: bindingType,
                        irType: field.fieldIRType,
                        valueReg: valueReg,
                        needsDrop: false,
                        reuseUnownedReg: true
                    )
                }
            case .variant, .intLiteral, .boolLiteral, .stringLiteral:
                throw LilaIRLowererError.unsupportedConstruct("refutable pattern in borrowed let destructuring")
            }
        }
    }

    private func tupleSubpatterns(_ pattern: LilaPattern) -> [LilaPattern]? {
        if case .tuple(let subs) = pattern { return subs }
        return nil
    }

    private func lowerAssignment(name: String, valueExpr: LoweredExpr) throws {
        pushTempFrame()
        let (valReg, _) = try lowerExpr(valueExpr)
        try guardTempBufferNotEscaping(valReg, context: "assignment to '\(name)'")
        flushCurrentTempFrame(excludingReg: valReg)
        switch lookupBinding(name) {
        case .variable(let v):
            if case .pointer(.local(isMutable: true), let pointeeType) = v.lilaType {
                let ptrReg: IRReg
                if v.isCaptured {
                    ptrReg = allocReg(type: v.irType)
                    emit(.loadCell(dst: ptrReg, cell: v.reg))
                } else {
                    ptrReg = v.reg
                }
                let pointeeIR = Self.pointeeIRType(of: v.irType)
                let refReg = allocReg(type: .ref(pointeeIR))
                emit(.refPointer(dst: refReg, ptr: ptrReg))
                emit(.storeRef(
                    ref: refReg,
                    src: valReg,
                    dropOld: lowerer.module.typeNeedsDrop(pointeeType)
                ))
                return
            }
            if v.isCaptured {
                emit(.storeCell(cell: v.reg, src: valReg, dropOld: lowerer.module.typeNeedsDrop(v.lilaType)))
            } else if v.needsDrop {
                let oldReg = allocReg(type: v.irType)
                emit(.copy(dst: oldReg, src: v.reg))
                if let flag = v.moveFlagReg {
                    emitDropIfLive(src: oldReg, flag: flag)
                    emit(.copy(dst: v.reg, src: valReg))
                    emit(.markLive(flag: flag))
                } else {
                    emitDrop(oldReg)
                    emit(.copy(dst: v.reg, src: valReg))
                }
            } else {
                emit(.copy(dst: v.reg, src: valReg))
            }
        case .nestedFunc:
            throw LilaIRLowererError.unsupportedConstruct("cannot assign to nested function '\(name)'")
        case nil:
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                if g.needsDrop || lowerer.module.typeNeedsDrop(g.irType) {
                    let oldReg = allocReg(type: g.irType)
                    emit(.loadGlobal(dst: oldReg, globalID: gid))
                    emitDrop(oldReg)
                }
                emit(.storeGlobal(globalID: gid, src: valReg))
            } else {
                throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)' in assignment")
            }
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

        if thenTerminated && elseTerminated {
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
                let (rawRetReg, rawRetType) = try lowerExpr(expr)
                if !returnType.isPointer, case .pointer(.local, let ptIR) = rawRetType {
                    let deref = allocReg(type: ptIR)
                    emit(.derefPointer(dst: deref, ptr: rawRetReg))
                    retReg = deref
                } else {
                    retReg = rawRetReg
                }
            }
            try guardTempBufferNotEscaping(retReg, context: "return statement")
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
        let subject = try lowerMatchSubject(subjectExpr)
        // Store an owned subject as a hidden drop slot in the enclosing scope so early
        // return/break/continue/try-in-guard cleanup drops it without leaking.
        // Non-pointer consuming rvalue subjects use a move flag cleared once an arm's
        // pattern and `if` guard both succeed so bound/discarded parts are never double-dropped.
        var hiddenSlotIndex: Int?
        var rvalueSubjectMovedFlag: IRReg?
        if let owned = subject.ownedPointerSubject {
            hiddenSlotIndex = bindHiddenDropSlot(irType: owned.irType, valueReg: owned.reg)
        } else if subject.dropUnusedRvalue {
            let flag = emitMoveFlag(name: "$match_subject")
            rvalueSubjectMovedFlag = flag
            hiddenSlotIndex = bindHiddenDropSlot(irType: subject.irType, valueReg: subject.reg, moveFlagReg: flag)
        }
        let mergeBlock = newBlock(label: "match_end")
        var allArmsTerminated = true

        var nextTestBlock = newBlock(label: "match_arm0_test")
        terminate(.jump(nextTestBlock))

        for (armIdx, arm) in arms.enumerated() {
            let (failBlock, armTerminated) = try lowerMatchArm(
                arm,
                armIdx: armIdx,
                isLastArm: armIdx + 1 == arms.count,
                testBlock: nextTestBlock,
                mergeBlock: mergeBlock,
                subject: subject,
                rvalueSubjectMovedFlag: rvalueSubjectMovedFlag
            )
            if !armTerminated {
                allArmsTerminated = false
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
        if let hiddenSlotIndex {
            if !allArmsTerminated, let owned = subject.ownedPointerSubject {
                emitDrop(owned.reg)
            }
            guard removeHiddenDropSlot(at: hiddenSlotIndex) else {
                throw LilaIRLowererError.unsupportedConstruct("internal match subject cleanup slot mismatch")
            }
        }
    }

    private func lowerMatchArm(
        _ arm: LoweredMatchArm,
        armIdx: Int,
        isLastArm: Bool,
        testBlock: IRBlockID,
        mergeBlock: IRBlockID,
        subject: MatchSubject,
        rvalueSubjectMovedFlag: IRReg?
    ) throws -> (failBlock: IRBlockID, armTerminated: Bool) {
        switchToBlock(testBlock)
        let armMatchBlock = newBlock(label: "match_arm\(armIdx)_match")
        let failBlock = isLastArm
            ? newBlock(label: "match_trap")
            : newBlock(label: "match_arm\(armIdx + 1)_test")

        try emitPatternCheck(
            pattern: arm.pattern,
            valueReg: subject.reg,
            valueIRType: subject.irType,
            valueLilaType: subject.lilaType,
            onMatch: armMatchBlock,
            onFail: failBlock
        )

        switchToBlock(armMatchBlock)
        var bindings: [PatternBinding] = []
        try collectPatternBindings(
            pattern: arm.pattern,
            valueReg: subject.reg,
            valueIRType: subject.irType,
            valueLilaType: subject.lilaType,
            storageRef: subject.storageRef,
            borrowedBindings: arm.borrowedBindings,
            bindings: &bindings
        )
        try enterMatchArmAndBind(
            labelPrefix: "match_arm\(armIdx)",
            pattern: arm.pattern,
            bindings: bindings,
            borrowedBindings: arm.borrowedBindings,
            guardExpr: arm.guardExpr,
            failBlock: failBlock,
            dropUnusedRvalueSubject: subject.dropUnusedRvalue,
            subjectReg: subject.reg,
            subjectIRType: subject.irType,
            rvalueSubjectMovedFlag: rvalueSubjectMovedFlag
        )
        try lowerStatements(arm.body)
        let armTerminated = isCurrentBlockTerminated
        popScope(emitCleanup: !armTerminated)
        if !armTerminated {
            terminate(.jump(mergeBlock))
        }
        return (failBlock, armTerminated)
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
        let captureSignatures = try capList.enumerated().map { idx, cap in
            IRCaptureSignature(
                index: idx,
                name: cap.key.name,
                type: try lowerer.module.lowerType(cap.lilaType),
                isOwnedMove: false
            )
        }
        let hoistedID = lowerer.allocateFunctionStub(
            name: hoistedName,
            displayName: name,
            params: try lowerer.lowerParams(params),
            returnType: returnType,
            returnIRType: try lowerer.module.lowerType(returnType),
            effects: annotations.effectiveEffects(default: .unannotatedDefault),
            annotations: annotations,
            captureCount: capList.count,
            captures: captureSignatures,
            isComptimeOnly: isComptime
        )

        // Resolve capture cell registers by exact lexical key so sibling/outer
        // captures with the same name or depth cannot alias this binding.
        var capCellRegs: [IRReg] = []
        capCellRegs.reserveCapacity(capList.count)
        for cap in capList {
            guard let cReg = captureCellReg(for: cap.key) else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "missing capture cell for '\(cap.key.name)' at scope depth \(cap.key.scopeDepth) (scope \(cap.key.scopeID))"
                )
            }
            capCellRegs.append(cReg)
        }

        let closureType = functionIRType(for: hoistedID)
        let closureReg = allocReg(name: name, type: closureType)
        emit(.makeClosure(dst: closureReg, funcID: hoistedID, captures: capCellRegs))
        let fnDepth = scopeStack.count
        let currentFrame = scopeStack[scopeStack.count - 1]
        let fnKey = CaptureKey(
            scopeNamespace: funcID,
            scopeID: currentFrame.id,
            scopeDepth: fnDepth,
            name: name
        )
        if capturedKeys.contains(fnKey) {
            let cellReg = allocReg(name: "\(name)_cell", type: .captureCell(closureType))
            emit(.allocCell(dst: cellReg, initial: closureReg))
            scopeStack[scopeStack.count - 1].vars.append(VarSlot(
                name: name,
                lilaType: .function(
                    params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: returnType
                ),
                irType: closureType,
                reg: cellReg,
                moveFlagReg: nil,
                isCaptured: true,
                needsDrop: false
            ))
        } else {
            scopeStack[scopeStack.count - 1].nestedFuncs[name] = NestedFuncBinding(
                reg: closureReg,
                funcID: hoistedID,
                captureRegs: capCellRegs
            )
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
        pattern: LilaPattern,
        bindings: [PatternBinding],
        borrowedBindings: [String: LilaType],
        guardExpr: LoweredExpr?,
        failBlock: IRBlockID,
        dropUnusedRvalueSubject: Bool,
        subjectReg: IRReg,
        subjectIRType: IRType,
        rvalueSubjectMovedFlag: IRReg? = nil
    ) throws {
        pushScope()
        bindMatchArmBindings(bindings, borrowedBindings: borrowedBindings)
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
        if let rvalueSubjectMovedFlag {
            emit(.markMoved(flag: rvalueSubjectMovedFlag))
        }
        if dropUnusedRvalueSubject {
            try emitUnusedRvaluePatternDrops(
                pattern: pattern,
                valueReg: subjectReg,
                valueIRType: subjectIRType
            )
        }
    }

    private func bindMatchArmBindings(_ bindings: [PatternBinding], borrowedBindings: [String: LilaType]) {
        for binding in bindings {
            if binding.isResolvedBorrow {
                bindLocalSlot(
                    name: binding.name,
                    lilaType: binding.lilaType,
                    irType: binding.irType,
                    valueReg: binding.reg,
                    needsDrop: false,
                    reuseUnownedReg: true
                )
            } else if let borrowedType = borrowedBindings[binding.name] {
                let (boundReg, slotIRType) = emitBorrowedPatternBinding(binding, borrowedType: borrowedType)
                bindLocalSlot(
                    name: binding.name,
                    lilaType: borrowedType,
                    irType: slotIRType,
                    valueReg: boundReg,
                    needsDrop: false,
                    reuseUnownedReg: true
                )
            } else {
                bindLocalSlot(
                    name: binding.name,
                    lilaType: binding.lilaType,
                    irType: binding.irType,
                    valueReg: binding.reg,
                    needsDrop: lowerer.module.typeNeedsDrop(binding.lilaType),
                    reuseUnownedReg: true
                )
            }
        }
    }

    private func emitBorrowedPatternBinding(
        _ binding: PatternBinding,
        borrowedType: LilaType
    ) -> (boundReg: IRReg, slotIRType: IRType) {
        let borrowKind = borrowedType.pointerKind ?? .local(isMutable: false)
        if case .pointer(.local(isMutable: true), let ptIR) = binding.irType, borrowKind == .local(isMutable: false) {
            return emitConvertPointer(src: binding.reg, pointeeIR: ptIR, kind: .local(isMutable: false))
        }
        if case .pointer(.multiple(isMutable: true), let ptIR) = binding.irType,
           borrowKind == .local(isMutable: false),
           case .pointer(.local(isMutable: false), let targetPt) = borrowedType,
           !targetPt.isPointer {
            return emitConvertPointer(src: binding.reg, pointeeIR: ptIR, kind: .local(isMutable: false))
        }
        return emitMakeLocalPtrFromValue(reg: binding.reg, irType: binding.irType, kind: borrowKind)
    }

    private func emitPatternCheck(
        pattern: LilaPattern,
        valueReg: IRReg,
        valueIRType: IRType,
        valueLilaType: LilaType,
        onMatch: IRBlockID,
        onFail: IRBlockID
    ) throws {
        switch pattern {
        case .wildcard, .binding, .mutableBinding, .identifier:
            terminate(.jump(onMatch))

        case .intLiteral(let v):
            let irConst = try Self.exactIntPatternConst(v, for: valueIRType)
            emitBranchEqualConst(valueReg: valueReg, const: irConst, type: valueIRType, onMatch: onMatch, onFail: onFail)

        case .boolLiteral(let b):
            emitBranchEqualConst(valueReg: valueReg, const: .bool(b), type: .bool, onMatch: onMatch, onFail: onFail)

        case .stringLiteral(let s):
            emitBranchEqualConst(valueReg: valueReg, const: .string(s), type: .string, onMatch: onMatch, onFail: onFail)

        case .tuple(let subpatterns):
            guard case .structType(let sid) = valueIRType else {
                terminate(.jump(onFail))
                return
            }
            let layout = lowerer.module.structs[sid]
            guard layout.isTuple, subpatterns.count == layout.fields.count else {
                terminate(.jump(onFail))
                return
            }
            _ = valueLilaType
            for (index, subpattern) in subpatterns.enumerated() {
                let field = layout.fields[index]
                let fieldReg = allocReg(type: field.irType)
                emit(.getField(dst: fieldReg, target: valueReg, fieldIndex: index))
                let nextBlock = newBlock(label: "pat_tuple_\(sid)_\(index)")
                try emitPatternCheck(
                    pattern: subpattern,
                    valueReg: fieldReg,
                    valueIRType: field.irType,
                    valueLilaType: field.type.toLilaType(),
                    onMatch: nextBlock,
                    onFail: onFail
                )
                switchToBlock(nextBlock)
            }
            terminate(.jump(onMatch))

        case .variant(let expectedTypeName, let variantName, let subpatterns):
            try emitUnionVariantPatternTest(
                expectedTypeName: expectedTypeName,
                variantName: variantName,
                subpatterns: subpatterns,
                valueReg: valueReg,
                valueIRType: valueIRType,
                onMatch: onMatch,
                onFail: onFail
            )
        }
    }

    private func resolvePatternUnionID(
        expectedTypeName: String?,
        valueIRType: IRType
    ) throws -> IRTypeID {
        if case .unionType(let id) = valueIRType {
            return id
        }
        if let name = expectedTypeName {
            if let id = lowerer.module.unionIDByName[name] {
                return id
            }
            let mangled = LilaType.custom(name).mangledName
            if let id = lowerer.module.unionIDByName[mangled] {
                return id
            }
        }
        throw LilaIRLowererError.unsupportedConstruct("unknown union type in pattern")
    }

    private func emitUnionVariantPatternTest(
        expectedTypeName: String?,
        variantName: String,
        subpatterns: [LilaPattern],
        valueReg: IRReg,
        valueIRType: IRType,
        onMatch: IRBlockID,
        onFail: IRBlockID
    ) throws {
        let uid = try resolvePatternUnionID(expectedTypeName: expectedTypeName, valueIRType: valueIRType)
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
                valueLilaType: fLayout.type.toLilaType(),
                onMatch: nextSubBlock,
                onFail: onFail
            )
            switchToBlock(nextSubBlock)
        }
        terminate(.jump(onMatch))
    }

    private func collectPatternBindings(
        pattern: LilaPattern,
        valueReg: IRReg,
        valueIRType: IRType,
        valueLilaType: LilaType,
        storageRef: IRReg?,
        borrowedBindings: [String: LilaType],
        bindings: inout [PatternBinding]
    ) throws {
        switch pattern {
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        case .binding(let name), .mutableBinding(let name), .identifier(let name):
            if let borrowedType = borrowedBindings[name], let storageRef {
                let bound = try makeResolvedBorrowedPatternBinding(
                    name: name,
                    borrowedType: borrowedType,
                    valueIRType: valueIRType,
                    storageRef: storageRef
                )
                bindings.append(bound)
                return
            }
            let bReg = allocReg(name: name, type: valueIRType)
            emit(.copy(dst: bReg, src: valueReg))
            bindings.append(PatternBinding(name: name, reg: bReg, lilaType: valueLilaType, irType: valueIRType))
        case .tuple(let subpatterns):
            guard case .structType(let sid) = valueIRType else {
                throw LilaIRLowererError.unsupportedConstruct("tuple pattern on non-tuple IR type \(valueIRType.displayName)")
            }
            let layout = lowerer.module.structs[sid]
            guard layout.isTuple, subpatterns.count == layout.fields.count else {
                throw LilaIRLowererError.unsupportedConstruct("tuple pattern arity mismatch for '\(layout.name)'")
            }
            for (index, subpattern) in subpatterns.enumerated() {
                let field = layout.fields[index]
                let childRef = try makePatternChildRef(
                    storageRef: storageRef,
                    fieldIndex: index,
                    fieldIRType: field.irType
                )
                if let name = Self.simpleBindingName(subpattern),
                   let borrowedType = borrowedBindings[name],
                   let childRef {
                    let bound = try makeResolvedBorrowedPatternBinding(
                        name: name,
                        borrowedType: borrowedType,
                        valueIRType: field.irType,
                        storageRef: childRef
                    )
                    bindings.append(bound)
                    continue
                }
                let fieldReg = allocReg(type: field.irType)
                emit(.getField(dst: fieldReg, target: valueReg, fieldIndex: index))
                try collectPatternBindings(
                    pattern: subpattern,
                    valueReg: fieldReg,
                    valueIRType: field.irType,
                    valueLilaType: field.type.toLilaType(),
                    storageRef: childRef,
                    borrowedBindings: borrowedBindings,
                    bindings: &bindings
                )
            }
        case .variant(let expectedTypeName, let variantName, let subpatterns):
            let uid = try resolvePatternUnionID(expectedTypeName: expectedTypeName, valueIRType: valueIRType)
            let uLayout = lowerer.module.unions[uid]
            guard let vIdx = uLayout.variantIndex(named: variantName) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' in union '\(uLayout.name)'")
            }
            let vFields = uLayout.variants[vIdx].fields
            guard subpatterns.count == vFields.count else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "pattern for variant '\(variantName)' has \(subpatterns.count) fields, expected \(vFields.count)"
                )
            }
            for (fIdx, subpattern) in subpatterns.enumerated() {
                let field = vFields[fIdx]
                let childRef = try makePatternChildRef(
                    storageRef: storageRef,
                    fieldIndex: fIdx,
                    fieldIRType: field.irType
                )
                if let name = Self.simpleBindingName(subpattern),
                   let borrowedType = borrowedBindings[name],
                   let childRef {
                    let bound = try makeResolvedBorrowedPatternBinding(
                        name: name,
                        borrowedType: borrowedType,
                        valueIRType: field.irType,
                        storageRef: childRef
                    )
                    bindings.append(bound)
                    continue
                }
                let fieldReg = allocReg(type: field.irType)
                emit(.getUnionField(dst: fieldReg, target: valueReg, fieldIndex: fIdx))
                try collectPatternBindings(
                    pattern: subpattern,
                    valueReg: fieldReg,
                    valueIRType: field.irType,
                    valueLilaType: field.type.toLilaType(),
                    storageRef: childRef,
                    borrowedBindings: borrowedBindings,
                    bindings: &bindings
                )
            }
        }
    }

    private static func simpleBindingName(_ pattern: LilaPattern) -> String? {
        switch pattern {
        case .binding(let name), .mutableBinding(let name), .identifier(let name):
            return name
        case .wildcard, .tuple, .variant, .intLiteral, .boolLiteral, .stringLiteral:
            return nil
        }
    }

    private func makePatternChildRef(
        storageRef: IRReg?,
        fieldIndex: Int,
        fieldIRType: IRType
    ) throws -> IRReg? {
        guard let storageRef else { return nil }
        let childRef = allocReg(type: .ref(fieldIRType))
        emit(.refField(
            dst: childRef,
            baseRef: storageRef,
            fieldIndex: fieldIndex,
            autoDerefPointer: false
        ))
        return childRef
    }

    private func makeResolvedBorrowedPatternBinding(
        name: String,
        borrowedType: LilaType,
        valueIRType: IRType,
        storageRef: IRReg
    ) throws -> PatternBinding {
        let borrowKind = borrowedType.pointerKind ?? .local(isMutable: false)
        let boundReg: IRReg
        let boundIRType: IRType
        let needsPointerHandleConversion: Bool
        switch valueIRType {
        case .pointer(.local(isMutable: true), _):
            needsPointerHandleConversion = borrowKind == .local(isMutable: false)
        case .pointer(.multiple(isMutable: true), _):
            needsPointerHandleConversion =
                borrowKind == .local(isMutable: false)
                && borrowedType.pointeeType?.isPointer == false
        default:
            needsPointerHandleConversion = false
        }
        if needsPointerHandleConversion {
            let fieldValReg = allocReg(type: valueIRType)
            emit(.loadRef(dst: fieldValReg, ref: storageRef))
            let (converted, _) = emitConvertPointer(
                src: fieldValReg,
                pointeeIR: Self.pointeeIRType(of: valueIRType),
                kind: borrowKind
            )
            boundReg = converted
            boundIRType = try lowerer.module.lowerType(borrowedType)
        } else {
            let (ptrReg, ptrIR) = emitMakeLocalPtrFromRef(
                refReg: storageRef,
                pointeeIR: valueIRType,
                kind: borrowKind
            )
            boundReg = ptrReg
            boundIRType = ptrIR
        }
        return PatternBinding(
            name: name,
            reg: boundReg,
            lilaType: borrowedType,
            irType: boundIRType,
            isResolvedBorrow: true
        )
    }

    private static func exactIntPatternConst(_ v: Int64, for irType: IRType) throws -> IRConst {
        switch irType {
        case .int8:
            return try checkedIntPatternConst(v, for: irType, as: Int8.self) { .int8($0) }
        case .int16:
            return try checkedIntPatternConst(v, for: irType, as: Int16.self) { .int16($0) }
        case .int32:
            return try checkedIntPatternConst(v, for: irType, as: Int32.self) { .int32($0) }
        case .int64:
            return .int64(v)
        case .uint8:
            return try checkedIntPatternConst(v, for: irType, as: UInt8.self) { .uint8($0) }
        case .uint16:
            return try checkedIntPatternConst(v, for: irType, as: UInt16.self) { .uint16($0) }
        case .uint32:
            return try checkedIntPatternConst(v, for: irType, as: UInt32.self) { .uint32($0) }
        case .uint64:
            return try checkedIntPatternConst(v, for: irType, as: UInt64.self) { .uint64($0) }
        case .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle,
             .pointer, .function, .erasedClosure, .invocation, .threadHandle, .reflectDescriptor,
             .invocationInfo, .ref, .captureCell:
            throw LilaIRLowererError.unsupportedConstruct("integer pattern for non-integer IR type '\(irType)'")
        }
    }

    private static func checkedIntPatternConst<T: FixedWidthInteger>(
        _ v: Int64,
        for irType: IRType,
        as _: T.Type,
        _ convert: (T) -> IRConst
    ) throws -> IRConst {
        guard let exact = T(exactly: v) else {
            throw LilaIRLowererError.unsupportedConstruct("integer pattern '\(v)' out of range for IR type '\(irType)'")
        }
        return convert(exact)
    }

    // MARK: - Statement Lowering Helpers

    private func lowerLetValue(type: LilaType, valueExpr: LoweredExpr) throws -> (IRReg, IRType) {
        guard case .pointer(.local(let isMut), let pointeeType) = type else {
            return try lowerExpr(valueExpr)
        }
        let kind: LilaPointerKind = .local(isMutable: isMut)
        if case .mutBorrow(let inner) = valueExpr.kind {
            return try lowerMutBorrowLetValue(inner: inner, pointeeType: pointeeType, kind: kind)
        }
        if pointeeType.isPointer && isPointerTypedExpr(valueExpr) {
            return try lowerPointerTypedLetValue(valueExpr, kind: kind)
        }
        if !isPointerTypedExpr(valueExpr) {
            return try lowerValueLetPointer(valueExpr, kind: kind)
        }
        return try lowerExpr(valueExpr)
    }

    private func lowerMutBorrowLetValue(
        inner: LoweredExpr,
        pointeeType: LilaType,
        kind: LilaPointerKind
    ) throws -> (IRReg, IRType) {
        if !pointeeType.isPointer && isPointerTypedExpr(inner) {
            let (rawReg, rawType) = try lowerExpr(inner)
            let (baseReg, baseType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: false)
            return emitConvertPointer(src: baseReg, pointeeIR: Self.pointeeIRType(of: baseType), kind: kind)
        }
        if Self.isAddressableExpr(inner) {
            let (refReg, targetIR, _) = try resolveMutableRefTyped(inner, allowShallowPointerDeref: !pointeeType.isPointer)
            return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: kind)
        }
        let (rawReg, rawType) = try lowerExpr(inner)
        return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: kind)
    }

    private func lowerPointerTypedLetValue(_ valueExpr: LoweredExpr, kind: LilaPointerKind) throws -> (IRReg, IRType) {
        if Self.isAddressableExpr(valueExpr) {
            if case .pointer(_, let inner) = exprLilaType(valueExpr), inner.isPointer {
                let (rawReg, rawType) = try lowerExpr(valueExpr)
                return emitConvertPointer(src: rawReg, pointeeIR: Self.pointeeIRType(of: rawType), kind: kind)
            }
            let (refReg, targetIR, _) = try resolveMutableRefTyped(valueExpr, allowShallowPointerDeref: false)
            return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: kind)
        }
        let (rawReg, rawType) = try lowerExpr(valueExpr)
        if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
            return emitConvertPointer(src: rawReg, pointeeIR: innerIR, kind: kind)
        }
        return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: kind)
    }

    private func lowerValueLetPointer(_ valueExpr: LoweredExpr, kind: LilaPointerKind) throws -> (IRReg, IRType) {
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
        emit(.binary(dst: condInitReg, op: IRBinaryOp(cmpOp), lhs: curReg, rhs: boundReg))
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
        if isInclusive {
            // Check `cur == bound` before incrementing so inclusive loops up to `T.max` do not overflow.
            let eqReg = allocReg(type: .bool)
            emit(.binary(dst: eqReg, op: IRBinaryOp.equal, lhs: curReg, rhs: boundReg))
            let incBlock = newBlock(label: "for_inc")
            terminate(.branch(cond: eqReg, thenBlock: exitBlock, elseBlock: incBlock))
            switchToBlock(incBlock)
            try emitForRangeStepIncrement(curReg: curReg, startIRType: startIRType)
            terminate(.jump(checkBlock))
        } else {
            try emitForRangeStepIncrement(curReg: curReg, startIRType: startIRType)
            let condStepReg = allocReg(type: .bool)
            emit(.binary(dst: condStepReg, op: IRBinaryOp.lessThan, lhs: curReg, rhs: boundReg))
            terminate(.branch(cond: condStepReg, thenBlock: checkBlock, elseBlock: exitBlock))
        }

        switchToBlock(exitBlock)
    }

    private func emitForRangeStepIncrement(curReg: IRReg, startIRType: IRType) throws {
        let oneReg = emitConst(try typedOneConstant(for: startIRType), type: startIRType)
        let nextVal = allocReg(type: startIRType)
        emit(.binary(dst: nextVal, op: IRBinaryOp.add, lhs: curReg, rhs: oneReg))
        emit(.copy(dst: curReg, src: nextVal))
    }

    private func lowerMatchSubject(_ subjectExpr: LoweredExpr) throws -> MatchSubject {
        pushTempFrame()
        let (rawReg, rawIRType) = try lowerExpr(subjectExpr)
        flushCurrentTempFrame(excludingReg: rawReg)
        let rawExprLilaType = lowerer.exprTypes[subjectExpr.id]
        let isOwnedRvalue = !Self.isAddressableExpr(subjectExpr)
        if case .pointer = rawIRType {
            let (derefReg, derefIRType) = emitAutoDerefAll(reg: rawReg, irType: rawIRType)
            let storageRef = try emitRefPointerToInnermostPointee(
                ptrReg: rawReg,
                ptrIRType: rawIRType
            ).refReg
            let lilaType = Self.unwrapAllPointerLilaType(rawExprLilaType).flatMap {
                $0 != .void ? $0 : nil
            } ?? inferLilaType(from: derefIRType)
            let ownedPointer: OwnedMatchPointerSubject?
            if isOwnedRvalue && needsDropForIRType(rawIRType) {
                ownedPointer = OwnedMatchPointerSubject(reg: rawReg, irType: rawIRType)
            } else {
                ownedPointer = nil
            }
            return MatchSubject(
                reg: derefReg,
                irType: derefIRType,
                lilaType: lilaType,
                storageRef: storageRef,
                dropUnusedRvalue: false,
                ownedPointerSubject: ownedPointer
            )
        }
        let lilaType = Self.unwrapAllPointerLilaType(rawExprLilaType).flatMap {
            $0 != .void ? $0 : nil
        } ?? inferLilaType(from: rawIRType)
        let storageRef: IRReg?
        if Self.isAddressableExpr(subjectExpr) {
            storageRef = try resolveMutableRefTypedForContainer(subjectExpr).refReg
        } else {
            storageRef = nil
        }
        return MatchSubject(
            reg: rawReg,
            irType: rawIRType,
            lilaType: lilaType,
            storageRef: storageRef,
            dropUnusedRvalue: isOwnedRvalue && needsDropForIRType(rawIRType),
            ownedPointerSubject: nil
        )
    }

    /// Drops the parts of an rvalue match subject that the matching pattern does not bind.
    /// Bound parts transfer ownership to arm-slot bindings; wildcarded/nested-unused fields
    /// are dropped here so partial patterns over multi-field unions do not leak.
    private func emitUnusedRvaluePatternDrops(
        pattern: LilaPattern,
        valueReg: IRReg,
        valueIRType: IRType
    ) throws {
        switch pattern {
        case .wildcard:
            if needsDropForIRType(valueIRType) {
                emitDrop(valueReg)
            }
        case .binding, .mutableBinding, .identifier:
            break
        case .intLiteral, .boolLiteral, .stringLiteral:
            if needsDropForIRType(valueIRType) {
                emitDrop(valueReg)
            }
        case .variant(let expectedTypeName, let variantName, let subpatterns):
            let uid = try resolvePatternUnionID(expectedTypeName: expectedTypeName, valueIRType: valueIRType)
            let uLayout = lowerer.module.unions[uid]
            guard let vIdx = uLayout.variantIndex(named: variantName) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' in union '\(uLayout.name)'")
            }
            let vFields = uLayout.variants[vIdx].fields
            guard subpatterns.count == vFields.count else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "pattern for variant '\(variantName)' has \(subpatterns.count) fields, expected \(vFields.count)"
                )
            }
            guard !vFields.isEmpty else { return }
            for idx in stride(from: vFields.count - 1, through: 0, by: -1) {
                let fLayout = vFields[idx]
                let fReg = allocReg(type: fLayout.irType)
                emit(.getUnionField(dst: fReg, target: valueReg, fieldIndex: idx))
                try emitUnusedRvaluePatternDrops(
                    pattern: subpatterns[idx],
                    valueReg: fReg,
                    valueIRType: fLayout.irType
                )
            }
        case .tuple(let subpatterns):
            guard case .structType(let sid) = valueIRType else {
                throw LilaIRLowererError.unsupportedConstruct("tuple pattern drops on non-tuple IR type")
            }
            let layout = lowerer.module.structs[sid]
            guard layout.isTuple, subpatterns.count == layout.fields.count else {
                throw LilaIRLowererError.unsupportedConstruct("tuple pattern arity mismatch in drop emission")
            }
            for idx in stride(from: subpatterns.count - 1, through: 0, by: -1) {
                let fLayout = layout.fields[idx]
                let fReg = allocReg(type: fLayout.irType)
                emit(.getField(dst: fReg, target: valueReg, fieldIndex: idx))
                try emitUnusedRvaluePatternDrops(
                    pattern: subpatterns[idx],
                    valueReg: fReg,
                    valueIRType: fLayout.irType
                )
            }
        }
    }

    private func emitMatchTrap() {
        let msgReg = emitConst(.string("non-exhaustive match at runtime"), type: .string)
        let trapOut = allocReg(type: .void)
        emit(.intrinsic(dst: trapOut, op: .trap, typeArgs: [], args: [msgReg]))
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
        emit(.binary(dst: eqReg, op: IRBinaryOp.equal, lhs: valueReg, rhs: constReg))
        terminate(.branch(cond: eqReg, thenBlock: onMatch, elseBlock: onFail))
    }

}
