// ExpressionLowering.swift
//
// Expression lowering (`lowerExpr`), call argument/object instantiation helpers,
// in-place mutable `Ref` resolution, and type/constant conversion utilities.

import Foundation

extension FunctionLowerer {
    // MARK: - Expressions

    func lowerExpr(
        _ expr: LoweredExpr,
        recordIfTemp: Bool = false,
        expectedType: IRType? = nil
    ) throws -> (reg: IRReg, irType: IRType) {
        let savedSpan = currentSourceSpan
        if let span = lowerer.exprSpans[expr.id] {
            currentSourceSpan = span
        }
        defer { currentSourceSpan = savedSpan }
        return try lowerExprInner(expr, recordIfTemp: recordIfTemp, expectedType: expectedType)
    }

    private func lowerExprInner(
        _ expr: LoweredExpr,
        recordIfTemp: Bool = false,
        expectedType: IRType? = nil
    ) throws -> (reg: IRReg, irType: IRType) {
        switch expr.kind {
        case .intLiteral(let raw):
            guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaIRLowererError.unsupportedConstruct("integer literal '\(raw)' out of Int64 range")
            }
            return (emitConst(.int64(v), type: .int64), .int64)

        case .floatLiteral(let raw):
            guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                throw LilaIRLowererError.unsupportedConstruct("invalid float literal '\(raw)'")
            }
            return (emitConst(.float64(d), type: .float64), .float64)

        case .int8(let v):
            return (emitConst(.int8(v), type: .int8), .int8)
        case .int16(let v):
            return (emitConst(.int16(v), type: .int16), .int16)
        case .int32(let v):
            return (emitConst(.int32(v), type: .int32), .int32)
        case .int64(let v):
            return (emitConst(.int64(v), type: .int64), .int64)
        case .uint8(let v):
            return (emitConst(.uint8(v), type: .uint8), .uint8)
        case .uint16(let v):
            return (emitConst(.uint16(v), type: .uint16), .uint16)
        case .uint32(let v):
            return (emitConst(.uint32(v), type: .uint32), .uint32)
        case .uint64(let v):
            return (emitConst(.uint64(v), type: .uint64), .uint64)
        case .float32(let v):
            return (emitConst(.float32(v), type: .float32), .float32)
        case .float64(let v):
            return (emitConst(.float64(v), type: .float64), .float64)
        case .string(let s):
            return (emitConst(.string(s), type: .string), .string)
        case .boolean(let b):
            return (emitConst(.bool(b), type: .bool), .bool)

        case .numericConvert(let target, let inner):
            let (rawInnerReg, rawInnerType) = try lowerExpr(inner)
            let (innerReg, _) = emitAutoDerefPrimitiveIfNeeded(rawInnerReg, irType: rawInnerType)
            let dstType = try lowerer.module.lowerType(target)
            let dst = allocReg(type: dstType)
            emit(.numericConvert(dst: dst, target: dstType, src: innerReg))
            return (dst, dstType)

        case .variable(let name):
            return try lowerVariable(name)

        case .functionRef(let canonical):
            return try lowerFunctionRef(canonical)

        case .methodReference(let key):
            let dst = emitConst(.methodReference(key), type: .string)
            return (dst, .string)

        case .selfRef:
            return try lowerSelfRef()

        case .unary(let op, let operand):
            let (rawOpReg, rawOpType) = try lowerExpr(operand)
            let (opReg, opType) = emitAutoDerefPrimitiveIfNeeded(rawOpReg, irType: rawOpType)
            let resType: IRType = (op == .not) ? .bool : opType
            let dst = allocReg(type: resType)
            emit(.unary(dst: dst, op: IRUnaryOp(op), src: opReg))
            return (dst, resType)

        case .binary(let op, let lhsExpr, let rhsExpr):
            return try lowerBinary(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr)

        case .take(let inner):
            return try lowerTake(inner, recordIfTemp: recordIfTemp)

        case .mutBorrow(let inner):
            return try lowerMutBorrow(inner)

        case .allocPointer(let kind, let inner):
            return try lowerAllocPointer(kind: kind, inner: inner, recordIfTemp: recordIfTemp)

        case .convertPointer(let targetKind, let inner):
            return try lowerConvertPointer(targetKind: targetKind, inner: inner, recordIfTemp: recordIfTemp)

        case .constructBuffer(let elemExprs, let capacity):
            return try lowerConstructBuffer(
                elemExprs: elemExprs,
                capacity: capacity,
                exprID: expr.id,
                expectedType: expectedType,
                recordIfTemp: recordIfTemp
            )

        case .constructObjectDirect(let typeName, let fieldInits):
            return try lowerConstructObjectDirect(typeName: typeName, fieldInits: fieldInits, recordIfTemp: recordIfTemp)

        case .constructTuple(let type, let elements):
            return try lowerConstructTuple(type: type, elements: elements, recordIfTemp: recordIfTemp)

        case .optionalTake(let target, let unionType):
            return try lowerOptionalTake(target: target, unionType: unionType, recordIfTemp: recordIfTemp)

        case .constructUnion(let typeName, let variantName, let args):
            return try lowerConstructUnion(typeName: typeName, variantName: variantName, args: args, recordIfTemp: recordIfTemp)

        case .memberAccess(let targetExpr, let member):
            return try lowerMemberAccess(targetExpr: targetExpr, member: member, checkedType: lowerer.exprTypes[expr.id])

        case .call(let name, let args):
            return try lowerNamedCall(name: name, args: args, recordIfTemp: recordIfTemp)

        case .callValue(let calleeExpr, let args):
            return try lowerCallValue(calleeExpr: calleeExpr, args: args, recordIfTemp: recordIfTemp)

        case .methodCall(let targetExpr, let methodName, let args):
            return try lowerMethodCall(targetExpr: targetExpr, methodName: methodName, args: args, recordIfTemp: recordIfTemp)

        case .intrinsicCall(let name, let typeArgs, let args):
            return try lowerIntrinsicCall(name: name, typeArgs: typeArgs, args: args, recordIfTemp: recordIfTemp)

        case .createInvocation(let fnName, let argExprs, let movedVars, let defaultArgIndices):
            return try lowerCreateInvocation(
                fnName: fnName,
                argExprs: argExprs,
                movedVars: movedVars,
                defaultArgIndices: defaultArgIndices,
                recordIfTemp: recordIfTemp
            )

        case .loweredClosure(let name, let annotations, let captures, let params, let ret, let body):
            return try lowerLoweredClosure(name: name, annotations: annotations, captures: captures, params: params, returnType: ret, body: body, recordIfTemp: recordIfTemp)

        case .tryExpr(let inner, let targetResultType):
            return try lowerTryExpr(inner: inner, targetResultType: targetResultType, recordIfTemp: recordIfTemp)

        case .comptimeExpr(let inner):
            // Only reachable when lowering inside comptime mode itself
            return try lowerExpr(inner, recordIfTemp: recordIfTemp)

        case .compileError(let msgExpr):
            let (msgReg, _) = try lowerExpr(msgExpr)
            emit(.compileError(msg: msgReg))
            return (emitConst(.void, type: .void), .void)

        case .reflectCall(let method, let targetType, let args):
            return try lowerReflectCall(method: method, targetType: targetType, args: args)
        }
    }

    // MARK: - Expression Case Helpers

    private func lowerVariable(_ name: String) throws -> (reg: IRReg, irType: IRType) {
        if let desc = lowerer.comptimeInvocationLiterals[name] {
            return (emitConst(.invocationInfo(IRInvocationDescriptor(desc)), type: .invocationInfo), .invocationInfo)
        }
        switch lookupBindingForCurrentExpr(name) {
        case .variable(let v):
            return (emitLoadVar(v), v.irType)
        case .nestedFunc(let nested):
            return (nested.reg, functionIRType(for: nested.funcID))
        case nil:
            break
        }
        if let gid = lowerer.module.globalIDByName[name] {
            let g = lowerer.module.globals[gid]
            let dst = allocReg(type: g.irType)
            emit(.loadGlobal(dst: dst, globalID: gid))
            return (dst, g.irType)
        }
        if let fid = lowerer.module.funcIDByName[name] {
            let fnType = functionIRType(for: fid)
            let r = allocReg(type: fnType)
            emit(.makeClosure(dst: r, funcID: fid, captures: []))
            return (r, fnType)
        }
        throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)'")
    }

    func functionIRType(for fid: IRFuncID) -> IRType {
        guard lowerer.module.functions.indices.contains(fid) else {
            return .function(IRFunctionSignature(params: [], returnType: .void))
        }
        let fn = lowerer.module.functions[fid]
        let erasedSig = IRFunctionSignature(
            params: fn.signature.params,
            paramIsTake: fn.signature.paramIsTake,
            returnType: fn.signature.returnType,
            effects: fn.signature.effects,
            captures: []
        )
        return fn.captureCount > 0 ? .erasedClosure(erasedSig) : .function(erasedSig)
    }

    private func lowerFunctionRef(_ canonical: String) throws -> (reg: IRReg, irType: IRType) {
        if let nested = lookupNestedFunc(canonical) {
            return (nested.reg, functionIRType(for: nested.funcID))
        }
        guard let fid = lowerer.module.funcIDByName[canonical] else {
            throw LilaIRLowererError.unsupportedConstruct("undefined functionRef '\(canonical)'")
        }
        let fnType = functionIRType(for: fid)
        let r = allocReg(type: fnType)
        emit(.makeClosure(dst: r, funcID: fid, captures: []))
        return (r, fnType)
    }

    private func lowerSelfRef() throws -> (reg: IRReg, irType: IRType) {
        guard let selfReg, let selfContext else {
            throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct context")
        }
        switch selfContext.target {
        case .object(let oid):
            let objLayout = lowerer.module.objects[oid]
            if objLayout.isSynchronized {
                if selfContext.mode == .deinitializing {
                    let valReg = allocReg(type: .syncObjectType(oid))
                    emit(.loadRef(dst: valReg, ref: selfReg))
                    return (valReg, .syncObjectType(oid))
                }
                return (selfReg, .syncObjectType(oid))
            } else if selfContext.mode != .readOnly && selfContext.mode != .consuming {
                let valReg = allocReg(type: .objectType(oid))
                emit(.loadRef(dst: valReg, ref: selfReg))
                return (valReg, .objectType(oid))
            } else {
                return (selfReg, .objectType(oid))
            }
        case .struct(let sid):
            let valReg = allocReg(type: .structType(sid))
            emit(.loadRef(dst: valReg, ref: selfReg))
            return (valReg, .structType(sid))
        case .union(let uid):
            if selfContext.mode == .mutating {
                let valReg = allocReg(type: .unionType(uid))
                emit(.loadRef(dst: valReg, ref: selfReg))
                return (valReg, .unionType(uid))
            }
            return (selfReg, .unionType(uid))
        }
    }

    private func lowerBinary(op: LilaBinaryOp, lhsExpr: LoweredExpr, rhsExpr: LoweredExpr) throws -> (reg: IRReg, irType: IRType) {
        if op == .logicalAnd || op == .logicalOr {
            return try lowerShortCircuitBinary(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr)
        }
        let (rawLhsReg, rawLhsType) = try lowerExpr(lhsExpr)
        let (lhsReg, lhsType) = emitAutoDerefPrimitiveIfNeeded(rawLhsReg, irType: rawLhsType)
        let partialSaved = activePartialTemps.count
        pushPartialTempIfRvalue(rawLhsReg, expr: lhsExpr, irType: rawLhsType)
        let (rawRhsReg, rawRhsType) = try lowerExpr(rhsExpr)
        let (rhsReg, _) = emitAutoDerefPrimitiveIfNeeded(rawRhsReg, irType: rawRhsType)
        popPartialTemps(downTo: partialSaved)

        let resType: IRType
        switch op {
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .logicalXor:
            resType = .bool
        case .concat:
            resType = .string
        case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
             .logicalAnd, .logicalOr,
             .bitAnd, .bitOr, .bitXor, .shl, .shr:
            resType = lhsType
        }
        let dst = allocReg(type: resType)
        emit(.binary(dst: dst, op: IRBinaryOp(op), lhs: lhsReg, rhs: rhsReg))
        return (dst, resType)
    }

    private func lowerShortCircuitBinary(op: LilaBinaryOp, lhsExpr: LoweredExpr, rhsExpr: LoweredExpr) throws -> (reg: IRReg, irType: IRType) {
        let (rawLhsReg, rawLhsType) = try lowerExpr(lhsExpr)
        let (lhsReg, _) = emitAutoDerefPrimitiveIfNeeded(rawLhsReg, irType: rawLhsType)
        let resReg = allocReg(type: .bool)
        // Conditional temporaries created while evaluating the RHS join the enclosing
        // full-expression temp frame, guarded by a drop flag set only when the RHS
        // actually executes this iteration.
        let rhsTempFlag = allocReg(type: .bool)
        // Move-flag convention for `drop_if_live`: true = skip/moved, false = live/drop.
        emit(.loadConst(dst: rhsTempFlag, value: .bool(true)))
        let preBranchBlock = currentBlockIndex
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
        pushTempFrame()
        let (rawRhsReg, rawRhsType) = try lowerExpr(rhsExpr)
        let (rhsReg, _) = emitAutoDerefPrimitiveIfNeeded(rawRhsReg, irType: rawRhsType)
        emit(.copy(dst: resReg, src: rhsReg))
        emit(.loadConst(dst: rhsTempFlag, value: .bool(false)))
        let rhsTemps = takeCurrentTempFrame()
        let projected = projectConditionalTemps(rhsTemps, flag: rhsTempFlag, preBlock: preBranchBlock)
        appendConditionalTemps(projected, flag: rhsTempFlag)
        terminate(.jump(endBlock))

        switchToBlock(endBlock)
        return (resReg, .bool)
    }

    private func lowerTake(_ inner: LoweredExpr, recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        if case .selfRef = inner.kind {
            guard let selfReg else {
                throw LilaIRLowererError.unsupportedConstruct("'take self' outside consuming method")
            }
            if case .variable(let v) = lookupBinding("self") {
                if let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: "self"))
                    emit(.markMoved(flag: flag))
                } else if v.hasDropGuard && !v.guardPopped {
                    popTopGuardForAlwaysMovedSlot(name: "self")
                }
            }
            let sType = localType(selfReg)
            let dst = allocReg(type: sType)
            emit(.copy(dst: dst, src: selfReg))
            if recordIfTemp && needsDropForIRType(sType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, sType)
        }
        guard case .variable(let varName) = inner.kind else {
            throw LilaIRLowererError.unsupportedConstruct("'take' requires a variable")
        }
        switch lookupBindingForCurrentExpr(varName) {
        case .variable(let v):
            if v.isCaptured {
                let dst = allocReg(type: v.irType)
                emit(.loadCell(dst: dst, cell: v.reg))
                if recordIfTemp && needsDropForIRType(v.irType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, v.irType)
            }
            if let flag = v.moveFlagReg {
                emit(.checkNotMoved(flag: flag, name: varName))
                emit(.markMoved(flag: flag))
            } else if v.hasDropGuard && !v.guardPopped {
                popTopGuardForAlwaysMovedSlot(name: varName)
            }
            let dst = allocReg(type: v.irType)
            emit(.copy(dst: dst, src: v.reg))
            if recordIfTemp && needsDropForIRType(v.irType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, v.irType)
        case .nestedFunc:
            throw LilaIRLowererError.unsupportedConstruct("'take' target '\(varName)' is a nested function")
        case nil:
            break
        }
        if let gid = lowerer.module.globalIDByName[varName] {
            let g = lowerer.module.globals[gid]
            let dst = allocReg(type: g.irType)
            emit(.takeGlobal(dst: dst, globalID: gid, name: varName))
            if recordIfTemp && needsDropForIRType(g.irType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, g.irType)
        }
        throw LilaIRLowererError.unsupportedConstruct("'take' undefined variable '\(varName)'")
    }

    private func lowerMutBorrow(_ inner: LoweredExpr) throws -> (reg: IRReg, irType: IRType) {
        let ptrKind: LilaPointerKind = .local(isMutable: true)
        if isPointerTypedExpr(inner) {
            let (rawReg, rawType) = try lowerExpr(inner)
            let (baseReg, baseType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: false)
            return emitConvertPointer(src: baseReg, pointeeIR: Self.pointeeIRType(of: baseType), kind: ptrKind)
        }
        if !Self.isAddressableExpr(inner),
           let innerType = exprLilaType(inner),
           case .custom(let sName) = innerType,
           let sid = lowerer.module.structIDByName[sName],
           lowerer.module.structs[sid].callableTarget != nil {
            let (valReg, valIR) = try lowerExpr(inner, recordIfTemp: true)
            return emitMakeLocalPtrFromValue(reg: valReg, irType: valIR, kind: ptrKind)
        }
        let (refReg, targetIR, _) = try resolveMutableRefTyped(inner)
        return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: ptrKind)
    }

    private func lowerPointerPointeeExpr(
        wantsErasedPointee: Bool,
        inner: LoweredExpr
    ) throws -> (reg: IRReg, irType: IRType) {
        if wantsErasedPointee,
           case .loweredClosure(let name, let annotations, let captures, let params, let ret, let body) = inner.kind {
            return try lowerLoweredClosure(
                name: name,
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: ret,
                body: body,
                asErasedClosure: true,
                recordIfTemp: false
            )
        }
        if wantsErasedPointee, case .functionRef(let canonical) = inner.kind,
           let fid = lowerer.module.funcIDByName[canonical] {
            let erasedType: IRType = .erasedClosure(lowerer.module.functions[fid].signature)
            let r = allocReg(type: erasedType)
            emit(.makeClosure(dst: r, funcID: fid, captures: []))
            return (r, erasedType)
        }
        return try lowerExpr(inner)
    }

    private func lowerAllocPointer(kind: LilaPointerKind, inner: LoweredExpr, recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let isErasedKind = (kind == .single(isMutable: false) || kind == .local(isMutable: false))
        let isClosureOrErased: Bool = {
            if case .loweredClosure = inner.kind { return true }
            if case .erasedClosure = exprLilaType(inner) { return true }
            return false
        }()
        let (innerReg, innerType) = try lowerPointerPointeeExpr(
            wantsErasedPointee: isErasedKind && isClosureOrErased,
            inner: inner
        )
        // Non-single pointers (`multiple`/`isolated`) only borrow/share the closure wrapper;
        // if it has owned-move captures, record `innerReg` in the current temp frame so the temporary closure is cleaned up.
        if !kind.isSingle, case .loweredClosure(_, _, let captures, _, _, _) = inner.kind,
           captures.contains(where: \.isOwnedMove) {
            recordTemp(innerReg, needsDrop: true)
        }
        let irKind = IRPointerKind(kind)
        let ptrIRType: IRType = .pointer(irKind, innerType)
        let dst = allocReg(type: ptrIRType)
        emit(.allocPointer(dst: dst, kind: irKind, src: innerReg))
        if tempBufferBackedRegs.contains(innerReg) {
            tempBufferBackedRegs.insert(dst)
        }
        if recordIfTemp {
            recordTemp(dst, needsDrop: kind.isSingle)
        }
        return (dst, ptrIRType)
    }

    private func lowerConvertPointer(targetKind: LilaPointerKind, inner: LoweredExpr, recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let (innerReg, innerType) = try lowerExpr(inner)
        let pointeeIR: IRType
        if case .pointer(_, let p) = innerType {
            pointeeIR = p
        } else if let lilaType = exprLilaType(inner) {
            pointeeIR = try lowerer.module.lowerType(lilaType)
        } else {
            throw LilaIRLowererError.unsupportedConstruct(
                "pointer conversion requires a pointer operand, found \(innerType.displayName)"
            )
        }
        let irKind = IRPointerKind(targetKind)
        let ptrIRType: IRType = .pointer(irKind, pointeeIR)
        let dst = allocReg(type: ptrIRType)
        emit(.convertPointer(dst: dst, kind: irKind, src: innerReg))
        if tempBufferBackedRegs.contains(innerReg) {
            tempBufferBackedRegs.insert(dst)
        }
        if recordIfTemp {
            recordTemp(dst, needsDrop: targetKind.isSingle)
        }
        return (dst, ptrIRType)
    }

    private func lowerConstructBuffer(
        elemExprs: [LoweredExpr],
        capacity: Int,
        exprID: LoweredExprID,
        expectedType: IRType?,
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let savedPartial = activePartialTemps.count
        var elemRegs: [IRReg] = []
        elemRegs.reserveCapacity(elemExprs.count)
        var elemType: IRType?
        for e in elemExprs {
            let (eReg, eType) = try lowerExpr(e)
            if elemType == nil { elemType = eType }
            elemRegs.append(eReg)
            pushPartialTempIfRvalue(eReg, expr: e, irType: eType)
        }
        popPartialTemps(downTo: savedPartial)
        if let recorded = lowerer.exprTypes[exprID], case .buffer(let elemLila) = recorded, elemLila != .void {
            let recordedElemIR = try lowerer.module.lowerType(elemLila)
            if elemType == nil {
                elemType = recordedElemIR
            } else if elemType != recordedElemIR {
                throw LilaIRLowererError.invalidState(
                    "buffer element type mismatch: elements produce \(elemType!.displayName), annotation records \(recordedElemIR.displayName)"
                )
            }
        }
        if elemType == nil, case .buffer(let expectedElem) = expectedType {
            elemType = expectedElem
        }
        guard let resolvedElemType = elemType else {
            throw LilaIRLowererError.unsupportedConstruct(
                "cannot infer element type for empty buffer literal (missing checked expression type)"
            )
        }
        let bufType: IRType = .buffer(resolvedElemType)
        let dst = allocReg(type: bufType)
        emit(.constructBuffer(dst: dst, elements: elemRegs, capacity: capacity))
        if recordIfTemp { recordTemp(dst, needsDrop: true) }
        return (dst, bufType)
    }

    private func lowerConstructObjectDirect(typeName: String, fieldInits: [LoweredFieldInit], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        guard let oid = lowerer.module.objectIDByName[typeName] else {
            throw LilaIRLowererError.unsupportedConstruct("unknown object '\(typeName)'")
        }
        let objLayout = lowerer.module.objects[oid]
        let savedPartial = activePartialTemps.count
        var fieldRegsByIndex = Array<IRReg?>(repeating: nil, count: objLayout.fields.count)
        for fInit in fieldInits {
            guard let fIdx = objLayout.fieldIndex(named: fInit.name) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown field '\(fInit.name)' on '\(typeName)'")
            }
            let (fReg, fType) = try lowerExpr(
                fInit.expr,
                expectedType: objLayout.fields[fIdx].irType
            )
            fieldRegsByIndex[fIdx] = fReg
            pushPartialTempIfRvalue(fReg, expr: fInit.expr, irType: fType)
        }
        let orderedRegs = try fieldRegsByIndex.enumerated().map { idx, r -> IRReg in
            if let r { return r }
            if let defFn = objLayout.fields[idx].defaultFunc {
                let defReg = allocReg(type: objLayout.fields[idx].irType)
                emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                pushPartialTemp(defReg, needsDrop: needsDropForIRType(objLayout.fields[idx].irType))
                return defReg
            }
            throw LilaIRLowererError.unsupportedConstruct("missing field '\(objLayout.fields[idx].name)' in constructObjectDirect")
        }
        popPartialTemps(downTo: savedPartial)
        let objIRType: IRType = .objectType(oid)
        let dst = allocReg(type: objIRType)
        emit(.constructObject(dst: dst, typeID: oid, fields: orderedRegs))
        if recordIfTemp && objLayout.needsDrop { recordTemp(dst, needsDrop: true) }
        return (dst, objIRType)
    }

    private func lowerConstructTuple(
        type: LilaType,
        elements: [LoweredExpr],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let name = type.mangledName
        guard let sid = lowerer.module.structIDByName[name] else {
            throw LilaIRLowererError.unsupportedConstruct("missing tuple layout '\(name)'")
        }
        let layout = lowerer.module.structs[sid]
        guard layout.isTuple, layout.fields.count == elements.count else {
            throw LilaIRLowererError.unsupportedConstruct("tuple layout arity mismatch for '\(name)'")
        }
        let savedPartial = activePartialTemps.count
        var fieldRegs: [IRReg] = []
        fieldRegs.reserveCapacity(elements.count)
        for element in elements {
            let (reg, irType) = try lowerExpr(element)
            fieldRegs.append(reg)
            pushPartialTempIfRvalue(reg, expr: element, irType: irType)
        }
        popPartialTemps(downTo: savedPartial)
        let tupleIRType: IRType = .structType(sid)
        let dst = allocReg(type: tupleIRType)
        emit(.constructStruct(dst: dst, typeID: sid, fields: fieldRegs))
        if recordIfTemp && layout.needsDrop {
            recordTemp(dst, needsDrop: true)
        }
        return (dst, tupleIRType)
    }

    private func lowerOptionalTake(target: LoweredExpr, unionType: LilaType, recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let mangled = unionType.mangledName
        guard let uid = lowerer.module.unionIDByName[mangled] else {
            throw LilaIRLowererError.unsupportedConstruct("unknown union '\(unionType.descriptionName)' in Optional.take")
        }
        let uLayout = lowerer.module.unions[uid]
        guard let noneIdx = uLayout.variantIndex(named: "None") else {
            throw LilaIRLowererError.unsupportedConstruct("missing 'None' variant on '\(unionType.descriptionName)'")
        }
        let targetRef = try resolveMutableRef(target)
        let noneReg = allocReg(type: .unionType(uid))
        emit(.constructUnion(dst: noneReg, typeID: uid, variantIndex: noneIdx, fields: []))
        let dst = allocReg(type: .unionType(uid))
        emit(.swapRef(dst: dst, ref: targetRef, src: noneReg))
        recordResultTempIfNeeded(dst, irType: .unionType(uid), recordIfTemp: recordIfTemp)
        return (dst, .unionType(uid))
    }

    private func lowerConstructUnion(typeName: String, variantName: String, args: [LoweredCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        guard let uid = lowerer.module.unionIDByName[typeName] else {
            throw LilaIRLowererError.unsupportedConstruct("unknown union '\(typeName)'")
        }
        let uLayout = lowerer.module.unions[uid]
        guard let vIdx = uLayout.variantIndex(named: variantName) else {
            throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' on '\(typeName)'")
        }
        let savedPartial = activePartialTemps.count
        var argRegs: [IRReg] = []
        argRegs.reserveCapacity(args.count)
        for arg in args {
            let (aReg, aType) = try lowerExpr(arg.expr)
            argRegs.append(aReg)
            pushPartialTempIfRvalue(aReg, expr: arg.expr, irType: aType)
        }
        popPartialTemps(downTo: savedPartial)
        let uIRType: IRType = .unionType(uid)
        let dst = allocReg(type: uIRType)
        emit(.constructUnion(dst: dst, typeID: uid, variantIndex: vIdx, fields: argRegs))
        if recordIfTemp && uLayout.needsDrop { recordTemp(dst, needsDrop: true) }
        return (dst, uIRType)
    }

    private func lowerMemberAccess(targetExpr: LoweredExpr, member: String, checkedType: LilaType? = nil) throws -> (reg: IRReg, irType: IRType) {
        let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)
        recordTempIfRvalue(rawTargetReg, expr: targetExpr, irType: rawTargetType)
        let (targetReg, targetType) = emitAutoDerefAll(reg: rawTargetReg, irType: rawTargetType)
        let fieldInfo = try lookupAggregateField(
            in: targetType,
            member: member,
            nonAggregateError: "member access '\(member)' on non-aggregate type \(targetType.displayName)"
        )
        let dst = allocReg(type: fieldInfo.layout.irType)
        emit(.getField(dst: dst, target: targetReg, fieldIndex: fieldInfo.index))
        if case .pointer(.local(isMutable: true), let ptIR) = fieldInfo.layout.irType,
           case .pointer(.local(isMutable: false), _)? = checkedType {
            return emitConvertPointer(src: dst, pointeeIR: ptIR, kind: .local(isMutable: false))
        }
        return (dst, fieldInfo.layout.irType)
    }

    private func lowerNamedCall(name: String, args: [LoweredCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        switch lookupBinding(name) {
        case .nestedFunc(let nested):
            let fn = lowerer.module.functions[nested.funcID]
            return try emitIndirectCall(
                calleeReg: nested.reg,
                args: args,
                paramTypes: fn.params.map { $0.type.toLilaType() },
                returnType: fn.returnType.toLilaType(),
                returnIRTypeOverride: fn.returnIRType,
                recordIfTemp: recordIfTemp
            )
        case .variable(let v):
            let calleeReg = emitLoadVar(v)
            let (paramTypes, retLilaType) = Self.extractCallableSignature(from: v.lilaType)
            return try emitIndirectCall(
                calleeReg: calleeReg,
                args: args,
                paramTypes: paramTypes,
                returnType: retLilaType,
                recordIfTemp: recordIfTemp
            )
        case nil:
            break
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
            let (argRegs, argGuardBase) = try lowerCallArgs(
                args,
                paramTypes: fn.params.map { $0.type.toLilaType() },
                passModes: fn.params.map(\.passMode)
            )
            let dst = allocReg(type: fn.returnIRType)
            emit(.callDirect(dst: dst, funcID: fid, args: argRegs))
            popPartialTemps(downTo: argGuardBase)
            recordResultTempIfNeeded(dst, irType: fn.returnIRType, recordIfTemp: recordIfTemp)
            return (dst, fn.returnIRType)
        }

        if let gid = lowerer.module.globalIDByName[name] {
            let g = lowerer.module.globals[gid]
            let calleeReg = allocReg(type: g.irType)
            emit(.loadGlobal(dst: calleeReg, globalID: gid))
            let (paramTypes, retLilaType) = Self.extractCallableSignature(from: g.type.toLilaType())
            return try emitIndirectCall(
                calleeReg: calleeReg,
                args: args,
                paramTypes: paramTypes,
                returnType: retLilaType,
                recordIfTemp: recordIfTemp
            )
        }

        throw LilaIRLowererError.unsupportedConstruct("undefined callable '\(name)'")
    }

    private func lowerCallValue(calleeExpr: LoweredExpr, args: [LoweredCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let (calleeReg, calleeType) = try lowerExpr(calleeExpr)
        recordTempIfRvalue(calleeReg, expr: calleeExpr, irType: calleeType)
        if let sig = callableSignature(from: calleeType) {
            let paramTypes = sig.params.map { inferLilaType(from: $0) }
            let retLila = inferLilaType(from: sig.returnType)
            return try emitIndirectCall(
                calleeReg: calleeReg,
                args: args,
                paramTypes: paramTypes,
                returnType: retLila,
                returnIRTypeOverride: sig.returnType,
                recordIfTemp: recordIfTemp
            )
        }
        if let sig = inferFunctionSignature(of: calleeExpr) {
            return try emitIndirectCall(
                calleeReg: calleeReg,
                args: args,
                paramTypes: sig.params,
                returnType: sig.ret,
                recordIfTemp: recordIfTemp
            )
        }
        throw LilaIRLowererError.unsupportedConstruct(
            "indirect call target has non-callable IR type \(calleeType.displayName)"
        )
    }

    private func callableSignature(from irType: IRType) -> IRFunctionSignature? {
        switch irType {
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig):
            return sig
        case .pointer(_, let inner), .ref(let inner), .captureCell(let inner):
            return callableSignature(from: inner)
        default:
            return nil
        }
    }

    private func lowerMethodCall(targetExpr: LoweredExpr, methodName: String, args: [LoweredCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)

        // Comptime reflection descriptor methods
        if case .reflectDescriptor = rawTargetType {
            return try lowerReflectDescriptorMethodCall(target: rawTargetReg, method: methodName, args: args)
        }

        let (targetReg, targetType) = emitAutoDerefAll(reg: rawTargetReg, irType: rawTargetType)

        if case .unionType(let uid) = targetType {
            return try lowerUnionMethodCall(
                unionID: uid,
                targetExpr: targetExpr,
                rawTargetReg: rawTargetReg,
                rawTargetType: rawTargetType,
                targetReg: targetReg,
                methodName: methodName,
                args: args,
                recordIfTemp: recordIfTemp
            )
        }

        let oid: IRTypeID
        if case .objectType(let id) = targetType {
            oid = id
        } else if case .syncObjectType(let id) = targetType {
            oid = id
        } else if case .reflectDescriptor = targetType {
            return try lowerReflectDescriptorMethodCall(target: targetReg, method: methodName, args: args)
        } else {
            throw LilaIRLowererError.unsupportedConstruct("method '\(methodName)' called on non-object \(targetType.displayName)")
        }

        return try lowerObjectMethodCall(
            oid: oid,
            targetExpr: targetExpr,
            rawTargetReg: rawTargetReg,
            rawTargetType: rawTargetType,
            targetReg: targetReg,
            methodName: methodName,
            args: args,
            recordIfTemp: recordIfTemp
        )
    }

    private func lowerReflectDescriptorMethodCall(
        target: IRReg,
        method: String,
        args: [LoweredCallArg]
    ) throws -> (reg: IRReg, irType: IRType) {
        let (argRegs, argGuardBase) = try lowerCallArgs(args, paramTypes: nil)
        guard let descriptor = ReflectDescriptorMethodTable.descriptor(named: method) else {
            throw LilaIRLowererError.unsupportedConstruct("unknown reflection descriptor method '\(method)'")
        }
        let resType = try descriptor.returnShape.irType(in: lowerer.module)
        let dst = allocReg(type: resType)
        emit(.reflectMethod(dst: dst, target: target, method: method, methodID: nil, args: argRegs))
        popPartialTemps(downTo: argGuardBase)
        return (dst, resType)
    }

    private func lowerUnionMethodCall(
        unionID uid: IRTypeID,
        targetExpr: LoweredExpr,
        rawTargetReg: IRReg,
        rawTargetType: IRType,
        targetReg: IRReg,
        methodName: String,
        args: [LoweredCallArg],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let uLayout = lowerer.module.unions[uid]
        if let methodEntry = uLayout.methodEntry(named: methodName) {
            let recvGuardBase = activePartialTemps.count
            if methodEntry.isConsuming {
                if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                    pushPartialTemp(rawTargetReg, needsDrop: true)
                }
            } else {
                recordTempIfRvalue(rawTargetReg, expr: targetExpr, irType: rawTargetType)
            }
            let (argRegs, argGuardBase) = try lowerCallArgs(
                args,
                paramTypes: methodEntry.params.map { $0.type.toLilaType() },
                passModes: methodEntry.params.map(\.passMode)
            )
            let receiverArgReg: IRReg
            if methodEntry.isConsuming {
                receiverArgReg = targetReg
            } else if methodEntry.isMutating {
                receiverArgReg = try resolveMutableRef(targetExpr)
            } else {
                receiverArgReg = targetReg
            }
            let retIR = methodEntry.returnIRType
            let dst = allocReg(type: retIR)
            emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
            popPartialTemps(downTo: methodEntry.isConsuming ? recvGuardBase : argGuardBase)
            recordResultTempIfNeeded(dst, irType: retIR, recordIfTemp: recordIfTemp)
            return (dst, retIR)
        }
        throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on union '\(uLayout.name)'")
    }

    private func lowerObjectMethodCall(
        oid: IRTypeID,
        targetExpr: LoweredExpr,
        rawTargetReg: IRReg,
        rawTargetType: IRType,
        targetReg: IRReg,
        methodName: String,
        args: [LoweredCallArg],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let objLayout = lowerer.module.objects[oid]
        guard let methodEntry = objLayout.methodEntry(named: methodName) else {
            throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on '\(objLayout.name)'")
        }

        let recvGuardBase = activePartialTemps.count
        if methodEntry.isConsuming {
            if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                pushPartialTemp(rawTargetReg, needsDrop: true)
            }
        } else {
            recordTempIfRvalue(rawTargetReg, expr: targetExpr, irType: rawTargetType)
        }

        let receiverArgReg: IRReg
        if objLayout.isSynchronized {
            receiverArgReg = targetReg
        } else if methodEntry.isConsuming {
            receiverArgReg = targetReg
        } else if methodEntry.isMutating {
            receiverArgReg = try resolveMutableRef(targetExpr)
        } else {
            receiverArgReg = targetReg
        }

        let (argRegs, argGuardBase) = try lowerCallArgs(
            args,
            paramTypes: methodEntry.params.map { $0.type.toLilaType() },
            passModes: methodEntry.params.map(\.passMode)
        )
        let retIR = methodEntry.returnIRType
        let dst = allocReg(type: retIR)

        if objLayout.isSynchronized {
            if case .selfRef = targetExpr.kind {
                // A direct self-call is already under the enclosing method's monitor lock.
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
            } else {
                emitSynchronizedCall(dst: dst, syncObj: receiverArgReg, funcID: methodEntry.funcID, extraArgs: argRegs)
            }
        } else {
            emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
        }
        popPartialTemps(downTo: methodEntry.isConsuming ? recvGuardBase : argGuardBase)
        recordResultTempIfNeeded(dst, irType: retIR, recordIfTemp: recordIfTemp)
        return (dst, retIR)
    }

    private func lowerNumericTypeConstant(
        typeArgs: [LilaType],
        args: [LoweredExpr]
    ) throws -> (reg: IRReg, irType: IRType) {
        guard let rawType = typeArgs.first,
              args.count == 1,
              case .string(let member) = args[0].kind else {
            throw LilaIRLowererError.unsupportedConstruct("malformed numeric type constant")
        }
        let irType = try lowerer.module.lowerType(rawType)
        func signedValue(_ min: Int64, _ max: Int64) -> Int64? { member == "min" ? min : (member == "max" ? max : nil) }
        switch irType {
        case .int8:
            if member == "zero" { return (emitConst(.int8(0), type: .int8), .int8) }
            if member == "one" { return (emitConst(.int8(1), type: .int8), .int8) }
            if member == "bitWidth" { return (emitConst(.int64(8), type: .int64), .int64) }
            if let v = signedValue(Int64(Int8.min), Int64(Int8.max)) { return (emitConst(.int8(Int8(v)), type: .int8), .int8) }
        case .int16:
            if member == "zero" { return (emitConst(.int16(0), type: .int16), .int16) }
            if member == "one" { return (emitConst(.int16(1), type: .int16), .int16) }
            if member == "bitWidth" { return (emitConst(.int64(16), type: .int64), .int64) }
            if let v = signedValue(Int64(Int16.min), Int64(Int16.max)) { return (emitConst(.int16(Int16(v)), type: .int16), .int16) }
        case .int32:
            if member == "zero" { return (emitConst(.int32(0), type: .int32), .int32) }
            if member == "one" { return (emitConst(.int32(1), type: .int32), .int32) }
            if member == "bitWidth" { return (emitConst(.int64(32), type: .int64), .int64) }
            if let v = signedValue(Int64(Int32.min), Int64(Int32.max)) { return (emitConst(.int32(Int32(v)), type: .int32), .int32) }
        case .int64:
            if member == "zero" { return (emitConst(.int64(0), type: .int64), .int64) }
            if member == "one" { return (emitConst(.int64(1), type: .int64), .int64) }
            if member == "min" { return (emitConst(.int64(Int64.min), type: .int64), .int64) }
            if member == "max" { return (emitConst(.int64(Int64.max), type: .int64), .int64) }
            if member == "bitWidth" { return (emitConst(.int64(64), type: .int64), .int64) }
        case .uint8:
            if member == "zero" || member == "min" { return (emitConst(.uint8(0), type: .uint8), .uint8) }
            if member == "one" { return (emitConst(.uint8(1), type: .uint8), .uint8) }
            if member == "max" { return (emitConst(.uint8(UInt8.max), type: .uint8), .uint8) }
            if member == "bitWidth" { return (emitConst(.int64(8), type: .int64), .int64) }
        case .uint16:
            if member == "zero" || member == "min" { return (emitConst(.uint16(0), type: .uint16), .uint16) }
            if member == "one" { return (emitConst(.uint16(1), type: .uint16), .uint16) }
            if member == "max" { return (emitConst(.uint16(UInt16.max), type: .uint16), .uint16) }
            if member == "bitWidth" { return (emitConst(.int64(16), type: .int64), .int64) }
        case .uint32:
            if member == "zero" || member == "min" { return (emitConst(.uint32(0), type: .uint32), .uint32) }
            if member == "one" { return (emitConst(.uint32(1), type: .uint32), .uint32) }
            if member == "max" { return (emitConst(.uint32(UInt32.max), type: .uint32), .uint32) }
            if member == "bitWidth" { return (emitConst(.int64(32), type: .int64), .int64) }
        case .uint64:
            if member == "zero" || member == "min" { return (emitConst(.uint64(0), type: .uint64), .uint64) }
            if member == "one" { return (emitConst(.uint64(1), type: .uint64), .uint64) }
            if member == "max" { return (emitConst(.uint64(UInt64.max), type: .uint64), .uint64) }
            if member == "bitWidth" { return (emitConst(.int64(64), type: .int64), .int64) }
        case .float32:
            switch member {
            case "zero": return (emitConst(.float32(0), type: .float32), .float32)
            case "one": return (emitConst(.float32(1), type: .float32), .float32)
            case "min": return (emitConst(.float32(-Float32.greatestFiniteMagnitude), type: .float32), .float32)
            case "max": return (emitConst(.float32(Float32.greatestFiniteMagnitude), type: .float32), .float32)
            case "infinity": return (emitConst(.float32(.infinity), type: .float32), .float32)
            case "nan": return (emitConst(.float32(.nan), type: .float32), .float32)
            case "bitWidth": return (emitConst(.int64(32), type: .int64), .int64)
            default: break
            }
        case .float64:
            switch member {
            case "zero": return (emitConst(.float64(0), type: .float64), .float64)
            case "one": return (emitConst(.float64(1), type: .float64), .float64)
            case "min": return (emitConst(.float64(-Double.greatestFiniteMagnitude), type: .float64), .float64)
            case "max": return (emitConst(.float64(Double.greatestFiniteMagnitude), type: .float64), .float64)
            case "infinity": return (emitConst(.float64(.infinity), type: .float64), .float64)
            case "nan": return (emitConst(.float64(.nan), type: .float64), .float64)
            case "bitWidth": return (emitConst(.int64(64), type: .int64), .int64)
            default: break
            }
        default:
            break
        }
        throw LilaIRLowererError.unsupportedConstruct("unsupported numeric type constant '\(member)' for \(rawType.descriptionName)")
    }

    private func lowerIntrinsicCall(
        name: String,
        typeArgs: [LilaType],
        args: [LoweredExpr],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        if name == "__lilaNumericConstant" {
            return try lowerNumericTypeConstant(typeArgs: typeArgs, args: args)
        }
        guard let op = IRIntrinsic(rawValue: name) else {
            throw LilaIRLowererError.unsupportedConstruct("unknown intrinsic '\(name)'")
        }
        if op == .debugNoOp {
            return (emitConst(.void, type: .void), .void)
        }
        let descriptor = op.descriptor
        let savedPartial = activePartialTemps.count
        var argRegs: [IRReg] = []
        var argTypes: [IRType] = []
        argRegs.reserveCapacity(args.count)
        argTypes.reserveCapacity(args.count)

        var materializedTempBuffer = false
        for (idx, arg) in args.enumerated() {
            if idx == 0, let bufferMode = descriptor.bufferArgumentMode {
                let (reg, irType, materialized) = try lowerBufferIntrinsicFirstArgument(arg, mode: bufferMode)
                materializedTempBuffer = materialized
                argRegs.append(reg)
                argTypes.append(irType)
            } else {
                let (reg, irType) = try lowerExpr(arg)
                argRegs.append(reg)
                argTypes.append(irType)
                let isSinglePtr: Bool
                if case .pointer(.single, _) = irType {
                    isSinglePtr = true
                } else {
                    isSinglePtr = false
                }
                let isTakenMove: Bool
                if case .take = arg.kind {
                    isTakenMove = true
                } else {
                    isTakenMove = false
                }
                if op == .pipeCallSinkGuarded, idx == 2, !isSinglePtr, !isTakenMove {
                    recordTempIfRvalue(reg, expr: arg, irType: irType)
                } else {
                    pushPartialTempIfRvalue(reg, expr: arg, irType: irType)
                }
            }
        }
        popPartialTemps(downTo: savedPartial)

        let resType = try intrinsicResultType(for: op, typeArgs: typeArgs, argTypes: argTypes)
        let dst = allocReg(type: resType)
        let descriptorTypeArgs = typeArgs.map(IRTypeDescriptor.init)
        emit(.intrinsic(dst: dst, op: op, typeArgs: descriptorTypeArgs, args: argRegs))
        if materializedTempBuffer,
           case .pointer = resType {
            tempBufferBackedRegs.insert(dst)
        }
        if recordIfTemp && needsDropForIRType(resType) {
            recordTemp(dst, needsDrop: true)
        }
        return (dst, resType)
    }

    /// Lowers the first argument of buffer-view/mutation intrinsics to a pointer/ref.
    /// Non-addressable buffer rvalues are materialized in an owned temporary local so the
    /// intrinsic never sees a bare buffer value where the VM requires an indirection.
    private func lowerBufferIntrinsicFirstArgument(
        _ expr: LoweredExpr,
        mode: IntrinsicBufferArgumentMode
    ) throws -> (reg: IRReg, irType: IRType, materializedTemp: Bool) {
        if isPointerTypedExpr(expr) {
            let (reg, irType) = try lowerExpr(expr)
            guard case .pointer = irType else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "intrinsic buffer argument expected a pointer, found \(irType.displayName)"
                )
            }
            return (reg, irType, false)
        }
        if Self.isAddressableExpr(expr) {
            let (refReg, targetIR, _) = try resolveMutableRefTyped(expr)
            let wrapped = wrapBufferIntrinsicRef(refReg: refReg, mode: mode, bufferType: targetIR)
            return (wrapped.reg, wrapped.irType, false)
        }
        let (rawReg, rawType) = try lowerExpr(expr)
        if case .pointer = rawType {
            return (rawReg, rawType, false)
        }
        guard case .buffer(let elementIR) = rawType else {
            throw LilaIRLowererError.unsupportedConstruct(
                "intrinsic buffer argument must be __Buffer or local pointer, found \(rawType.displayName)"
            )
        }
        let needsDrop = needsDropForIRType(rawType)
        let tempReg = allocReg(name: "__buf_tmp", type: rawType, needsDrop: needsDrop)
        emit(.copy(dst: tempReg, src: rawReg))
        recordTemp(tempReg, needsDrop: needsDrop)
        let refReg = allocReg(type: .ref(.buffer(elementIR)))
        emit(.refLocal(dst: refReg, target: tempReg))
        let wrapped = wrapBufferIntrinsicRef(refReg: refReg, mode: mode, bufferType: .buffer(elementIR))
        return (wrapped.reg, wrapped.irType, true)
    }

    private func wrapBufferIntrinsicRef(
        refReg: IRReg,
        mode: IntrinsicBufferArgumentMode,
        bufferType: IRType
    ) -> (reg: IRReg, irType: IRType) {
        switch mode {
        case .comptimeSafeMutRef:
            return (refReg, .ref(bufferType))
        case .localPointer(let isMutable):
            let pointerKind: LilaPointerKind = .local(isMutable: isMutable)
            return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: bufferType, kind: pointerKind)
        }
    }

    private func intrinsicResultType(
        for op: IRIntrinsic,
        typeArgs: [LilaType],
        argTypes: [IRType]
    ) throws -> IRType {
        var firstArgIsPointer = false
        if let firstType = argTypes.first, case .pointer = firstType {
            firstArgIsPointer = true
        }
        let resultLilaType = try op.resultLilaType(
            typeArgs: typeArgs,
            firstArgIsPointer: firstArgIsPointer
        )
        return try lowerer.module.lowerType(resultLilaType)
    }

    private func lowerCreateInvocation(
        fnName: String,
        argExprs: [LoweredExpr],
        movedVars: [LilaMovedArgInfo],
        defaultArgIndices: [Int],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let fid: IRFuncID
        let captureRegs: [IRReg]
        let paramTypes: [LilaType]
        switch lookupBinding(fnName) {
        case .nestedFunc(let nested):
            fid = nested.funcID
            captureRegs = nested.captureRegs
            paramTypes = lowerer.module.functions[fid].params.map { $0.type.toLilaType() }
        case .variable(let v):
            let baseType = v.lilaType.pointeeType ?? v.lilaType
            if baseType.functionSignature != nil {
                throw LilaIRLowererError.unsupportedConstruct(
                    "invocation target '\(fnName)' is a captured function value; only directly declared nested or top-level functions are supported"
                )
            }
            throw LilaIRLowererError.unsupportedConstruct("invocation target '\(fnName)' is a variable, not a function")
        case nil:
            if let found = lowerer.module.funcIDByName[fnName] {
                fid = found
                captureRegs = []
                paramTypes = lowerer.module.functions[fid].params.map { $0.type.toLilaType() }
            } else {
                throw LilaIRLowererError.unsupportedConstruct("unknown invocation target '\(fnName)'")
            }
        }

        let movedIndices = Set(movedVars.map(\.index))
        let defaultSet = Set(defaultArgIndices)
        let savedPartial = activePartialTemps.count
        var orderedRegs: [IRReg?] = Array(repeating: nil, count: argExprs.count)

        func lowerOneInvocationArg(_ idx: Int) throws -> IRReg {
            let argExpr = argExprs[idx]
            // A captured `mut` argument must alias the original addressable place,
            // not box a copy of its current value; otherwise deferred execution
            // mutates a temporary and the caller never observes the write.
            if idx < paramTypes.count,
               case .pointer(.local(isMutable: true), _) = paramTypes[idx],
               !isPointerTypedExpr(argExpr),
               Self.isAddressableExpr(argExpr) {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(argExpr)
                return emitMakeLocalPtrFromRef(
                    refReg: refReg,
                    pointeeIR: targetIR,
                    kind: .local(isMutable: true)
                ).0
            }
            let (valReg, valType) = try lowerExpr(argExpr)
            let finalReg: IRReg
            if idx < paramTypes.count, case .pointer(let paramKind, _) = paramTypes[idx], !paramKind.isSync {
                if case .pointer = valType {
                    (finalReg, _) = emitConvertPointer(src: valReg, pointeeIR: Self.pointeeIRType(of: valType), kind: paramKind)
                } else {
                    let irKind = IRPointerKind(paramKind)
                    let ptrType: IRType = .pointer(irKind, valType)
                    let boxReg = allocReg(type: ptrType)
                    emit(.allocPointer(dst: boxReg, kind: irKind, src: valReg))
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
            return finalReg
        }

        // Evaluate explicit arguments left-to-right first, then omitted defaults left-to-right (A1).
        for idx in 0..<argExprs.count where !defaultSet.contains(idx) {
            orderedRegs[idx] = try lowerOneInvocationArg(idx)
        }
        if !defaultArgIndices.isEmpty {
            let savedDefault = isLoweringDefaultArg
            isLoweringDefaultArg = true
            defer { isLoweringDefaultArg = savedDefault }
            for idx in defaultArgIndices.sorted() where idx >= 0 && idx < argExprs.count {
                orderedRegs[idx] = try lowerOneInvocationArg(idx)
            }
        }
        var preparedRegs: [IRReg] = []
        preparedRegs.reserveCapacity(argExprs.count)
        for idx in 0..<argExprs.count {
            guard let reg = orderedRegs[idx] else {
                throw LilaIRLowererError.unsupportedConstruct("missing lowered invocation argument slot \(idx)")
            }
            preparedRegs.append(reg)
        }
        popPartialTemps(downTo: savedPartial)

        // Mark moved variables only after all argument expressions have lowered cleanly so a `try`
        // unwind in a later argument does not falsely mark an earlier variable moved before cleanup.
        for moved in movedVars {
            switch lookupBinding(moved.varName) {
            case .variable(let v):
                if let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: moved.varName))
                    emit(.markMoved(flag: flag))
                }
            case .nestedFunc:
                throw LilaIRLowererError.unsupportedConstruct("cannot move nested function '\(moved.varName)' with 'take'")
            case nil:
                if let gid = lowerer.module.globalIDByName[moved.varName] {
                    emit(.markGlobalMoved(globalID: gid, name: moved.varName))
                }
            }
        }

        let targetSignature = lowerer.module.functions[fid].signature
        let erasedInvSig = IRFunctionSignature(
            params: [],
            returnType: targetSignature.returnType,
            effects: targetSignature.effects,
            captures: []
        )
        let invPtrType: IRType = .pointer(.single(isMutable: false), .invocation(erasedInvSig))
        let dst = allocReg(type: invPtrType)
        emit(.createInvocation(dst: dst, funcID: fid, captures: captureRegs, args: preparedRegs))
        if recordIfTemp { recordTemp(dst, needsDrop: true) }
        return (dst, invPtrType)
    }

    private func lowerLoweredClosure(
        name: String,
        annotations: LilaAnnotations,
        captures: [LoweredClosureCapture],
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt],
        asErasedClosure: Bool = false,
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let hoistedName = "\(lowerer.module.functions[funcID].name).\(name)"
        let captureSignatures = try captures.enumerated().map { idx, cap in
            IRCaptureSignature(
                index: idx,
                name: cap.name,
                type: try lowerer.module.lowerType(cap.type),
                isOwnedMove: cap.isOwnedMove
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
            captureCount: captures.count,
            captures: captureSignatures,
            isComptimeOnly: false
        )

        var capCellRegs: [IRReg] = []
        var capDescriptors: [CaptureDescriptor] = []
        capCellRegs.reserveCapacity(captures.count)
        capDescriptors.reserveCapacity(captures.count)
        for cap in captures {
            let (capValReg, _) = try lowerExpr(cap.initExpr, recordIfTemp: false)
            let capIR = try lowerer.module.lowerType(cap.type)
            let cellReg = allocReg(name: "cap_\(cap.name)_cell", type: .captureCell(capIR))
            emit(.allocCell(dst: cellReg, initial: capValReg))
            capCellRegs.append(cellReg)
            capDescriptors.append(CaptureDescriptor(
                key: CaptureKey(
                    scopeNamespace: hoistedID,
                    scopeID: 0,
                    scopeDepth: 0,
                    name: cap.name
                ),
                lilaType: cap.type
            ))
        }

        let fnSig = lowerer.module.functions[hoistedID].signature
        let erasedSig = IRFunctionSignature(
            params: fnSig.params,
            paramIsTake: fnSig.paramIsTake,
            returnType: fnSig.returnType,
            effects: fnSig.effects,
            captures: []
        )
        let closureType: IRType = (asErasedClosure || !captures.isEmpty)
            ? .erasedClosure(erasedSig)
            : .function(erasedSig)
        let closureReg = allocReg(name: name, type: closureType)
        emit(.makeClosure(dst: closureReg, funcID: hoistedID, captures: capCellRegs))

        let nestedLowerer = FunctionLowerer(
            lowerer: lowerer,
            funcID: hoistedID,
            params: params,
            returnType: returnType,
            selfContext: nil,
            captures: capDescriptors,
            comptimeInvParams: [:],
            selfClosureName: nil
        )
        try nestedLowerer.lowerFunctionBody(body)

        if recordIfTemp && needsDropForIRType(closureType) {
            recordTemp(closureReg, needsDrop: true)
        }
        return (closureReg, closureType)
    }

    private func lowerTryExpr(
        inner: LoweredExpr,
        targetResultType: String?,
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let (innerReg, innerType) = try lowerExpr(inner)
        guard case .unionType(let innerUnionID) = innerType else {
            throw LilaIRLowererError.unsupportedConstruct(
                "'try' operand must be a Result union, found \(innerType.displayName)"
            )
        }
        let innerLayout = lowerer.module.unions[innerUnionID]
        guard let okIdx = innerLayout.variantIndex(named: "Ok") else {
            throw LilaIRLowererError.unsupportedConstruct(
                "'try' operand union '\(innerLayout.name)' is missing 'Ok' variant"
            )
        }
        guard innerLayout.variantIndex(named: "Err") != nil else {
            throw LilaIRLowererError.unsupportedConstruct(
                "'try' operand union '\(innerLayout.name)' is missing 'Err' variant"
            )
        }
        let okVariant = innerLayout.variants[okIdx]
        guard okVariant.fields.count <= 1 else {
            throw LilaIRLowererError.unsupportedConstruct(
                "'try' operand union '\(innerLayout.name)'.Ok has \(okVariant.fields.count) fields"
            )
        }
        let okHasField = !okVariant.fields.isEmpty
        let okFieldType: IRType = okVariant.fields.first?.irType ?? .void

        let targetUnionID: IRTypeID
        if let targetResultType {
            guard let resolved = lowerer.module.unionIDByName[targetResultType] else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "unknown target Result union '\(targetResultType)' in 'try'"
                )
            }
            targetUnionID = resolved
        } else {
            targetUnionID = innerUnionID
        }
        let targetLayout = lowerer.module.unions[targetUnionID]
        guard let targetErrIdx = targetLayout.variantIndex(named: "Err") else {
            throw LilaIRLowererError.unsupportedConstruct(
                "target Result union '\(targetLayout.name)' is missing 'Err' variant"
            )
        }
        let targetErrVariant = targetLayout.variants[targetErrIdx]
        guard targetErrVariant.fields.count == 1 else {
            throw LilaIRLowererError.unsupportedConstruct(
                "target Result union '\(targetLayout.name)'.Err has \(targetErrVariant.fields.count) fields"
            )
        }

        let tagReg = allocReg(type: .int64)
        emit(.getUnionTag(dst: tagReg, target: innerReg))

        let okBlock = newBlock(label: "try_ok")
        let errBlock = newBlock(label: "try_err")
        let contBlock = newBlock(label: "try_cont")

        terminate(.switchTag(tag: tagReg, cases: [IRSwitchCase(variantIndex: okIdx, block: okBlock)], defaultBlock: errBlock))

        // Err path: construct target Err union, clean up partial temps, stmt temps, scopes, monitors, and return
        switchToBlock(errBlock)
        let payloadReg = allocReg(type: targetErrVariant.fields[0].irType)
        emit(.getUnionField(dst: payloadReg, target: innerReg, fieldIndex: 0))
        let errOutReg = allocReg(type: .unionType(targetUnionID))
        emit(.constructUnion(dst: errOutReg, typeID: targetUnionID, variantIndex: targetErrIdx, fields: [payloadReg]))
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
        if recordIfTemp && okHasField && needsDropForIRType(okFieldType) {
            recordTemp(okDst, needsDrop: true)
        }
        return (okDst, okFieldType)
    }

    private func lowerReflectCall(method: String, targetType: LilaType?, args: [LoweredExpr]) throws -> (reg: IRReg, irType: IRType) {
        var argRegs: [IRReg] = []
        argRegs.reserveCapacity(args.count)
        for a in args {
            let (r, _) = try lowerExpr(a)
            argRegs.append(r)
        }
        let resType = try reflectCallResultType(method: method)
        let dst = allocReg(type: resType)
        let targetDescriptor = targetType.map(IRTypeDescriptor.init)
        emit(.reflect(dst: dst, method: method, targetType: targetDescriptor, args: argRegs))
        return (dst, resType)
    }

    private func reflectCallResultType(method: String) throws -> IRType {
        guard let descriptor = ReflectMethodTable.descriptor(named: method) else {
            throw LilaIRLowererError.unsupportedConstruct("unknown reflect method '\(method)'")
        }
        return try descriptor.returnShape.irType(in: lowerer.module)
    }

    // MARK: - Call Arguments & Object Instantiation Helpers

    func lowerArgValue(
        _ arg: LoweredCallArg,
        paramType: LilaType?,
        passMode: IRParamPassMode? = nil,
        pushPartial: Bool
    ) throws -> IRReg {
        if let paramType, case .pointer(let paramKind, let paramPt) = paramType, !paramKind.isSync {
            return try lowerPointerTypedArg(
                arg,
                paramKind: paramKind,
                paramPt: paramPt,
                passMode: passMode,
                pushPartial: pushPartial
            )
        }
        let (rawValReg, rawValType) = try lowerExpr(arg.expr, recordIfTemp: false)
        let valReg: IRReg
        let valType: IRType
        if let paramType, !paramType.isPointer,
           case .pointer(.local(isMutable: false), let innerIR) = rawValType {
            // `Callable*(view P)` compatibility: dereference read-only view for by-value/auto-borrowed `P`
            // without registering a drop so `!Copyable` borrowed values are never double-dropped.
            let derefReg = allocReg(type: innerIR)
            emit(.derefPointer(dst: derefReg, ptr: rawValReg))
            return derefReg
        } else {
            valReg = rawValReg
            valType = rawValType
        }
        let paramOwnsValue: Bool = {
            if let passMode {
                let isPointerParam = paramType?.isPointer ?? false
                return passMode == .ownedTransfer
                    && !isPointerParam
                    && needsDropForIRType(valType)
            }
            return paramType.map { paramConsumesFreshValue($0) } ?? false
        }()
        if paramOwnsValue && !Self.isAddressableExpr(arg.expr) {
            // A fresh non-copyable value passed to an owned-transfer value parameter
            // moves into the callee; the caller must not schedule temporary cleanup on
            // the normal path, but keep a partial drop guard so a later argument trap
            // still cleans the not-yet-transferred value up.
            if pushPartial && needsDropForIRType(valType) {
                pushOwnedTransferPartialTemp(valReg, needsDrop: true)
            }
            return valReg
        }
        if paramOwnsValue,
           case .variable(let varName) = arg.expr.kind,
           case .variable(let slot) = lookupBinding(varName) {
            if let flag = slot.moveFlagReg {
                emit(.checkNotMoved(flag: flag, name: varName))
                emit(.markMoved(flag: flag))
            } else if slot.hasDropGuard && !slot.guardPopped {
                popTopGuardForAlwaysMovedSlot(name: varName)
            }
        }
        recordArgTempOrPush(
            valReg,
            needsDrop: !Self.isAddressableExpr(arg.expr) && needsDropForIRType(valType),
            pushPartial: pushPartial
        )
        return valReg
    }

    private func paramConsumesFreshValue(_ paramType: LilaType) -> Bool {
        guard !paramType.isPointer else { return false }
        guard lowerer.module.paramPassMode(for: paramType) == .ownedTransfer else { return false }
        return lowerer.module.typeNeedsDrop(paramType)
    }

    private func recordArgTempOrPush(_ reg: IRReg, needsDrop: Bool, pushPartial: Bool) {
        guard needsDrop else { return }
        if pushPartial {
            pushPartialTemp(reg, needsDrop: true)
            callArgTempCollector?.append(reg)
        } else {
            recordTemp(reg, needsDrop: true)
        }
    }

    private func forwardExistingPointerArg(
        _ arg: LoweredCallArg,
        rawReg: IRReg,
        rawType: IRType,
        paramKind: LilaPointerKind,
        paramPt: LilaType,
        ownsByCallee: Bool = false,
        pushPartial: Bool
    ) -> IRReg {
        let (valReg, valType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: paramPt.isPointer)
        let (convReg, _) = emitConvertPointer(src: valReg, pointeeIR: Self.pointeeIRType(of: valType), kind: paramKind)
        if paramKind.isLocal && !Self.isAddressableExpr(arg.expr) {
            recordArgTempOrPush(valReg, needsDrop: needsDropForIRType(valType), pushPartial: pushPartial)
        } else if !Self.isAddressableExpr(arg.expr) {
            if ownsByCallee {
                // Fresh single-pointer rvalue transferred into a `take` parameter:
                // the callee owns and drops it; keep only a pre-call trap guard.
                pushOwnedTransferPartialTemp(convReg, needsDrop: paramKind.isSingle)
            } else {
                recordArgTempOrPush(convReg, needsDrop: paramKind.isSingle, pushPartial: pushPartial)
            }
        }
        return convReg
    }

    private func lowerPointerTypedArg(
        _ arg: LoweredCallArg,
        paramKind: LilaPointerKind,
        paramPt: LilaType,
        passMode: IRParamPassMode?,
        pushPartial: Bool
    ) throws -> IRReg {
        let ownsByCallee = (passMode == .ownedTransfer) && paramKind.isSingle
        if paramKind.isLocal && paramPt.isPointer && arg.marker != .take {
            if Self.isAddressableExpr(arg.expr) {
                if case .pointer(_, let inner) = exprLilaType(arg.expr), inner.isPointer {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    return emitConvertPointer(src: rawReg, pointeeIR: Self.pointeeIRType(of: rawType), kind: paramKind).0
                }
                let (refReg, targetIR, _) = try resolveMutableRefTyped(arg.expr, allowShallowPointerDeref: false)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: paramKind).0
            }
            let (rawReg, rawType) = try lowerExpr(arg.expr)
            if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                return emitConvertPointer(src: rawReg, pointeeIR: innerIR, kind: paramKind).0
            }
            recordArgTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType), pushPartial: pushPartial)
            return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: paramKind).0
        } else if arg.marker == .mut {
            // Direct in-place mutable reference!
            if isPointerTypedExpr(arg.expr) {
                let (rawReg, rawType) = try lowerExpr(arg.expr)
                let (valReg, valType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: paramPt.isPointer)
                let (convReg, _) = emitConvertPointer(src: valReg, pointeeIR: Self.pointeeIRType(of: valType), kind: paramKind)
                if !Self.isAddressableExpr(arg.expr) && paramKind.isSingle {
                    pushPartialTemp(convReg, needsDrop: true)
                }
                return convReg
            } else {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(arg.expr)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: paramKind).0
            }
        } else if arg.marker == .take {
            let (valReg, valType) = try lowerExpr(arg.expr)
            let finalReg: IRReg
            if case .pointer = valType {
                finalReg = emitConvertPointer(src: valReg, pointeeIR: Self.pointeeIRType(of: valType), kind: paramKind).0
            } else {
                let irKind = IRPointerKind(paramKind)
                let boxReg = allocReg(type: .pointer(irKind, valType))
                emit(.allocPointer(dst: boxReg, kind: irKind, src: valReg))
                finalReg = boxReg
            }
            pushOwnedTransferPartialTemp(finalReg, needsDrop: paramKind.isSingle)
            return finalReg
        } else {
            // Read-only / unmarked pointer parameter
            if isPointerTypedExpr(arg.expr) {
                let (rawReg, rawType) = try lowerExpr(arg.expr)
                return forwardExistingPointerArg(
                    arg, rawReg: rawReg, rawType: rawType,
                    paramKind: paramKind, paramPt: paramPt,
                    ownsByCallee: ownsByCallee,
                    pushPartial: pushPartial
                )
            } else if paramKind.isLocal && Self.isAddressableExpr(arg.expr) {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(arg.expr, allowShallowPointerDeref: false)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: paramKind).0
            } else {
                let wantsErasedPointee: Bool = {
                    if case .erasedClosure = paramPt { return true }
                    return false
                }()
                let (rawReg, rawType) = try lowerPointerPointeeExpr(wantsErasedPointee: wantsErasedPointee, inner: arg.expr)
                if case .pointer = rawType {
                    return forwardExistingPointerArg(
                        arg, rawReg: rawReg, rawType: rawType,
                        paramKind: paramKind, paramPt: paramPt,
                        ownsByCallee: ownsByCallee,
                        pushPartial: pushPartial
                    )
                }
                let irKind = IRPointerKind(paramKind)
                let boxReg = allocReg(type: .pointer(irKind, rawType))
                emit(.allocPointer(dst: boxReg, kind: irKind, src: rawReg))
                if !Self.isAddressableExpr(arg.expr) {
                    if paramKind.isSingle {
                        if ownsByCallee {
                            pushOwnedTransferPartialTemp(boxReg, needsDrop: true)
                        } else {
                            recordArgTempOrPush(boxReg, needsDrop: true, pushPartial: pushPartial)
                        }
                    } else {
                        recordArgTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType), pushPartial: pushPartial)
                    }
                }
                return boxReg
            }
        }
    }

    /// Lowers call arguments with partial-temp drop guards kept active until the
    /// caller has emitted the call instruction. The returned `guardBase` must be
    /// passed to `popPartialTemps(downTo:)` after the call emission; temporary
    /// values also remain registered in the statement temp frame for normal cleanup.
    func lowerCallArgs(
        _ args: [LoweredCallArg],
        paramTypes: [LilaType]?,
        passModes: [IRParamPassMode]? = nil
    ) throws -> (regs: [IRReg], guardBase: Int) {
        let savedPartial = activePartialTemps.count
        let savedCollector = callArgTempCollector
        let savedOwnedCollector = callArgOwnedTempCollector
        callArgTempCollector = []
        callArgOwnedTempCollector = []
        defer {
            callArgTempCollector = savedCollector
            callArgOwnedTempCollector = savedOwnedCollector
        }
        var result: [IRReg] = []
        result.reserveCapacity(args.count)
        if args.contains(where: \.isDefault) {
            var ordered: [IRReg?] = Array(repeating: nil, count: args.count)
            for (i, arg) in args.enumerated() where !arg.isDefault {
                let paramType: LilaType? = (paramTypes != nil && i < paramTypes!.count) ? paramTypes![i] : nil
                let mode: IRParamPassMode? = (passModes != nil && i < passModes!.count) ? passModes![i] : nil
                ordered[i] = try lowerArgValue(arg, paramType: paramType, passMode: mode, pushPartial: true)
            }
            let savedDefault = isLoweringDefaultArg
            isLoweringDefaultArg = true
            defer { isLoweringDefaultArg = savedDefault }
            for (i, arg) in args.enumerated() where arg.isDefault {
                let paramType: LilaType? = (paramTypes != nil && i < paramTypes!.count) ? paramTypes![i] : nil
                let mode: IRParamPassMode? = (passModes != nil && i < passModes!.count) ? passModes![i] : nil
                ordered[i] = try lowerArgValue(arg, paramType: paramType, passMode: mode, pushPartial: true)
            }
            for i in 0..<args.count {
                guard let reg = ordered[i] else {
                    throw LilaIRLowererError.unsupportedConstruct("missing lowered call argument slot \(i)")
                }
                result.append(reg)
            }
        } else {
            for (i, arg) in args.enumerated() {
                let paramType: LilaType?
                if let paramTypes, i < paramTypes.count {
                    paramType = paramTypes[i]
                } else {
                    paramType = nil
                }
                let mode: IRParamPassMode? = (passModes != nil && i < passModes!.count) ? passModes![i] : nil
                result.append(try lowerArgValue(
                    arg,
                    paramType: paramType,
                    passMode: mode,
                    pushPartial: true
                ))
            }
        }
        if let collected = callArgTempCollector {
            for reg in collected {
                recordTemp(reg, needsDrop: true)
            }
        }
        // Owned-transfer arguments are handed to the callee at the call
        // instruction. Their pre-call trap guards must be disarmed before the
        // call so a callee trap does not drop the transferred value twice.
        // Non-owned argument temp guards stay active across the call.
        if let owned = callArgOwnedTempCollector, !owned.isEmpty {
            let suffix = Array(activePartialTemps[savedPartial...])
            if !suffix.isEmpty {
                var ownedCounts: [IRReg: Int] = [:]
                for reg in owned { ownedCounts[reg, default: 0] += 1 }
                var kept: [IRReg] = []
                kept.reserveCapacity(suffix.count)
                for reg in suffix {
                    if let n = ownedCounts[reg], n > 0 {
                        ownedCounts[reg] = n - 1
                    } else {
                        kept.append(reg)
                    }
                }
                if kept.count != suffix.count {
                    emit(.popDropGuard(count: suffix.count))
                    activePartialTemps.removeLast(suffix.count)
                    for reg in kept {
                        activePartialTemps.append(reg)
                        emit(.pushDropGuard(reg: reg))
                    }
                }
            }
        }
        return (result, savedPartial)
    }

    func lowerStructConstructorArgs(_ args: [LoweredCallArg], fields: [IRStructFieldLayout]) throws -> [IRReg] {
        let ordered = try orderNamedOrPositionalArgs(
            args,
            items: fields,
            name: \.name,
            type: { $0.type.toLilaType() },
            unknownLabelError: { "unknown struct field label '\($0)'" }
        )
        return try ordered.enumerated().map { idx, r in
            guard let r else {
                throw LilaIRLowererError.unsupportedConstruct("missing struct field '\(fields[idx].name)'")
            }
            return r
        }
    }

    func lowerObjectInstantiation(oid: IRTypeID, args: [LoweredCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let obj = lowerer.module.objects[oid]
        let objIRType: IRType = obj.isSynchronized ? .syncObjectType(oid) : .objectType(oid)
        if let initFuncID = obj.initFunc {
            return try lowerObjectWithInit(oid: oid, obj: obj, objIRType: objIRType, initFuncID: initFuncID, args: args, recordIfTemp: recordIfTemp)
        } else {
            return try lowerObjectMemberwise(oid: oid, obj: obj, objIRType: objIRType, args: args, recordIfTemp: recordIfTemp)
        }
    }

    private func lowerObjectWithInit(
        oid: IRTypeID,
        obj: IRObjectLayout,
        objIRType: IRType,
        initFuncID: IRFuncID,
        args: [LoweredCallArg],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        if obj.isIsolated && obj.fields.contains(where: { $0.defaultFunc != nil }) {
            return try lowerIsolatedObjectWithInit(
                oid: oid,
                obj: obj,
                objIRType: objIRType,
                initFuncID: initFuncID,
                args: args,
                recordIfTemp: recordIfTemp
            )
        }
        let savedFieldPartial = activePartialTemps.count
        var initFieldRegs: [IRReg] = []
        initFieldRegs.reserveCapacity(obj.fields.count)
        for f in obj.fields {
            if let defFn = f.defaultFunc {
                let r = allocReg(type: f.irType)
                emit(.callDirect(dst: r, funcID: defFn, args: []))
                pushPartialTemp(r, needsDrop: needsDropForIRType(f.irType))
                initFieldRegs.append(r)
            } else {
                initFieldRegs.append(emitConst(.uninitialized, type: f.irType))
            }
        }
        let (argRegs, argGuardBase) = try lowerCallArgs(
            args,
            paramTypes: obj.initParams.map { $0.type.toLilaType() },
            passModes: obj.initParams.map(\.passMode)
        )
        let objReg = allocReg(type: objIRType)
        if obj.isSynchronized {
            emit(.constructSyncObject(dst: objReg, typeID: oid, fields: initFieldRegs))
            let dummyRet = allocReg(type: .void)
            emitSynchronizedCall(dst: dummyRet, syncObj: objReg, funcID: initFuncID, extraArgs: argRegs)
        } else {
            emit(.constructObject(dst: objReg, typeID: oid, fields: initFieldRegs))
            let selfRef = allocReg(type: .ref(objIRType))
            emit(.refLocal(dst: selfRef, target: objReg))
            let savedObjectPartial = activePartialTemps.count
            pushPartialTemp(objReg, needsDrop: obj.needsDrop)
            let dummyRet = allocReg(type: .void)
            emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
            popPartialTemps(downTo: savedObjectPartial)
        }
        popPartialTemps(downTo: argGuardBase)
        popPartialTemps(downTo: savedFieldPartial)
        if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
        return (objReg, objIRType)
    }

    private func lowerIsolatedObjectWithInit(
        oid: IRTypeID,
        obj: IRObjectLayout,
        objIRType: IRType,
        initFuncID: IRFuncID,
        args: [LoweredCallArg],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let uninitRegs = obj.fields.map { emitConst(.uninitialized, type: $0.irType) }
        let objReg = allocReg(type: objIRType)
        emit(.constructObject(dst: objReg, typeID: oid, fields: uninitRegs))
        let savedObjectPartial = activePartialTemps.count
        pushPartialTemp(objReg, needsDrop: obj.needsDrop)
        let selfRef = allocReg(type: .ref(objIRType))
        emit(.refLocal(dst: selfRef, target: objReg))
        // Default field initializers run before `init`, so keep the not-yet-constructed object
        // in a region while storing them through `selfRef`.
        emit(.pushRegion(obj: objReg))
        for (idx, f) in obj.fields.enumerated() {
            if let defFn = f.defaultFunc {
                let valReg = allocReg(type: f.irType)
                emit(.callDirect(dst: valReg, funcID: defFn, args: []))
                let fRef = allocReg(type: .ref(f.irType))
                emit(.refField(dst: fRef, baseRef: selfRef, fieldIndex: idx, autoDerefPointer: false))
                emit(.storeRef(ref: fRef, src: valReg, dropOld: false))
            }
        }
        emit(.popRegion)
        let (argRegs, argGuardBase) = try lowerCallArgs(
            args,
            paramTypes: obj.initParams.map { $0.type.toLilaType() },
            passModes: obj.initParams.map(\.passMode)
        )
        let dummyRet = allocReg(type: .void)
        emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
        popPartialTemps(downTo: argGuardBase)
        popPartialTemps(downTo: savedObjectPartial)
        if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
        return (objReg, objIRType)
    }

    private func lowerObjectMemberwise(
        oid: IRTypeID,
        obj: IRObjectLayout,
        objIRType: IRType,
        args: [LoweredCallArg],
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        // Memberwise construction: evaluate args left-to-right, then fill defaults for omitted fields.
        let savedPartial = activePartialTemps.count
        let ordered = try lowerOrderedArgsGuarded(
            args,
            items: obj.fields,
            name: \.name,
            type: { $0.type.toLilaType() },
            unknownLabelError: { "unknown object field label '\($0)'" }
        )
        let finalFields = try ordered.enumerated().map { idx, r -> IRReg in
            if let r { return r }
            if let defFn = obj.fields[idx].defaultFunc {
                let defReg = allocReg(type: obj.fields[idx].irType)
                emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                pushPartialTemp(defReg, needsDrop: needsDropForIRType(obj.fields[idx].irType))
                return defReg
            }
            throw LilaIRLowererError.unsupportedConstruct("missing field '\(obj.fields[idx].name)' in constructor for '\(obj.name)'")
        }
        popPartialTemps(downTo: savedPartial)
        let objReg = allocReg(type: objIRType)
        if obj.isSynchronized {
            emit(.constructSyncObject(dst: objReg, typeID: oid, fields: finalFields))
        } else {
            emit(.constructObject(dst: objReg, typeID: oid, fields: finalFields))
        }
        if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
        return (objReg, objIRType)
    }

    // MARK: - In-Place Mutable Reference (`Ref`) Resolution

    func resolveMutableRef(_ expr: LoweredExpr) throws -> IRReg {
        let (refReg, _, _) = try resolveMutableRefTyped(expr)
        return refReg
    }

    func resolveMemberRef(target: LoweredExpr, member: String) throws -> (refReg: IRReg, fieldIRType: IRType, fieldLilaType: LilaType?) {
        let (baseRef, baseIRType, _) = try resolveMutableRefTypedForContainer(target)
        let fieldInfo = try lookupAggregateField(
            in: baseIRType,
            member: member,
            nonAggregateError: "member ref on non-aggregate type \(baseIRType.displayName)"
        )
        let dst = allocReg(type: .ref(fieldInfo.layout.irType))
        emit(.refField(dst: dst, baseRef: baseRef, fieldIndex: fieldInfo.index, autoDerefPointer: false))
        return (dst, fieldInfo.layout.irType, fieldInfo.layout.type)
    }

    func resolveMutableRefTyped(
        _ expr: LoweredExpr,
        allowShallowPointerDeref: Bool = true
    ) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        switch expr.kind {
        case .selfRef:
            return try resolveMutableRefForSelf()

        case .variable(let name):
            return try resolveMutableRefForVariable(name, allowShallowPointerDeref: allowShallowPointerDeref)

        case .memberAccess(let inner, let member):
            // Note: outer container may be read-only if `member` itself is a mutable pointer (shallow mutability).
            // Or if outer container is a `synchronized object`, we still get a ref to it!
            let (parentRef, parentIRType, _) = try resolveMutableRefTypedForContainer(inner)
            let fieldInfo = try lookupAggregateField(
                in: parentIRType,
                member: member,
                nonAggregateError: "member ref on non-aggregate \(parentIRType.displayName)"
            )
            if allowShallowPointerDeref, case .pointer(_, let pointeeIR) = fieldInfo.layout.irType {
                let dst = allocReg(type: .ref(pointeeIR))
                emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fieldInfo.index, autoDerefPointer: true))
                return (dst, pointeeIR, fieldInfo.layout.type.pointeeType)
            }
            let dst = allocReg(type: .ref(fieldInfo.layout.irType))
            emit(.refField(dst: dst, baseRef: parentRef, fieldIndex: fieldInfo.index, autoDerefPointer: false))
            return (dst, fieldInfo.layout.irType, fieldInfo.layout.type)

        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary, .call, .methodCall,
             .callValue, .functionRef, .methodReference, .constructUnion, .intrinsicCall, .constructBuffer,
             .constructObjectDirect, .constructTuple, .comptimeExpr, .compileError,
             .reflectCall, .take, .mutBorrow, .allocPointer, .convertPointer,
             .createInvocation, .tryExpr, .loweredClosure, .optionalTake:
            if isPointerTypedExpr(expr) {
                let (rawPtrReg, rawPtrIR) = try lowerExpr(expr, recordIfTemp: true)
                let (refReg, targetIR) = try emitRefPointerToInnermostPointee(
                    ptrReg: rawPtrReg,
                    ptrIRType: rawPtrIR
                )
                return (refReg, targetIR, Self.unwrapAllPointerLilaType(exprLilaType(expr)))
            }
            throw LilaIRLowererError.unsupportedConstruct("cannot take mutable reference to non-addressable expression")
        }
    }

    private func resolveMutableRefForSelf() throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        guard let selfReg, let selfContext else {
            throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct")
        }
        switch selfContext.target {
        case .object(let oid):
            let obj = lowerer.module.objects[oid]
            let selfIRType: IRType = obj.isSynchronized ? .syncObjectType(oid) : .objectType(oid)
            if obj.isSynchronized || selfContext.mode == .readOnly || selfContext.mode == .consuming {
                let refReg = allocReg(type: .ref(selfIRType))
                emit(.refLocal(dst: refReg, target: selfReg))
                return (refReg, selfIRType, .custom(obj.name))
            }
            return (selfReg, .objectType(oid), .custom(obj.name))
        case .struct(let sid):
            let st = lowerer.module.structs[sid]
            return (selfReg, .structType(sid), .custom(st.name))
        case .union(let uid):
            let u = lowerer.module.unions[uid]
            let refReg = allocReg(type: .ref(.unionType(uid)))
            emit(.refLocal(dst: refReg, target: selfReg))
            return (refReg, .unionType(uid), .custom(u.name))
        }
    }

    private func resolveMutableRefForVariable(
        _ name: String,
        allowShallowPointerDeref: Bool
    ) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        switch lookupBindingForCurrentExpr(name) {
        case .variable(let v):
            if allowShallowPointerDeref, case .pointer = v.irType {
                let ptrValReg = emitLoadVar(v)
                let (refReg, targetIR) = try emitRefPointerToInnermostPointee(
                    ptrReg: ptrValReg,
                    ptrIRType: v.irType
                )
                return (refReg, targetIR, Self.unwrapAllPointerLilaType(v.lilaType))
            }
            if v.isCaptured {
                let refReg = allocReg(type: .ref(v.irType))
                emit(.refCell(dst: refReg, cell: v.reg))
                return (refReg, v.irType, v.lilaType)
            }
            let refReg = allocReg(type: .ref(v.irType))
            emit(.refLocal(dst: refReg, target: v.reg))
            return (refReg, v.irType, v.lilaType)
        case .nestedFunc:
            throw LilaIRLowererError.unsupportedConstruct("cannot take mutable reference to nested function '\(name)'")
        case nil:
            break
        }
        if let gid = lowerer.module.globalIDByName[name] {
            let g = lowerer.module.globals[gid]
            if allowShallowPointerDeref, case .pointer = g.irType {
                let ptrValReg = allocReg(type: g.irType)
                emit(.loadGlobal(dst: ptrValReg, globalID: gid))
                let (refReg, targetIR) = try emitRefPointerToInnermostPointee(
                    ptrReg: ptrValReg,
                    ptrIRType: g.irType
                )
                return (refReg, targetIR, Self.unwrapAllPointerLilaType(g.type.toLilaType()))
            }
            let refReg = allocReg(type: .ref(g.irType))
            emit(.refGlobal(dst: refReg, globalID: gid))
            return (refReg, g.irType, g.type.toLilaType())
        }
        throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)' in mutable ref")
    }

    func resolveMutableRefTypedForContainer(_ expr: LoweredExpr) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        if Self.isAddressableExpr(expr) {
            return try resolveMutableRefTyped(expr, allowShallowPointerDeref: true)
        }
        let (valReg, valType) = try lowerExpr(expr, recordIfTemp: true)
        if case .pointer = valType {
            let (refReg, targetIR) = try emitRefPointerToInnermostPointee(
                ptrReg: valReg,
                ptrIRType: valType
            )
            return (refReg, targetIR, Self.unwrapAllPointerLilaType(exprLilaType(expr)))
        }
        let refReg = allocReg(type: .ref(valType))
        emit(.refLocal(dst: refReg, target: valReg))
        return (refReg, valType, exprLilaType(expr))
    }

    /// Walks all pointer layers to the innermost pointee and returns a mutable `Ref` to it.
    /// For an `N`-layer pointer this emits `N - 1` `derefPointer` instructions followed by `refPointer`.
    func emitRefPointerToInnermostPointee(
        ptrReg: IRReg,
        ptrIRType: IRType
    ) throws -> (refReg: IRReg, targetIRType: IRType) {
        guard case .pointer(_, let firstInner) = ptrIRType else {
            throw LilaIRLowererError.unsupportedConstruct("expected pointer in mutable ref")
        }
        var curReg = ptrReg
        var curType = firstInner
        while case .pointer(_, let inner) = curType {
            let deref = allocReg(type: curType)
            emit(.derefPointer(dst: deref, ptr: curReg))
            curReg = deref
            curType = inner
        }
        let refReg = allocReg(type: .ref(curType))
        emit(.refPointer(dst: refReg, ptr: curReg))
        return (refReg, curType)
    }

    // MARK: - Helpers

    static func unwrapAllPointerLilaType(_ type: LilaType?) -> LilaType? {
        var current = type
        while let pointee = current?.pointeeType {
            current = pointee
        }
        return current
    }

    static func isAddressableExpr(_ expr: LoweredExpr) -> Bool {
        if case .variable = expr.kind { return true }
        if case .selfRef = expr.kind { return true }
        if case .memberAccess(let inner, _) = expr.kind { return isAddressableExpr(inner) }
        return false
    }

    func exprLilaType(_ expr: LoweredExpr) -> LilaType? {
        if let recorded = lowerer.exprTypes[expr.id], recorded != .void {
            return recorded
        }
        switch expr.kind {
        case .variable(let name):
            switch lookupBinding(name) {
            case .variable(let v):
                return v.lilaType
            case .nestedFunc(let nested):
                let fn = lowerer.module.functions[nested.funcID]
                return .function(
                    params: fn.params.map {
                        LilaFunctionParam(type: $0.type.toLilaType(), isTake: $0.isTake)
                    },
                    returnType: fn.returnType.toLilaType(),
                    effects: fn.effects.lilaEffectSet
                )
            case nil:
                break
            }
            if let gid = lowerer.module.globalIDByName[name] { return lowerer.module.globals[gid].type.toLilaType() }
            return nil
        case .selfRef:
            switch selfContext?.target {
            case .struct(let sid): return .custom(lowerer.module.structs[sid].name)
            case .object(let oid): return .custom(lowerer.module.objects[oid].name)
            case .union(let uid): return .custom(lowerer.module.unions[uid].name)
            case nil: return nil
            }
        case .constructTuple(let type, _):
            return type
        case .memberAccess(let inner, let member):
            guard var target = exprLilaType(inner) else { return nil }
            while let pt = target.pointeeType { target = pt }
            if case .localComposite(let innerLocal) = target { target = innerLocal }
            if case .custom(let typeName) = target {
                if let oid = lowerer.module.objectIDByName[typeName],
                   let idx = lowerer.module.objects[oid].fieldIndex(named: member) {
                    return lowerer.module.objects[oid].fields[idx].type.toLilaType()
                }
                if let sid = lowerer.module.structIDByName[typeName],
                   let idx = lowerer.module.structs[sid].fieldIndex(named: member) {
                    return lowerer.module.structs[sid].fields[idx].type.toLilaType()
                }
            }
            return nil
        case .allocPointer(let kind, _), .convertPointer(let kind, _):
            return .pointer(kind, .void)
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary, .call,
             .methodCall, .callValue, .functionRef, .methodReference, .constructUnion, .intrinsicCall,
             .constructBuffer, .constructObjectDirect, .comptimeExpr, .compileError,
             .reflectCall, .take, .mutBorrow, .createInvocation, .tryExpr,
             .loweredClosure, .optionalTake:
            return nil
        }
    }

    func isPointerTypedExpr(_ expr: LoweredExpr) -> Bool {
        if case .allocPointer(_, _) = expr.kind { return true }
        if case .convertPointer(_, _) = expr.kind { return true }
        return exprLilaType(expr)?.isPointer ?? false
    }

    func needsDropForIRType(_ irType: IRType) -> Bool {
        // Delegates to the single `IRLayoutTable` drop table so lowering, VM, and
        // future backends agree on synchronized-object drop behavior.
        lowerer.module.typeNeedsDrop(irType)
    }

    func inferFunctionSignature(of expr: LoweredExpr) -> (params: [LilaType], ret: LilaType)? {
        if let recorded = lowerer.exprTypes[expr.id] {
            let base = recorded.pointeeType ?? recorded
            if let sig = base.functionSignature {
                return (sig.params.map(\.type), sig.returnType)
            }
        }
        switch expr.kind {
        case .loweredClosure(_, _, _, let params, let ret, _):
            return (params.map(\.type), ret)
        case .allocPointer(_, let inner), .convertPointer(_, let inner), .take(let inner), .mutBorrow(let inner):
            return inferFunctionSignature(of: inner)
        case .functionRef(let canon):
            if let fid = lowerer.module.funcIDByName[canon] {
                let fn = lowerer.module.functions[fid]
                return (fn.params.map { $0.type.toLilaType() }, fn.returnType.toLilaType())
            }
            return nil
        case .variable(let name):
            switch lookupBinding(name) {
            case .nestedFunc(let nested):
                let fn = lowerer.module.functions[nested.funcID]
                return (fn.params.map { $0.type.toLilaType() }, fn.returnType.toLilaType())
            case .variable(let v):
                let base = v.lilaType.pointeeType ?? v.lilaType
                if let sig = base.functionSignature {
                    return (sig.params.map(\.type), sig.returnType)
                }
                return nil
            case nil:
                break
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let base = g.type.toLilaType().pointeeType ?? g.type.toLilaType()
                if let sig = base.functionSignature {
                    return (sig.params.map(\.type), sig.returnType)
                }
            }
            return nil
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
             .call, .memberAccess, .methodCall, .callValue, .constructUnion,
             .intrinsicCall, .constructBuffer, .constructObjectDirect, .constructTuple, .comptimeExpr,
             .compileError, .reflectCall, .createInvocation, .tryExpr, .optionalTake, .methodReference:
            return nil
        }
    }

    func inferLilaType(from irType: IRType) -> LilaType {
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
        case .structType(let sid):
            return .custom(lowerer.module.structs.indices.contains(sid) ? lowerer.module.structs[sid].name : "Struct#\(sid)")
        case .objectType(let oid), .syncObjectType(let oid):
            return .custom(lowerer.module.objects.indices.contains(oid) ? lowerer.module.objects[oid].name : "Object#\(oid)")
        case .unionType(let uid):
            return .custom(lowerer.module.unions.indices.contains(uid) ? lowerer.module.unions[uid].name : "Union#\(uid)")
        case .buffer(let e): return .buffer(inferLilaType(from: e))
        case .moveRoot(let e): return .moveRoot(inferLilaType(from: e))
        case .channelHandle(let e): return .channelHandle(inferLilaType(from: e))
        case .pipeControlHandle: return .pipeControlHandle
        case .pendingHandle: return .pendingHandle
        case .pointer(let k, let p): return .pointer(k.lilaPointerKind, inferLilaType(from: p))
        case .function(let sig), .erasedClosure(let sig):
            return .function(
                params: sig.params.enumerated().map { idx, pType in
                    let isTake = sig.paramIsTake.indices.contains(idx) ? sig.paramIsTake[idx] : false
                    return LilaFunctionParam(type: inferLilaType(from: pType), isTake: isTake)
                },
                returnType: inferLilaType(from: sig.returnType),
                effects: sig.effects.lilaEffectSet
            )
        case .invocation(let sig):
            return .invocation(
                returnType: inferLilaType(from: sig.returnType),
                effects: sig.effects.lilaEffectSet
            )
        case .threadHandle(let sig):
            return .threadHandle(returnType: inferLilaType(from: sig.returnType))
        case .reflectDescriptor(let r): return .reflectDescriptor(r.lilaReflectType)
        case .invocationInfo, .ref, .captureCell: return .void
        }
    }

    func typedOneConstant(for irType: IRType) throws -> IRConst {
        switch irType {
        case .int8: return .int8(1)
        case .int16: return .int16(1)
        case .int32: return .int32(1)
        case .int64: return .int64(1)
        case .uint8: return .uint8(1)
        case .uint16: return .uint16(1)
        case .uint32: return .uint32(1)
        case .uint64: return .uint64(1)
        case .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .function, .erasedClosure, .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            throw LilaIRLowererError.unsupportedConstruct("for-range loop requires integer IR type, got '\(irType)'")
        }
    }

    // MARK: - Pointer & Aggregate Lowering Utilities

    static func pointeeIRType(of irType: IRType) -> IRType {
        if case .pointer(_, let pt) = irType { return pt }
        return irType
    }

    private func recordTempIfRvalue(_ reg: IRReg, expr: LoweredExpr, irType: IRType) {
        if !Self.isAddressableExpr(expr) && needsDropForIRType(irType) {
            recordTemp(reg, needsDrop: true)
        }
    }

    func pushPartialTempIfRvalue(_ reg: IRReg, expr: LoweredExpr, irType: IRType) {
        if !Self.isAddressableExpr(expr) && needsDropForIRType(irType) {
            pushPartialTemp(reg, needsDrop: true)
        }
    }

    private func recordResultTempIfNeeded(_ reg: IRReg, irType: IRType, recordIfTemp: Bool) {
        if recordIfTemp && lowerer.module.typeNeedsDrop(irType) {
            recordTemp(reg, needsDrop: true)
        }
    }

    private func emitIndirectCall(
        calleeReg: IRReg,
        args: [LoweredCallArg],
        paramTypes: [LilaType]?,
        returnType: LilaType,
        returnIRTypeOverride: IRType? = nil,
        recordIfTemp: Bool
    ) throws -> (reg: IRReg, irType: IRType) {
        let calleeSig: IRFunctionSignature? = {
            switch localType(calleeReg) {
            case .function(let sig), .erasedClosure(let sig): return sig
            case .pointer(_, .function(let sig)), .pointer(_, .erasedClosure(let sig)): return sig
            default: return nil
            }
        }()
        let passModes: [IRParamPassMode]? = paramTypes.map { pTypes in
            pTypes.enumerated().map { idx, pt in
                let isTake = calleeSig.map { idx < $0.paramIsTake.count && $0.paramIsTake[idx] } ?? false
                return lowerer.module.paramPassMode(for: pt, isTake: isTake)
            }
        }
        let (argRegs, argGuardBase) = try lowerCallArgs(args, paramTypes: paramTypes, passModes: passModes)
        let retIR = try returnIRTypeOverride ?? lowerer.module.lowerType(returnType)
        let dst = allocReg(type: retIR)
        emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
        popPartialTemps(downTo: argGuardBase)
        recordResultTempIfNeeded(dst, irType: retIR, recordIfTemp: recordIfTemp)
        return (dst, retIR)
    }

    private func emitSynchronizedCall(dst: IRReg, syncObj: IRReg, funcID: IRFuncID, extraArgs: [IRReg]) {
        emit(.lockMonitor(syncObj: syncObj))
        heldMonitors.append(syncObj)
        emit(.callDirect(dst: dst, funcID: funcID, args: [syncObj] + extraArgs))
        heldMonitors.removeLast()
        emit(.unlockMonitor(syncObj: syncObj))
    }

    func emitMakeLocalPtrFromRef(refReg: IRReg, pointeeIR: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let irKind = IRPointerKind(kind)
        let ptrIR: IRType = .pointer(irKind, pointeeIR)
        let ptrReg = allocReg(type: ptrIR)
        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: irKind, ref: refReg))
        return (ptrReg, ptrIR)
    }

    func emitMakeLocalPtrFromValue(reg: IRReg, irType: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let refReg = allocReg(type: .ref(irType))
        emit(.refLocal(dst: refReg, target: reg))
        let result = emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: irType, kind: kind)
        if tempBufferBackedRegs.contains(reg) {
            tempBufferBackedRegs.insert(result.0)
        }
        return result
    }

    func emitConvertPointer(src: IRReg, pointeeIR: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let irKind = IRPointerKind(kind)
        let ptrIR: IRType = .pointer(irKind, pointeeIR)
        let convReg = allocReg(type: ptrIR)
        emit(.convertPointer(dst: convReg, kind: irKind, src: src))
        if tempBufferBackedRegs.contains(src) {
            tempBufferBackedRegs.insert(convReg)
        }
        return (convReg, ptrIR)
    }

    func emitUnwrapDoublePtr(_ reg: IRReg, _ irType: IRType, paramPointeeIsPointer: Bool) -> (IRReg, IRType) {
        if !paramPointeeIsPointer, case .pointer(_, let innerIR) = irType, case .pointer = innerIR {
            let deref = allocReg(type: innerIR)
            emit(.derefPointer(dst: deref, ptr: reg))
            return (deref, innerIR)
        }
        return (reg, irType)
    }

    func emitAutoDerefPrimitiveIfNeeded(_ reg: IRReg, irType: IRType) -> (IRReg, IRType) {
        guard case .pointer(.local, let inner) = irType else {
            return (reg, irType)
        }
        switch inner {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .string:
            let deref = allocReg(type: inner)
            emit(.derefPointer(dst: deref, ptr: reg))
            return (deref, inner)
        case .void, .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle,
             .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            return (reg, irType)
        }
    }

    func emitAutoDerefAll(reg: IRReg, irType: IRType) -> (IRReg, IRType) {
        var curReg = reg
        var curType = irType
        while case .pointer(_, let innerType) = curType {
            let derefReg = allocReg(type: innerType)
            emit(.derefPointer(dst: derefReg, ptr: curReg))
            curReg = derefReg
            curType = innerType
        }
        return (curReg, curType)
    }

    private func lookupAggregateField(
        in irType: IRType,
        member: String,
        nonAggregateError: String
    ) throws -> (index: Int, layout: (type: LilaType, irType: IRType)) {
        switch irType {
        case .structType(let sid):
            let st = lowerer.module.structs[sid]
            guard let fIdx = st.fieldIndex(named: member) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown struct field '\(member)' on '\(st.name)'")
            }
            let f = st.fields[fIdx]
            return (fIdx, (f.type.toLilaType(), f.irType))
        case .objectType(let oid), .syncObjectType(let oid):
            let obj = lowerer.module.objects[oid]
            guard let fIdx = obj.fieldIndex(named: member) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown object field '\(member)' on '\(obj.name)'")
            }
            let f = obj.fields[fIdx]
            return (fIdx, (f.type.toLilaType(), f.irType))
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .function, .erasedClosure, .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            throw LilaIRLowererError.unsupportedConstruct(nonAggregateError)
        }
    }

    private func orderNamedOrPositionalArgs<Field>(
        _ args: [LoweredCallArg],
        items: [Field],
        name: (Field) -> String,
        type: (Field) -> LilaType,
        passMode: IRParamPassMode? = nil,
        unknownLabelError: (String) -> String
    ) throws -> [IRReg?] {
        let savedPartial = activePartialTemps.count
        let savedCollector = callArgTempCollector
        callArgTempCollector = nil
        defer { callArgTempCollector = savedCollector }
        let ordered = try lowerOrderedArgsGuarded(
            args,
            items: items,
            name: name,
            type: type,
            passMode: passMode,
            unknownLabelError: unknownLabelError
        )
        popPartialTemps(downTo: savedPartial)
        return ordered
    }

    /// Lowers named/positional aggregate arguments with partial-temp guards left active so
    /// callers can keep already-evaluated values protected while evaluating defaults or
    /// constructing the aggregate, then pop guards with `popPartialTemps(downTo:)`.
    private func lowerOrderedArgsGuarded<Field>(
        _ args: [LoweredCallArg],
        items: [Field],
        name: (Field) -> String,
        type: (Field) -> LilaType,
        passMode: IRParamPassMode? = nil,
        unknownLabelError: (String) -> String
    ) throws -> [IRReg?] {
        var ordered = Array<IRReg?>(repeating: nil, count: items.count)
        let hasLabels = args.contains { $0.label != nil }
        let hasDefaults = args.contains(where: \.isDefault)
        let evalIndices: [Int] = hasDefaults
            ? (args.indices.filter { !args[$0].isDefault } + args.indices.filter { args[$0].isDefault })
            : Array(args.indices)
        for i in evalIndices {
            let arg = args[i]
            let fIdx: Int
            if hasLabels {
                guard let label = arg.label, let idx = items.firstIndex(where: { name($0) == label }) else {
                    throw LilaIRLowererError.unsupportedConstruct(unknownLabelError(arg.label ?? ""))
                }
                fIdx = idx
            } else {
                guard i < items.count else {
                    throw LilaIRLowererError.unsupportedConstruct("too many positional arguments (expected at most \(items.count))")
                }
                fIdx = i
            }
            ordered[fIdx] = try lowerArgValue(arg, paramType: type(items[fIdx]), passMode: passMode, pushPartial: true)
        }
        return ordered
    }

    private static func extractCallableSignature(from type: LilaType) -> (params: [LilaType]?, ret: LilaType) {
        if let sig = (type.pointeeType ?? type).functionSignature {
            return (sig.params.map(\.type), sig.returnType)
        }
        return (nil, .void)
    }
}
