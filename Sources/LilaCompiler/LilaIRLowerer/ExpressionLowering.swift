// ExpressionLowering.swift
//
// Expression lowering (`lowerExpr`), call argument/object instantiation helpers,
// in-place mutable `Ref` resolution, and type/constant conversion utilities.

import Foundation

extension FunctionLowerer {
    // MARK: - Expressions

    func lowerExpr(_ expr: LilaExpr, recordIfTemp: Bool = false) throws -> (reg: IRReg, irType: IRType) {
        switch expr {
        case .intLiteral(let raw):
            guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaIRLowererError.unsupportedConstruct("integer literal '\(raw)' out of Int64 range")
            }
            let r = allocReg(type: .int64)
            emit(.loadConst(dst: r, value: .int64(v)))
            return (r, .int64)

        case .floatLiteral(let raw):
            guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                throw LilaIRLowererError.unsupportedConstruct("invalid float literal '\(raw)'")
            }
            let r = allocReg(type: .float64)
            emit(.loadConst(dst: r, value: .float64(d)))
            return (r, .float64)

        case .int8(let v):
            let t = IRType.int8; return (emitConst(.int8(v), type: t), t)
        case .int16(let v):
            let t = IRType.int16; return (emitConst(.int16(v), type: t), t)
        case .int32(let v):
            let t = IRType.int32; return (emitConst(.int32(v), type: t), t)
        case .int64(let v):
            let t = IRType.int64; return (emitConst(.int64(v), type: t), t)
        case .uint8(let v):
            let t = IRType.uint8; return (emitConst(.uint8(v), type: t), t)
        case .uint16(let v):
            let t = IRType.uint16; return (emitConst(.uint16(v), type: t), t)
        case .uint32(let v):
            let t = IRType.uint32; return (emitConst(.uint32(v), type: t), t)
        case .uint64(let v):
            let t = IRType.uint64; return (emitConst(.uint64(v), type: t), t)
        case .float32(let v):
            let t = IRType.float32; return (emitConst(.float32(v), type: t), t)
        case .float64(let v):
            let t = IRType.float64; return (emitConst(.float64(v), type: t), t)
        case .string(let s):
            let t = IRType.string; return (emitConst(.string(s), type: t), t)
        case .boolean(let b):
            let t = IRType.bool; return (emitConst(.bool(b), type: t), t)

        case .numericConvert(let target, let inner):
            let (innerReg, _) = try lowerExpr(inner)
            let dstType = lowerer.module.lowerType(target)
            let dst = allocReg(type: dstType)
            emit(.numericConvert(dst: dst, target: target, src: innerReg))
            return (dst, dstType)

        case .variable(let name):
            if let desc = lowerer.comptimeInvocationLiterals[name] {
                return (emitConst(.invocationInfo(desc), type: .invocationInfo), .invocationInfo)
            }
            if let v = lookupVar(name) {
                return (emitLoadVar(v), v.irType)
            }
            if let nested = lookupNestedFunc(name) {
                return (nested.reg, .function)
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let dst = allocReg(type: g.irType)
                emit(.loadGlobal(dst: dst, globalID: gid))
                return (dst, g.irType)
            }
            if let fid = lowerer.module.funcIDByName[name] {
                let r = allocReg(type: .function)
                emit(.makeClosure(dst: r, funcID: fid, captures: []))
                return (r, .function)
            }
            throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)'")

        case .functionRef(let canonical):
            if let nested = lookupNestedFunc(canonical) {
                return (nested.reg, .function)
            }
            guard let fid = lowerer.module.funcIDByName[canonical] else {
                throw LilaIRLowererError.unsupportedConstruct("undefined functionRef '\(canonical)'")
            }
            let r = allocReg(type: .function)
            emit(.makeClosure(dst: r, funcID: fid, captures: []))
            return (r, .function)

        case .selfRef:
            guard let selfReg, let selfContext else {
                throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct context")
            }
            switch selfContext.target {
            case .object(let oid):
                let objLayout = lowerer.module.objects[oid]
                if objLayout.isSynchronized {
                    return (selfReg, .syncObjectType(oid))
                } else if selfContext.mode != .readOnly {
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
                return (selfReg, .unionType(uid))
            }

        case .unary(let op, let operand):
            let (opReg, opType) = try lowerExpr(operand)
            let resType: IRType = (op == .not) ? .bool : opType
            let dst = allocReg(type: resType)
            emit(.unary(dst: dst, op: op, src: opReg))
            return (dst, resType)

        case .binary(let op, let lhsExpr, let rhsExpr):
            if op == .logicalAnd || op == .logicalOr {
                let (lhsReg, _) = try lowerExpr(lhsExpr)
                let resReg = allocReg(type: .bool)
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
                let (rhsReg, _) = try lowerExpr(rhsExpr)
                emit(.copy(dst: resReg, src: rhsReg))
                terminate(.jump(endBlock))

                switchToBlock(endBlock)
                return (resReg, .bool)
            }

            let (lhsReg, lhsType) = try lowerExpr(lhsExpr)
            let lhsIsTemp = !Self.isAddressableExpr(lhsExpr) && needsDropForIRType(lhsType)
            let partialSaved = activePartialTemps.count
            if lhsIsTemp {
                pushPartialTemp(lhsReg, needsDrop: true)
            }
            let (rhsReg, _) = try lowerExpr(rhsExpr)
            popPartialTemps(downTo: partialSaved)
            let resType: IRType
            switch op {
            case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .logicalXor:
                resType = .bool
            case .concat:
                resType = .string
            default:
                resType = lhsType
            }
            let dst = allocReg(type: resType)
            emit(.binary(dst: dst, op: op, lhs: lhsReg, rhs: rhsReg))
            return (dst, resType)

        case .take(let inner):
            guard case .variable(let varName) = inner else {
                throw LilaIRLowererError.unsupportedConstruct("'take' requires a variable")
            }
            if let v = lookupVar(varName) {
                if v.isCaptured {
                    let dst = allocReg(type: v.irType)
                    emit(.loadCell(dst: dst, cell: v.reg))
                    return (dst, v.irType)
                }
                if let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: varName))
                    emit(.markMoved(flag: flag))
                }
                let dst = allocReg(type: v.irType)
                emit(.copy(dst: dst, src: v.reg))
                return (dst, v.irType)
            }
            if let gid = lowerer.module.globalIDByName[varName] {
                let g = lowerer.module.globals[gid]
                let dst = allocReg(type: g.irType)
                emit(.takeGlobal(dst: dst, globalID: gid, name: varName))
                return (dst, g.irType)
            }
            throw LilaIRLowererError.unsupportedConstruct("'take' undefined variable '\(varName)'")

        case .mutBorrow(let inner):
            let ptrKind: LilaPointerKind = .local(isMutable: true)
            if isPointerTypedExpr(inner) {
                let (rawReg, rawType) = try lowerExpr(inner)
                let (baseReg, baseType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: false)
                let pointeeIR: IRType = if case .pointer(_, let pt) = baseType { pt } else { baseType }
                return emitConvertPointer(src: baseReg, pointeeIR: pointeeIR, kind: ptrKind)
            } else {
                let (refReg, targetIR, _) = try resolveMutableRefTyped(inner)
                return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: ptrKind)
            }

        case .allocPointer(let kind, let inner):
            let (innerReg, innerType) = try lowerExpr(inner)
            if !kind.isSingle, case .loweredClosure(_, _, let captures, _, _, _) = inner,
               captures.contains(where: \.isOwnedMove) {
                recordTemp(innerReg, needsDrop: true)
            }
            let ptrIRType: IRType = .pointer(kind, innerType)
            let dst = allocReg(type: ptrIRType)
            emit(.allocPointer(dst: dst, kind: kind, src: innerReg))
            if recordIfTemp {
                recordTemp(dst, needsDrop: kind.isSingle)
            }
            return (dst, ptrIRType)

        case .convertPointer(let targetKind, let inner):
            let (innerReg, innerType) = try lowerExpr(inner)
            let pointeeIR: IRType
            if case .pointer(_, let p) = innerType {
                pointeeIR = p
            } else {
                pointeeIR = .any
            }
            let ptrIRType: IRType = .pointer(targetKind, pointeeIR)
            let dst = allocReg(type: ptrIRType)
            emit(.convertPointer(dst: dst, kind: targetKind, src: innerReg))
            if recordIfTemp {
                recordTemp(dst, needsDrop: targetKind.isSingle)
            }
            return (dst, ptrIRType)

        case .constructBuffer(let elemExprs, let capacity):
            let savedPartial = activePartialTemps.count
            var elemRegs: [IRReg] = []
            var elemType: IRType = .any
            for e in elemExprs {
                let (eReg, eType) = try lowerExpr(e)
                if elemType == .any { elemType = eType }
                elemRegs.append(eReg)
                if !Self.isAddressableExpr(e) && needsDropForIRType(eType) {
                    pushPartialTemp(eReg, needsDrop: true)
                }
            }
            popPartialTemps(downTo: savedPartial)
            let bufType: IRType = .buffer(elemType)
            let dst = allocReg(type: bufType)
            emit(.constructBuffer(dst: dst, elements: elemRegs, capacity: capacity))
            if recordIfTemp { recordTemp(dst, needsDrop: true) }
            return (dst, bufType)

        case .constructObjectDirect(let typeName, let fieldInits):
            guard let oid = lowerer.module.objectIDByName[typeName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown object '\(typeName)'")
            }
            let objLayout = lowerer.module.objects[oid]
            var fieldRegsByIndex = Array<IRReg?>(repeating: nil, count: objLayout.fields.count)
            for fInit in fieldInits {
                guard let fIdx = objLayout.fieldIndex(named: fInit.name) else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown field '\(fInit.name)' on '\(typeName)'")
                }
                let (fReg, _) = try lowerExpr(fInit.expr)
                fieldRegsByIndex[fIdx] = fReg
            }
            let orderedRegs = try fieldRegsByIndex.enumerated().map { idx, r -> IRReg in
                if let r { return r }
                if let defFn = objLayout.fields[idx].defaultFunc {
                    let defReg = allocReg(type: objLayout.fields[idx].irType)
                    emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                    return defReg
                }
                throw LilaIRLowererError.unsupportedConstruct("missing field '\(objLayout.fields[idx].name)' in constructObjectDirect")
            }
            let objIRType: IRType = .objectType(oid)
            let dst = allocReg(type: objIRType)
            if objLayout.isIsolated {
                emit(.constructIsolatedObject(dst: dst, typeID: oid, fields: orderedRegs))
            } else {
                emit(.constructObject(dst: dst, typeID: oid, fields: orderedRegs))
            }
            if recordIfTemp && objLayout.needsDrop { recordTemp(dst, needsDrop: true) }
            return (dst, objIRType)

        case .optionalTake(let target, let unionType):
            let mangled = LilaTypeChecker.mangleType(unionType)
            guard let uid = lowerer.module.unionIDByName[mangled] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown union '\(mangled)' in Optional.take")
            }
            let uLayout = lowerer.module.unions[uid]
            guard let noneIdx = uLayout.variantIndex(named: "None") else {
                throw LilaIRLowererError.unsupportedConstruct("missing 'None' variant on '\(mangled)'")
            }
            let targetRef = try resolveMutableRef(target)
            let noneReg = allocReg(type: .unionType(uid))
            emit(.constructUnion(dst: noneReg, typeID: uid, variantIndex: noneIdx, fields: []))
            let dst = allocReg(type: .unionType(uid))
            emit(.swapRef(dst: dst, ref: targetRef, src: noneReg))
            if recordIfTemp && lowerer.module.typeNeedsDrop(unionType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, .unionType(uid))

        case .constructUnion(let typeName, let variantName, let args):
            guard let uid = lowerer.module.unionIDByName[typeName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown union '\(typeName)'")
            }
            let uLayout = lowerer.module.unions[uid]
            guard let vIdx = uLayout.variantIndex(named: variantName) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown variant '\(variantName)' on '\(typeName)'")
            }
            let savedPartial = activePartialTemps.count
            var argRegs: [IRReg] = []
            for arg in args {
                let (aReg, aType) = try lowerExpr(arg.expr)
                argRegs.append(aReg)
                if !Self.isAddressableExpr(arg.expr) && needsDropForIRType(aType) {
                    pushPartialTemp(aReg, needsDrop: true)
                }
            }
            popPartialTemps(downTo: savedPartial)
            let uIRType: IRType = .unionType(uid)
            let dst = allocReg(type: uIRType)
            emit(.constructUnion(dst: dst, typeID: uid, variantIndex: vIdx, fields: argRegs))
            if recordIfTemp && uLayout.needsDrop { recordTemp(dst, needsDrop: true) }
            return (dst, uIRType)

        case .memberAccess(let targetExpr, let member):
            let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)
            if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                recordTemp(rawTargetReg, needsDrop: true)
            }
            let (targetReg, targetType) = emitAutoDerefAll(reg: rawTargetReg, irType: rawTargetType)
            let fieldInfo = try lookupAggregateField(
                in: targetType,
                member: member,
                nonAggregateError: "member access '\(member)' on non-aggregate type \(targetType.displayName)"
            )
            let dst = allocReg(type: fieldInfo.layout.irType)
            emit(.getField(dst: dst, target: targetReg, fieldIndex: fieldInfo.index))
            return (dst, fieldInfo.layout.irType)

        case .call(let name, let args):
            if let nested = lookupNestedFunc(name) {
                let fn = lowerer.module.functions[nested.funcID]
                let argRegs = try lowerCallArgs(args, paramTypes: fn.params.map(\.lilaType))
                let dst = allocReg(type: fn.returnIRType)
                emit(.callIndirect(dst: dst, callee: nested.reg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(fn.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, fn.returnIRType)
            }

            if let v = lookupVar(name) {
                let calleeReg = emitLoadVar(v)
                let (paramTypes, retLilaType) = Self.extractCallableSignature(from: v.lilaType)
                let argRegs = try lowerCallArgs(args, paramTypes: paramTypes)
                let retIR = lowerer.module.lowerType(retLilaType)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(retLilaType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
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
                let argRegs = try lowerCallArgs(args, paramTypes: fn.params.map(\.lilaType))
                let dst = allocReg(type: fn.returnIRType)
                emit(.callDirect(dst: dst, funcID: fid, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(fn.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, fn.returnIRType)
            }

            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let calleeReg = allocReg(type: g.irType)
                emit(.loadGlobal(dst: calleeReg, globalID: gid))
                let (paramTypes, retLilaType) = Self.extractCallableSignature(from: g.type)
                let argRegs = try lowerCallArgs(args, paramTypes: paramTypes)
                let retIR = lowerer.module.lowerType(retLilaType)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(retLilaType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }

            throw LilaIRLowererError.unsupportedConstruct("undefined callable '\(name)'")

        case .callValue(let calleeExpr, let args):
            let (calleeReg, calleeType) = try lowerExpr(calleeExpr)
            if !Self.isAddressableExpr(calleeExpr) && needsDropForIRType(calleeType) {
                recordTemp(calleeReg, needsDrop: true)
            }
            if let sig = inferFunctionSignature(of: calleeExpr) {
                let argRegs = try lowerCallArgs(args, paramTypes: sig.params)
                let retIR = lowerer.module.lowerType(sig.ret)
                let dst = allocReg(type: retIR)
                emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(sig.ret) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }
            let argRegs = try lowerCallArgs(args, paramTypes: nil)
            let dst = allocReg(type: .any)
            emit(.callIndirect(dst: dst, callee: calleeReg, args: argRegs))
            return (dst, .any)

        case .methodCall(let targetExpr, let methodName, let args):
            let (rawTargetReg, rawTargetType) = try lowerExpr(targetExpr)

            // Comptime reflection descriptor methods
            if case .reflectDescriptor = rawTargetType {
                let argRegs = try lowerCallArgs(args, paramTypes: nil)
                let dst = allocReg(type: .any)
                emit(.reflectMethod(dst: dst, target: rawTargetReg, method: methodName, args: argRegs))
                return (dst, .any)
            }

            let (targetReg, targetType) = emitAutoDerefAll(reg: rawTargetReg, irType: rawTargetType)

            if case .unionType(let uid) = targetType {
                let uLayout = lowerer.module.unions[uid]
                guard let methodEntry = uLayout.methods[methodName] else {
                    throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on union '\(uLayout.name)'")
                }
                if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                    recordTemp(rawTargetReg, needsDrop: true)
                }
                let argRegs = try lowerCallArgs(args, paramTypes: methodEntry.params.map(\.type))
                let retIR = lowerer.module.lowerType(methodEntry.returnType)
                let dst = allocReg(type: retIR)
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [targetReg] + argRegs))
                if recordIfTemp && lowerer.module.typeNeedsDrop(methodEntry.returnType) {
                    recordTemp(dst, needsDrop: true)
                }
                return (dst, retIR)
            }

            let oid: IRTypeID
            switch targetType {
            case .objectType(let id), .syncObjectType(let id):
                oid = id
            default:
                // Fallback if targetType was `.any` (e.g. from comptime generic descriptor container)
                if rawTargetType == .any {
                    let argRegs = try lowerCallArgs(args, paramTypes: nil)
                    let dst = allocReg(type: .any)
                    emit(.reflectMethod(dst: dst, target: rawTargetReg, method: methodName, args: argRegs))
                    return (dst, .any)
                }
                throw LilaIRLowererError.unsupportedConstruct("method '\(methodName)' called on non-object \(targetType.displayName)")
            }

            let objLayout = lowerer.module.objects[oid]
            guard let methodEntry = objLayout.methods[methodName] else {
                throw LilaIRLowererError.unsupportedConstruct("unknown method '\(methodName)' on '\(objLayout.name)'")
            }

            if !Self.isAddressableExpr(targetExpr) && needsDropForIRType(rawTargetType) {
                recordTemp(rawTargetReg, needsDrop: true)
            }

            let receiverArgReg: IRReg
            if objLayout.isSynchronized {
                receiverArgReg = targetReg
            } else if methodEntry.isMutating {
                receiverArgReg = try resolveMutableRef(targetExpr)
            } else {
                receiverArgReg = targetReg
            }

            let argRegs = try lowerCallArgs(args, paramTypes: methodEntry.params.map(\.type))
            let retIR = lowerer.module.lowerType(methodEntry.returnType)
            let dst = allocReg(type: retIR)

            if objLayout.isSynchronized {
                emit(.lockMonitor(syncObj: receiverArgReg))
                heldMonitors.append(receiverArgReg)
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
                heldMonitors.removeLast()
                emit(.unlockMonitor(syncObj: receiverArgReg))
            } else if objLayout.isIsolated {
                emit(.pushRegion(obj: receiverArgReg))
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
                emit(.popRegion)
            } else {
                emit(.callDirect(dst: dst, funcID: methodEntry.funcID, args: [receiverArgReg] + argRegs))
            }
            if recordIfTemp && lowerer.module.typeNeedsDrop(methodEntry.returnType) {
                recordTemp(dst, needsDrop: true)
            }
            return (dst, retIR)

        case .intrinsicCall(let name, let typeArgs, let args):
            guard let op = IRIntrinsic(rawValue: name) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown intrinsic '\(name)'")
            }
            let savedPartial = activePartialTemps.count
            var argRegs: [IRReg] = []
            var argTypes: [IRType] = []
            for (idx, a) in args.enumerated() {
                if (op == .bufAt || op == .bufAtMut || op == .bufSwap || op == .bufTake || op == .bufShiftRight || op == .bufShiftLeft || op == .bufMutDup || op == .bufSetMut || op == .bufClearMut || op == .bufResize),
                   idx == 0,
                   !isPointerTypedExpr(a),
                   Self.isAddressableExpr(a) {
                    let refReg = try resolveMutableRef(a)
                    let isComptimeSafeMutOp = (op == .bufSwap || op == .bufTake || op == .bufShiftRight || op == .bufShiftLeft || op == .bufSetMut || op == .bufClearMut || op == .bufResize)
                    if isComptimeSafeMutOp {
                        argRegs.append(refReg)
                        argTypes.append(.ref(.buffer(.any)))
                    } else {
                        let ptrKind: LilaPointerKind = .local(isMutable: op != .bufAt)
                        let ptrReg = allocReg(type: .pointer(ptrKind, .any))
                        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: ptrKind, ref: refReg))
                        argRegs.append(ptrReg)
                        argTypes.append(.pointer(ptrKind, .any))
                    }
                } else {
                    let (r, t) = try lowerExpr(a)
                    argRegs.append(r)
                    argTypes.append(t)
                    if !Self.isAddressableExpr(a) && needsDropForIRType(t) {
                        pushPartialTemp(r, needsDrop: true)
                    }
                }
            }
            popPartialTemps(downTo: savedPartial)
            let elemIR = typeArgs.first.map { lowerer.module.lowerType($0) } ?? .any
            let resType: IRType
            switch op {
            case .trap, .strValidateUtf8Range, .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioFlush, .timeSleepMillis,
                 .bufSwap, .bufShiftRight, .bufShiftLeft, .bufSetMut, .bufClearMut, .bufResize:
                resType = .void
            case .bufAt:
                resType = .pointer(.local(isMutable: false), elemIR)
            case .bufAtMut:
                resType = .pointer(.local(isMutable: true), elemIR)
            case .bufMutDup:
                resType = argTypes.first ?? .pointer(.local(isMutable: true), .buffer(elemIR))
            case .bufEmpty:
                resType = .pointer(.local(isMutable: false), .buffer(elemIR))
            case .bufTake:
                resType = elemIR
            case .bufSet:
                if let firstType = argTypes.first, case .pointer = firstType {
                    resType = .void
                } else {
                    resType = .buffer(.any)
                }
            case .bufAlloc, .bufClear,
                 .ioReadLine,
                 .fsReadText, .fsWriteText, .fsAppendText, .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
                 .envGet, .envArgs, .envCwd, .envSetCwd:
                resType = .buffer(.any)
            case .bufGet:
                resType = .any
            case .bufLen, .builtinCompare,
                 .strLen, .strByteLen, .strCodePointAt, .strIndexOf, .strLastIndexOf,
                 .timeNowUnixNanos, .timeMonotonicNanos:
                resType = .int64
            case .builtinHash, .rngNext, .rngMix, .randUInt64:
                resType = .uint64
            case .formatValue,
                 .strCharAt, .strSlice, .strByteSlice, .strFromCodePoint, .strToLower, .strToUpper, .strTrim, .strTrimStart, .strTrimEnd,
                 .floatToString:
                resType = .string
            case .parseFloatValue,
                 .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan, .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
                 .mathExp, .mathLn, .mathLog10, .mathLog2, .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
                 .rngToUnitFloat:
                resType = .float64
            case .parseFloatValid,
                 .mathIsNaN, .mathIsInfinite, .mathIsFinite,
                 .fsExists, .fsIsFile, .fsIsDir,
                 .envSet, .envUnset:
                resType = .bool
            case .executeInvocation, .joinThread:
                resType = .any
            case .spawnUnchecked:
                resType = .pointer(.single(isMutable: false), .threadHandle)
            }
            let dst = allocReg(type: resType)
            emit(.intrinsic(dst: dst, op: op, args: argRegs))
            if recordIfTemp && (op == .spawnUnchecked || op == .executeInvocation || op == .joinThread) {
                if case .pointer(.single, _) = resType {
                    recordTemp(dst, needsDrop: true)
                }
            }
            return (dst, resType)

        case .createInvocation(let fnName, let argExprs, let movedVars):
            let fid: IRFuncID
            let captureRegs: [IRReg]
            let paramTypes: [LilaType]
            if let nested = lookupNestedFunc(fnName) {
                fid = nested.funcID
                // Note: for nested function invocation, callIndirect/closure captures come from closure,
                // or lookup regular function by canonical name.
                captureRegs = []
                paramTypes = lowerer.module.functions[fid].params.map(\.lilaType)
            } else if let found = lowerer.module.funcIDByName[fnName] {
                fid = found
                captureRegs = []
                paramTypes = lowerer.module.functions[fid].params.map(\.lilaType)
            } else {
                throw LilaIRLowererError.unsupportedConstruct("unknown invocation target '\(fnName)'")
            }

            let movedIndices = Set(movedVars.map(\.index))
            let savedPartial = activePartialTemps.count
            var preparedRegs: [IRReg] = []
            for (idx, argExpr) in argExprs.enumerated() {
                let (valReg, valType) = try lowerExpr(argExpr)
                let finalReg: IRReg
                if idx < paramTypes.count, case .pointer(let paramKind, _) = paramTypes[idx], !paramKind.isSync {
                    if case .pointer = valType {
                        let convReg = allocReg(type: .pointer(paramKind, valType))
                        emit(.convertPointer(dst: convReg, kind: paramKind, src: valReg))
                        finalReg = convReg
                    } else {
                        let ptrType: IRType = .pointer(paramKind, valType)
                        let boxReg = allocReg(type: ptrType)
                        emit(.allocPointer(dst: boxReg, kind: paramKind, src: valReg))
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
                preparedRegs.append(finalReg)
            }
            popPartialTemps(downTo: savedPartial)

            // All args evaluated successfully — now mark moved variables!
            for moved in movedVars {
                if let v = lookupVar(moved.varName), let flag = v.moveFlagReg {
                    emit(.checkNotMoved(flag: flag, name: moved.varName))
                    emit(.markMoved(flag: flag))
                } else if let gid = lowerer.module.globalIDByName[moved.varName] {
                    emit(.markGlobalMoved(globalID: gid, name: moved.varName))
                }
            }

            let invPtrType: IRType = .pointer(.single(isMutable: false), .invocation)
            let dst = allocReg(type: invPtrType)
            emit(.createInvocation(dst: dst, funcID: fid, captures: captureRegs, args: preparedRegs))
            if recordIfTemp { recordTemp(dst, needsDrop: true) }
            return (dst, invPtrType)

        case .loweredClosure(let name, let annotations, let captures, let params, let ret, let body):
            let irParams = params.map {
                IRParam(name: $0.name, lilaType: $0.type, irType: lowerer.module.lowerType($0.type), isTake: $0.isTake, passMode: lowerer.module.paramPassMode(for: $0))
            }
            let hoistedName = "\(lowerer.module.functions[funcID].name).\(name)"
            let hoistedID = lowerer.allocateFunctionStub(
                name: hoistedName,
                displayName: name,
                params: irParams,
                returnType: ret,
                returnIRType: lowerer.module.lowerType(ret),
                effects: annotations.effectiveEffects(default: .none),
                isPure: annotations.isPure,
                annotations: annotations,
                captureCount: captures.count,
                isComptimeOnly: false
            )

            var capCellRegs: [IRReg] = []
            var capDescriptors: [CaptureDescriptor] = []
            capCellRegs.reserveCapacity(captures.count)
            capDescriptors.reserveCapacity(captures.count)
            for cap in captures {
                let (capValReg, _) = try lowerExpr(cap.initExpr, recordIfTemp: false)
                let capIR = lowerer.module.lowerType(cap.type)
                let cellReg = allocReg(name: "cap_\(cap.name)_cell", type: .captureCell(capIR))
                emit(.allocCell(dst: cellReg, initial: capValReg))
                capCellRegs.append(cellReg)
                capDescriptors.append(CaptureDescriptor(
                    key: CaptureKey(scopeDepth: 0, name: cap.name),
                    irType: capIR,
                    lilaType: cap.type,
                    isMutable: false
                ))
            }

            let closureReg = allocReg(name: name, type: .function)
            emit(.makeClosure(dst: closureReg, funcID: hoistedID, captures: capCellRegs))

            let nestedLowerer = FunctionLowerer(
                lowerer: lowerer,
                funcID: hoistedID,
                params: params,
                returnType: ret,
                returnIRType: lowerer.module.lowerType(ret),
                selfContext: nil,
                captures: capDescriptors,
                comptimeInvParams: [:],
                selfClosureName: nil
            )
            try nestedLowerer.lowerFunctionBody(body)

            return (closureReg, .function)

        case .closureExpr:
            throw LilaIRLowererError.unsupportedConstruct("unlowered closure expression")

        case .tryExpr(let inner, let targetResultType):
            let (innerReg, innerType) = try lowerExpr(inner)
            let innerUnionID: IRTypeID?
            if case .unionType(let id) = innerType {
                innerUnionID = id
            } else {
                innerUnionID = nil
            }
            let targetUnionID: IRTypeID? = targetResultType.flatMap { lowerer.module.unionIDByName[$0] } ?? innerUnionID

            let okIdx: Int
            let errIdx: Int
            let okHasField: Bool
            let okFieldType: IRType
            if let innerUnionID {
                let uLayout = lowerer.module.unions[innerUnionID]
                okIdx = uLayout.variantIndex(named: "Ok") ?? 0
                errIdx = uLayout.variantIndex(named: "Err") ?? 1
                if okIdx < uLayout.variants.count, let firstF = uLayout.variants[okIdx].fields.first {
                    okHasField = true
                    okFieldType = firstF.irType
                } else {
                    okHasField = false
                    okFieldType = .void
                }
            } else {
                okIdx = 0
                errIdx = 1
                okHasField = true
                okFieldType = .any
            }

            let tagReg = allocReg(type: .int64)
            emit(.getUnionTag(dst: tagReg, target: innerReg))

            let okBlock = newBlock(label: "try_ok")
            let errBlock = newBlock(label: "try_err")
            let contBlock = newBlock(label: "try_cont")

            terminate(.switchTag(tag: tagReg, cases: [IRSwitchCase(variantIndex: okIdx, block: okBlock)], defaultBlock: errBlock))

            // Err path: construct target Err union, clean up partial temps, stmt temps, scopes, monitors, and return
            switchToBlock(errBlock)
            let errOutReg: IRReg
            if let targetUnionID {
                let targetU = lowerer.module.unions[targetUnionID]
                let tErrIdx = targetU.variantIndex(named: "Err") ?? errIdx
                let errFieldIR = targetU.variants[tErrIdx].fields.first?.irType ?? .any
                let payloadReg = allocReg(type: errFieldIR)
                emit(.getUnionField(dst: payloadReg, target: innerReg, fieldIndex: 0))
                let constructed = allocReg(type: .unionType(targetUnionID))
                emit(.constructUnion(dst: constructed, typeID: targetUnionID, variantIndex: tErrIdx, fields: [payloadReg]))
                errOutReg = constructed
            } else {
                errOutReg = innerReg
            }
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
            return (okDst, okFieldType)

        case .comptimeExpr(let inner):
            // Only reachable when lowering inside comptime mode itself
            return try lowerExpr(inner, recordIfTemp: recordIfTemp)

        case .compileError(let msgExpr):
            let (msgReg, _) = try lowerExpr(msgExpr)
            emit(.compileError(msg: msgReg))
            let v = allocReg(type: .void)
            emit(.loadConst(dst: v, value: .void))
            return (v, .void)

        case .reflectCall(let method, let targetType, let args):
            var argRegs: [IRReg] = []
            for a in args {
                let (r, _) = try lowerExpr(a)
                argRegs.append(r)
            }
            let resType: IRType
            switch method {
            case "typeOf", "pointee", "elementType", "underlyingType", "returnType":
                resType = .reflectDescriptor(.typeInfo)
            case "name", "kind":
                resType = .string
            case "pointerAccess":
                guard let rpaID = lowerer.module.unionIDByName["ReflectPointerAccess"] else {
                    throw LilaIRLowererError.unsupportedConstruct("missing ReflectPointerAccess union")
                }
                resType = .unionType(rpaID)
            case "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal",
                 "hasDeinit", "isFrozen", "isUnion", "isNewtype",
                 "isFunction", "isPointer", "isArray", "isInvocation", "isThreadHandle",
                 "isVoid", "isConcrete", "isPointerMutable", "isPure",
                 "hasAnnotation", "hasSideEffect", "callerPermitsSideEffect":
                resType = .bool
            case "fields":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.fieldInfo)]))
            case "variants":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.variantInfo)]))
            case "params", "args":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.paramInfo)]))
            case "getFuncSideEffects", "getObjSideEffects", "annotations", "sideEffects", "callerSideEffects":
                resType = lowerer.module.lowerType(.generic(name: LilaStdlibNames.array, args: [.string]))
            default:
                resType = .any
            }
            let dst = allocReg(type: resType)
            emit(.reflect(dst: dst, method: method, targetType: targetType, args: argRegs))
            return (dst, resType)

        case .matchExpr(let subjectExpr, let arms):
            let (subjectReg, subjectIRType, dropUnusedRvalueSubject) = try lowerMatchSubject(subjectExpr)

            let resReg = allocReg(type: .void)
            var resultIRType: IRType? = nil
            let mergeBlock = newBlock(label: "match_expr_end")
            var allArmsTerminated = true

            var nextTestBlock = newBlock(label: "match_expr_arm0_test")
            terminate(.jump(nextTestBlock))

            for (armIdx, arm) in arms.enumerated() {
                switchToBlock(nextTestBlock)
                let armMatchBlock = newBlock(label: "match_expr_arm\(armIdx)_match")
                let failBlock = (armIdx + 1 < arms.count)
                    ? newBlock(label: "match_expr_arm\(armIdx + 1)_test")
                    : newBlock(label: "match_expr_trap")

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
                    labelPrefix: "match_expr_arm\(armIdx)",
                    bindings: bindings,
                    borrowedBindings: arm.borrowedBindings,
                    guardExpr: arm.guardExpr,
                    failBlock: failBlock,
                    dropUnusedRvalueSubject: dropUnusedRvalueSubject,
                    subjectReg: subjectReg
                )
                try lowerStatements(arm.statements)
                var armTerminated = isCurrentBlockTerminated
                if !armTerminated {
                    if let valExpr = arm.valueExpr {
                        pushTempFrame()
                        let (valReg, valIRType) = try lowerExpr(valExpr, recordIfTemp: true)
                        flushCurrentTempFrame(excludingReg: valReg)
                        if !isCurrentBlockTerminated {
                            if LilaIRLowerer.isDivergingExpr(valExpr) {
                                armTerminated = true
                            } else {
                                if resultIRType == nil {
                                    resultIRType = valIRType
                                    locals[resReg] = IRLocal(
                                        reg: resReg,
                                        name: locals[resReg].name,
                                        type: valIRType,
                                        needsDrop: needsDropForIRType(valIRType),
                                        isMoveFlag: false
                                    )
                                }
                                emit(.copy(dst: resReg, src: valReg))
                            }
                        } else {
                            armTerminated = true
                        }
                    } else {
                        if resultIRType == nil {
                            resultIRType = .void
                        }
                        emit(.loadConst(dst: resReg, value: .void))
                    }
                }
                popScope(emitCleanup: !armTerminated)
                if !armTerminated {
                    allArmsTerminated = false
                    terminate(.jump(mergeBlock))
                }

                nextTestBlock = failBlock
            }

            switchToBlock(nextTestBlock)
            emitMatchTrap()

            switchToBlock(mergeBlock)
            let finalIRType = resultIRType ?? .void
            if allArmsTerminated {
                terminate(.unreachable)
            } else if recordIfTemp && needsDropForIRType(finalIRType) {
                recordTemp(resReg, needsDrop: true)
            }
            return (resReg, finalIRType)

        case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr, .rangeSlice, .genericCall, .qualifiedVariant, .variantCandidates, .invocation:
            throw LilaIRLowererError.unsupportedConstruct("unlowered AST expression '\(expr)'")
        }
    }

    // MARK: - Call Arguments & Object Instantiation Helpers

    func lowerArgValue(
        _ arg: LilaCallArg,
        paramType: LilaType?,
        pushPartial: Bool
    ) throws -> IRReg {
        func recordTempOrPush(_ reg: IRReg, needsDrop: Bool) {
            guard needsDrop else { return }
            if pushPartial {
                pushPartialTemp(reg, needsDrop: true)
            } else {
                recordTemp(reg, needsDrop: true)
            }
        }

        func forwardExistingPointer(
            rawReg: IRReg,
            rawType: IRType,
            paramKind: LilaPointerKind,
            paramPt: LilaType
        ) -> IRReg {
            let (valReg, valType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: paramPt.isPointer)
            let (convReg, _) = emitConvertPointer(src: valReg, pointeeIR: valType, kind: paramKind)
            if paramKind.isLocal && !Self.isAddressableExpr(arg.expr) {
                recordTempOrPush(valReg, needsDrop: needsDropForIRType(valType))
            } else if !Self.isAddressableExpr(arg.expr) {
                pushPartialTemp(convReg, needsDrop: paramKind.isSingle)
            }
            return convReg
        }

        if let paramType, case .pointer(let paramKind, let paramPt) = paramType, !paramKind.isSync {
            if paramKind.isLocal && paramPt.isPointer && arg.marker != .take {
                if Self.isAddressableExpr(arg.expr) {
                    if case .pointer(_, let inner) = exprLilaType(arg.expr), inner.isPointer {
                        let (rawReg, rawType) = try lowerExpr(arg.expr)
                        let pointeeIR: IRType = if case .pointer(_, let pt) = rawType { pt } else { rawType }
                        return emitConvertPointer(src: rawReg, pointeeIR: pointeeIR, kind: paramKind).0
                    }
                    let (refReg, targetIR, _) = try resolveMutableRefTyped(arg.expr, allowShallowPointerDeref: false)
                    return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: targetIR, kind: paramKind).0
                }
                let (rawReg, rawType) = try lowerExpr(arg.expr)
                if case .pointer(_, let innerIR) = rawType, case .pointer = innerIR {
                    return emitConvertPointer(src: rawReg, pointeeIR: innerIR, kind: paramKind).0
                }
                recordTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType))
                return emitMakeLocalPtrFromValue(reg: rawReg, irType: rawType, kind: paramKind).0
            } else if arg.marker == .mut {
                // Direct in-place mutable reference!
                if isPointerTypedExpr(arg.expr) {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    let (valReg, valType) = emitUnwrapDoublePtr(rawReg, rawType, paramPointeeIsPointer: paramPt.isPointer)
                    let (convReg, _) = emitConvertPointer(src: valReg, pointeeIR: valType, kind: paramKind)
                    if !Self.isAddressableExpr(arg.expr) && paramKind.isSingle {
                        pushPartialTemp(convReg, needsDrop: true)
                    }
                    return convReg
                } else {
                    let refReg = try resolveMutableRef(arg.expr)
                    return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: .any, kind: paramKind).0
                }
            } else if arg.marker == .take {
                let (valReg, valType) = try lowerExpr(arg.expr)
                let finalReg: IRReg
                if case .pointer = valType {
                    finalReg = emitConvertPointer(src: valReg, pointeeIR: valType, kind: paramKind).0
                } else {
                    let boxReg = allocReg(type: .pointer(paramKind, valType))
                    emit(.allocPointer(dst: boxReg, kind: paramKind, src: valReg))
                    finalReg = boxReg
                }
                pushPartialTemp(finalReg, needsDrop: paramKind.isSingle)
                return finalReg
            } else {
                // Read-only / unmarked pointer parameter
                if isPointerTypedExpr(arg.expr) {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    return forwardExistingPointer(rawReg: rawReg, rawType: rawType, paramKind: paramKind, paramPt: paramPt)
                } else if paramKind.isLocal && Self.isAddressableExpr(arg.expr) {
                    let refReg = try resolveMutableRef(arg.expr)
                    return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: .any, kind: paramKind).0
                } else {
                    let (rawReg, rawType) = try lowerExpr(arg.expr)
                    if case .pointer = rawType {
                        return forwardExistingPointer(rawReg: rawReg, rawType: rawType, paramKind: paramKind, paramPt: paramPt)
                    }
                    let boxReg = allocReg(type: .pointer(paramKind, rawType))
                    emit(.allocPointer(dst: boxReg, kind: paramKind, src: rawReg))
                    if !Self.isAddressableExpr(arg.expr) {
                        recordTempOrPush(rawReg, needsDrop: needsDropForIRType(rawType))
                    }
                    if paramKind.isSingle {
                        pushPartialTemp(boxReg, needsDrop: true)
                    }
                    return boxReg
                }
            }
        } else {
            let (valReg, valType) = try lowerExpr(arg.expr)
            if !Self.isAddressableExpr(arg.expr) && needsDropForIRType(valType) {
                recordTempOrPush(valReg, needsDrop: true)
            }
            return valReg
        }
    }

    func lowerCallArgs(_ args: [LilaCallArg], paramTypes: [LilaType]?) throws -> [IRReg] {
        let savedPartial = activePartialTemps.count
        var result: [IRReg] = []
        result.reserveCapacity(args.count)

        for (i, arg) in args.enumerated() {
            let paramType = (paramTypes != nil && i < paramTypes!.count) ? paramTypes![i] : nil
            result.append(try lowerArgValue(arg, paramType: paramType, pushPartial: false))
        }

        popPartialTemps(downTo: savedPartial)
        return result
    }

    func lowerStructConstructorArgs(_ args: [LilaCallArg], fields: [IRStructFieldLayout]) throws -> [IRReg] {
        let ordered = try orderNamedOrPositionalArgs(
            args,
            items: fields,
            name: \.name,
            type: \.type,
            unknownLabelError: { "unknown struct field label '\($0)'" }
        )
        return try ordered.enumerated().map { idx, r in
            guard let r else {
                throw LilaIRLowererError.unsupportedConstruct("missing struct field '\(fields[idx].name)'")
            }
            return r
        }
    }

    func lowerObjectInstantiation(oid: IRTypeID, args: [LilaCallArg], recordIfTemp: Bool) throws -> (reg: IRReg, irType: IRType) {
        let obj = lowerer.module.objects[oid]
        let objIRType: IRType = obj.isSynchronized ? .syncObjectType(oid) : .objectType(oid)

        if let initFuncID = obj.initFunc {
            var initFieldRegs: [IRReg] = []
            if obj.isIsolated {
                // Arguments are evaluated in caller's active region before entering the new region.
                let argRegs = try lowerCallArgs(args, paramTypes: obj.initParams.map(\.type))
                for _ in obj.fields {
                    initFieldRegs.append(emitConst(.uninitialized, type: .any))
                }
                let objReg = allocReg(type: objIRType)
                emit(.constructIsolatedObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                let selfRef = allocReg(type: .ref(objIRType))
                emit(.refLocal(dst: selfRef, target: objReg))
                emit(.pushRegion(obj: selfRef))
                emitIsolatedDefaultFills(fields: obj.fields, selfRef: selfRef) { _ in true }
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
                emit(.popRegion)
                if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
                return (objReg, objIRType)
            }
            for f in obj.fields {
                if let defFn = f.defaultFunc {
                    let r = allocReg(type: f.irType)
                    emit(.callDirect(dst: r, funcID: defFn, args: []))
                    initFieldRegs.append(r)
                } else {
                    initFieldRegs.append(emitConst(.uninitialized, type: .any))
                }
            }
            let argRegs = try lowerCallArgs(args, paramTypes: obj.initParams.map(\.type))
            let objReg = allocReg(type: objIRType)
            if obj.isSynchronized {
                emit(.constructSyncObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                emit(.lockMonitor(syncObj: objReg))
                heldMonitors.append(objReg)
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [objReg] + argRegs))
                heldMonitors.removeLast()
                emit(.unlockMonitor(syncObj: objReg))
            } else {
                emit(.constructObject(dst: objReg, typeID: oid, fields: initFieldRegs))
                let selfRef = allocReg(type: .ref(objIRType))
                emit(.refLocal(dst: selfRef, target: objReg))
                let dummyRet = allocReg(type: .void)
                emit(.callDirect(dst: dummyRet, funcID: initFuncID, args: [selfRef] + argRegs))
            }
            if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
            return (objReg, objIRType)
        } else {
            // Memberwise construction: evaluate args left-to-right, then fill defaults for omitted fields
            let ordered = try orderNamedOrPositionalArgs(
                args,
                items: obj.fields,
                name: \.name,
                type: \.type,
                unknownLabelError: { "unknown object field label '\($0)'" }
            )
            if obj.isIsolated {
                var needsDefaultFill = false
                let initialFields = try ordered.enumerated().map { idx, r -> IRReg in
                    if let r { return r }
                    guard obj.fields[idx].defaultFunc != nil else {
                        throw LilaIRLowererError.unsupportedConstruct("missing field '\(obj.fields[idx].name)' in constructor for '\(obj.name)'")
                    }
                    needsDefaultFill = true
                    return emitConst(.uninitialized, type: .any)
                }
                let objReg = allocReg(type: objIRType)
                emit(.constructIsolatedObject(dst: objReg, typeID: oid, fields: initialFields))
                if needsDefaultFill {
                    let selfRef = allocReg(type: .ref(objIRType))
                    emit(.refLocal(dst: selfRef, target: objReg))
                    emit(.pushRegion(obj: selfRef))
                    emitIsolatedDefaultFills(fields: obj.fields, selfRef: selfRef) { ordered[$0] == nil }
                    emit(.popRegion)
                }
                if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
                return (objReg, objIRType)
            }
            let finalFields = try ordered.enumerated().map { idx, r -> IRReg in
                if let r { return r }
                if let defFn = obj.fields[idx].defaultFunc {
                    let defReg = allocReg(type: obj.fields[idx].irType)
                    emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                    return defReg
                }
                throw LilaIRLowererError.unsupportedConstruct("missing field '\(obj.fields[idx].name)' in constructor for '\(obj.name)'")
            }
            let objReg = allocReg(type: objIRType)
            if obj.isSynchronized {
                emit(.constructSyncObject(dst: objReg, typeID: oid, fields: finalFields))
            } else {
                emit(.constructObject(dst: objReg, typeID: oid, fields: finalFields))
            }
            if recordIfTemp && obj.needsDrop { recordTemp(objReg, needsDrop: true) }
            return (objReg, objIRType)
        }
    }

    // MARK: - In-Place Mutable Reference (`Ref`) Resolution

    func resolveMutableRef(_ expr: LilaExpr) throws -> IRReg {
        let (refReg, _, _) = try resolveMutableRefTyped(expr)
        return refReg
    }

    func resolveMemberRef(target: LilaExpr, member: String) throws -> (refReg: IRReg, fieldLilaType: LilaType?) {
        let (baseRef, baseIRType, _) = try resolveMutableRefTypedForContainer(target)
        let fieldInfo = try lookupAggregateField(
            in: baseIRType,
            member: member,
            nonAggregateError: "member ref on non-aggregate type \(baseIRType.displayName)"
        )
        let dst = allocReg(type: .ref(fieldInfo.layout.irType))
        emit(.refField(dst: dst, baseRef: baseRef, fieldIndex: fieldInfo.index, autoDerefPointer: false))
        return (dst, fieldInfo.layout.type)
    }

    func resolveMutableRefTyped(
        _ expr: LilaExpr,
        allowShallowPointerDeref: Bool = true
    ) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        switch expr {
        case .selfRef:
            guard let selfReg, let selfContext else {
                throw LilaIRLowererError.unsupportedConstruct("'self' outside object/struct")
            }
            switch selfContext.target {
            case .object(let oid):
                let obj = lowerer.module.objects[oid]
                let selfIRType: IRType = obj.isSynchronized ? .syncObjectType(oid) : .objectType(oid)
                if obj.isSynchronized || selfContext.mode == .readOnly {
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

        case .variable(let name):
            if let v = lookupVar(name) {
                if allowShallowPointerDeref, case .pointer(_, var pointeeIR) = v.irType {
                    var ptrValReg = emitLoadVar(v)
                    var ptrLila = v.lilaType.pointeeType
                    while case .pointer(_, let innerPt) = pointeeIR {
                        let deref = allocReg(type: pointeeIR)
                        emit(.derefPointer(dst: deref, ptr: ptrValReg))
                        ptrValReg = deref
                        pointeeIR = innerPt
                        ptrLila = ptrLila?.pointeeType
                    }
                    let refReg = allocReg(type: .ref(pointeeIR))
                    emit(.refPointer(dst: refReg, ptr: ptrValReg))
                    return (refReg, pointeeIR, ptrLila)
                }
                if v.isCaptured {
                    let refReg = allocReg(type: .ref(v.irType))
                    emit(.refCell(dst: refReg, cell: v.reg))
                    return (refReg, v.irType, v.lilaType)
                }
                let refReg = allocReg(type: .ref(v.irType))
                emit(.refLocal(dst: refReg, target: v.reg))
                return (refReg, v.irType, v.lilaType)
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                if allowShallowPointerDeref, case .pointer(_, let pointeeIR) = g.irType {
                    let ptrValReg = allocReg(type: g.irType)
                    emit(.loadGlobal(dst: ptrValReg, globalID: gid))
                    let refReg = allocReg(type: .ref(pointeeIR))
                    emit(.refPointer(dst: refReg, ptr: ptrValReg))
                    return (refReg, pointeeIR, g.type.pointeeType)
                }
                let refReg = allocReg(type: .ref(g.irType))
                emit(.refGlobal(dst: refReg, globalID: gid))
                return (refReg, g.irType, g.type)
            }
            throw LilaIRLowererError.unsupportedConstruct("undefined variable '\(name)' in mutable ref")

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

        default:
            if isPointerTypedExpr(expr) {
                let (rawPtrReg, rawPtrIR) = try lowerExpr(expr, recordIfTemp: true)
                var curReg = rawPtrReg
                var curIR = rawPtrIR
                while case .pointer(_, let inner) = curIR, case .pointer = inner {
                    let deref = allocReg(type: inner)
                    emit(.derefPointer(dst: deref, ptr: curReg))
                    curReg = deref
                    curIR = inner
                }
                guard case .pointer(_, let pointeeIR) = curIR else {
                    throw LilaIRLowererError.unsupportedConstruct("expected pointer in mutable ref")
                }
                let refReg = allocReg(type: .ref(pointeeIR))
                emit(.refPointer(dst: refReg, ptr: curReg))
                return (refReg, pointeeIR, exprLilaType(expr)?.pointeeType)
            }
            throw LilaIRLowererError.unsupportedConstruct("cannot take mutable reference to non-addressable expression")
        }
    }

    func resolveMutableRefTypedForContainer(_ expr: LilaExpr) throws -> (refReg: IRReg, targetIRType: IRType, targetLilaType: LilaType?) {
        if Self.isAddressableExpr(expr) {
            return try resolveMutableRefTyped(expr, allowShallowPointerDeref: true)
        }
        let (valReg, valType) = try lowerExpr(expr, recordIfTemp: true)
        if case .pointer(_, let pointeeIR) = valType {
            let refReg = allocReg(type: .ref(pointeeIR))
            emit(.refPointer(dst: refReg, ptr: valReg))
            return (refReg, pointeeIR, nil)
        }
        let refReg = allocReg(type: .ref(valType))
        emit(.refLocal(dst: refReg, target: valReg))
        return (refReg, valType, nil)
    }

    // MARK: - Helpers

    static func isAddressableExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .variable, .selfRef:
            return true
        case .memberAccess(let inner, _):
            return isAddressableExpr(inner)
        default:
            return false
        }
    }

    func exprLilaType(_ expr: LilaExpr) -> LilaType? {
        switch expr {
        case .variable(let name):
            if let v = lookupVar(name) { return v.lilaType }
            if let gid = lowerer.module.globalIDByName[name] { return lowerer.module.globals[gid].type }
            return nil
        case .selfRef:
            switch selfContext?.target {
            case .struct(let sid): return .custom(lowerer.module.structs[sid].name)
            case .object(let oid): return .custom(lowerer.module.objects[oid].name)
            case .union(let uid): return .custom(lowerer.module.unions[uid].name)
            case nil: return nil
            }
        case .memberAccess(let inner, let member):
            guard var target = exprLilaType(inner) else { return nil }
            while let pt = target.pointeeType { target = pt }
            if case .localComposite(let innerLocal) = target { target = innerLocal }
            if case .custom(let typeName) = target {
                if let oid = lowerer.module.objectIDByName[typeName],
                   let idx = lowerer.module.objects[oid].fieldIndex(named: member) {
                    return lowerer.module.objects[oid].fields[idx].type
                }
                if let sid = lowerer.module.structIDByName[typeName],
                   let idx = lowerer.module.structs[sid].fieldIndex(named: member) {
                    return lowerer.module.structs[sid].fields[idx].type
                }
            }
            return nil
        case .intrinsicCall(let name, let typeArgs, _):
            guard let elem = typeArgs.first else { return nil }
            switch name {
            case "__bufAt":
                return .pointer(.local(isMutable: false), elem)
            case "__bufAtMut":
                return .pointer(.local(isMutable: true), elem)
            case "__bufMutDup":
                return .pointer(.local(isMutable: true), .buffer(elem))
            case "__bufEmpty":
                return .pointer(.local(isMutable: false), .buffer(elem))
            default:
                return nil
            }
        case .call(let name, _):
            if let fid = lowerer.module.funcIDByName[name] {
                return lowerer.module.functions[fid].returnType
            }
            return nil
        case .methodCall(let targetExpr, let methodName, _):
            guard var target = exprLilaType(targetExpr) else { return nil }
            while let pt = target.pointeeType { target = pt }
            if case .localComposite(let innerLocal) = target { target = innerLocal }
            if case .custom(let typeName) = target {
                if let oid = lowerer.module.objectIDByName[typeName],
                   let methodEntry = lowerer.module.objects[oid].methods[methodName] {
                    return methodEntry.returnType
                }
                if let uid = lowerer.module.unionIDByName[typeName],
                   let methodEntry = lowerer.module.unions[uid].methods[methodName] {
                    return methodEntry.returnType
                }
            }
            return nil
        case .allocPointer(let kind, _), .convertPointer(let kind, _):
            return .pointer(kind, .void)
        default:
            return nil
        }
    }

    func isPointerTypedExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .allocPointer, .convertPointer:
            return true
        default:
            return exprLilaType(expr)?.isPointer ?? false
        }
    }

    func needsDropForIRType(_ irType: IRType) -> Bool {
        switch irType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .function, .reflectDescriptor, .invocationInfo, .ref, .captureCell, .syncObjectType:
            return false
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle:
            return true
        case .buffer(let elem):
            return needsDropForIRType(elem)
        case .structType(let sid):
            return lowerer.module.structs[sid].needsDrop
        case .objectType(let oid):
            return lowerer.module.objects[oid].needsDrop
        case .unionType(let uid):
            return lowerer.module.unions[uid].needsDrop
        case .any:
            return true
        }
    }

    func inferFunctionSignature(of expr: LilaExpr) -> (params: [LilaType], ret: LilaType)? {
        switch expr {
        case .loweredClosure(_, _, _, let params, let ret, _):
            return (params.map(\.type), ret)
        case .allocPointer(_, let inner), .convertPointer(_, let inner), .take(let inner), .mutBorrow(let inner):
            return inferFunctionSignature(of: inner)
        case .functionRef(let canon):
            if let fid = lowerer.module.funcIDByName[canon] {
                let fn = lowerer.module.functions[fid]
                return (fn.params.map(\.lilaType), fn.returnType)
            }
            return nil
        case .variable(let name):
            if let nested = lookupNestedFunc(name) {
                let fn = lowerer.module.functions[nested.funcID]
                return (fn.params.map(\.lilaType), fn.returnType)
            }
            if let v = lookupVar(name) {
                let base = v.lilaType.pointeeType ?? v.lilaType
                if case .function(let pTypes, let rType, _, _) = base {
                    return (pTypes, rType)
                }
            }
            if let gid = lowerer.module.globalIDByName[name] {
                let g = lowerer.module.globals[gid]
                let base = g.type.pointeeType ?? g.type
                if case .function(let pTypes, let rType, _, _) = base {
                    return (pTypes, rType)
                }
            }
            return nil
        default:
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
        case .structType(let sid): return .custom(lowerer.module.structs[sid].name)
        case .objectType(let oid), .syncObjectType(let oid): return .custom(lowerer.module.objects[oid].name)
        case .unionType(let uid): return .custom(lowerer.module.unions[uid].name)
        case .buffer(let e): return .buffer(inferLilaType(from: e))
        case .pointer(let k, let p): return .pointer(k, inferLilaType(from: p))
        case .function: return .function(params: [], returnType: .void)
        case .invocation: return .invocation(returnType: .void)
        case .threadHandle: return .threadHandle(returnType: .void)
        case .reflectDescriptor(let r): return .reflectDescriptor(r)
        case .invocationInfo, .ref, .captureCell, .any: return .void
        }
    }

    func typedOneConstant(for irType: IRType) -> IRConst {
        switch irType {
        case .int8: return .int8(1)
        case .int16: return .int16(1)
        case .int32: return .int32(1)
        case .int64: return .int64(1)
        case .uint8: return .uint8(1)
        case .uint16: return .uint16(1)
        case .uint32: return .uint32(1)
        case .uint64: return .uint64(1)
        default: return .int64(1)
        }
    }

    // MARK: - Pointer & Aggregate Lowering Utilities

    func emitMakeLocalPtrFromRef(refReg: IRReg, pointeeIR: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let ptrIR: IRType = .pointer(kind, pointeeIR)
        let ptrReg = allocReg(type: ptrIR)
        emit(.makeLocalPtrFromRef(dst: ptrReg, kind: kind, ref: refReg))
        return (ptrReg, ptrIR)
    }

    func emitMakeLocalPtrFromValue(reg: IRReg, irType: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let refReg = allocReg(type: .ref(irType))
        emit(.refLocal(dst: refReg, target: reg))
        return emitMakeLocalPtrFromRef(refReg: refReg, pointeeIR: irType, kind: kind)
    }

    func emitConvertPointer(src: IRReg, pointeeIR: IRType, kind: LilaPointerKind) -> (IRReg, IRType) {
        let ptrIR: IRType = .pointer(kind, pointeeIR)
        let convReg = allocReg(type: ptrIR)
        emit(.convertPointer(dst: convReg, kind: kind, src: src))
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
            return (fIdx, (f.type, f.irType))
        case .objectType(let oid), .syncObjectType(let oid):
            let obj = lowerer.module.objects[oid]
            guard let fIdx = obj.fieldIndex(named: member) else {
                throw LilaIRLowererError.unsupportedConstruct("unknown object field '\(member)' on '\(obj.name)'")
            }
            let f = obj.fields[fIdx]
            return (fIdx, (f.type, f.irType))
        default:
            throw LilaIRLowererError.unsupportedConstruct(nonAggregateError)
        }
    }

    private func orderNamedOrPositionalArgs<Field>(
        _ args: [LilaCallArg],
        items: [Field],
        name: (Field) -> String,
        type: (Field) -> LilaType,
        unknownLabelError: (String) -> String
    ) throws -> [IRReg?] {
        let savedPartial = activePartialTemps.count
        var ordered = Array<IRReg?>(repeating: nil, count: items.count)
        let hasLabels = args.contains { $0.label != nil }
        for (i, arg) in args.enumerated() {
            let fIdx: Int
            if hasLabels {
                guard let label = arg.label, let idx = items.firstIndex(where: { name($0) == label }) else {
                    throw LilaIRLowererError.unsupportedConstruct(unknownLabelError(arg.label ?? ""))
                }
                fIdx = idx
            } else {
                fIdx = i
            }
            ordered[fIdx] = try lowerArgValue(arg, paramType: type(items[fIdx]), pushPartial: true)
        }
        popPartialTemps(downTo: savedPartial)
        return ordered
    }

    private func emitIsolatedDefaultFills(
        fields: [IRObjectFieldLayout],
        selfRef: IRReg,
        shouldFill: (Int) -> Bool
    ) {
        for (fIdx, f) in fields.enumerated() where shouldFill(fIdx) {
            if let defFn = f.defaultFunc {
                let defReg = allocReg(type: f.irType)
                emit(.callDirect(dst: defReg, funcID: defFn, args: []))
                let fRef = allocReg(type: .ref(f.irType))
                emit(.refField(dst: fRef, baseRef: selfRef, fieldIndex: fIdx, autoDerefPointer: false))
                emit(.storeRef(ref: fRef, src: defReg, dropOld: false))
            }
        }
    }

    private static func extractCallableSignature(from type: LilaType) -> (params: [LilaType]?, ret: LilaType) {
        if case .function(let pTypes, let rType, _, _) = (type.pointeeType ?? type) {
            return (pTypes, rType)
        }
        return (nil, .void)
    }
}
