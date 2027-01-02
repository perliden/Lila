// CIntrinsicEmitter.swift
//
// Exhaustive C11 code emission for all `IRIntrinsic` operations (buffer ops,
// Unicode strings, float parsing, math, SplitMix64 PRNG, console I/O, POSIX
// fs/env/time/random, invocations, threads, and std.channels).

import Foundation

final class CIntrinsicEmitter {
    private let ctx: CBackendContext
    private let freshTmp: () -> String
    private let emitAssign: (_ dst: IRReg, _ expr: String, _ type: IRType, _ retainNew: Bool, _ lines: inout [String]) -> Void
    private(set) var helperDecls: [String] = []
    private var parallelHelperCounter: Int = 0

    init(
        context: CBackendContext,
        freshTmp: @escaping () -> String,
        emitAssign: @escaping (_ dst: IRReg, _ expr: String, _ type: IRType, _ retainNew: Bool, _ lines: inout [String]) -> Void
    ) {
        self.ctx = context
        self.freshTmp = freshTmp
        self.emitAssign = emitAssign
    }

    private func localType(_ reg: IRReg, in fn: IRFunction) -> IRType {
        guard fn.locals.indices.contains(reg) else { return .void }
        return fn.locals[reg].type
    }

    private func unwrapIfLocalPtr(reg: IRReg, in fn: IRFunction) -> (expr: String, valueType: IRType) {
        let ty = localType(reg, in: fn)
        if case .pointer(.local, let pointee) = ty {
            return ("*\(ctx.regName(reg))", pointee)
        }
        return (ctx.regName(reg), ty)
    }

    private func bufferPtrAddrExpr(reg: IRReg, in fn: IRFunction) -> String {
        let ty = localType(reg, in: fn)
        let r = ctx.regName(reg)
        if case .pointer(let kind, .buffer) = ty {
            switch kind {
            case .local:
                return r
            case .single, .multiple(isMutable: false):
                return "&(\(r)->value)"
            case .multiple(isMutable: true):
                return "(lila_region_check_alive(&(\(r)->header)), &(\(r)->value))"
            case .sync:
                return r
            }
        }
        if case .ref(.buffer) = ty {
            return r
        }
        return "&\(r)"
    }

    private func channelEndpointExpr(reg: IRReg, in fn: IRFunction) throws -> String {
        let ty = localType(reg, in: fn)
        let r = ctx.regName(reg)
        switch ty {
        case .channelHandle:
            return r
        case .pointer(let kind, .channelHandle):
            switch kind {
            case .local:
                return "(\(r) ? *\(r) : NULL)"
            case .single, .multiple(isMutable: false):
                return "(\(r) ? \(r)->value : NULL)"
            case .multiple(isMutable: true):
                return "((\(r) && \(r)->header.alive) ? \(r)->value : NULL)"
            case .sync:
                return "NULL"
            }
        case .pointer(let kind, .objectType(let oid)):
            guard ctx.module.objects.indices.contains(oid) else {
                throw LilaCBackendError.unsupportedConstruct("invalid channel endpoint object id \(oid)")
            }
            let obj = ctx.module.objects[oid]
            let handleIdx = obj.fieldRoles.handle
                ?? obj.fields.firstIndex(where: {
                    if case .channelHandle = $0.irType { return true }
                    return false
                })
            guard let hIdx = handleIdx else {
                throw LilaCBackendError.unsupportedConstruct("channel endpoint object '\(obj.name)' missing handle field")
            }
            switch kind {
            case .local:
                return "(\(r) ? \(r)->f\(hIdx) : NULL)"
            case .single, .multiple(isMutable: false):
                return "((\(r) && !\(r)->header.cleaned_up) ? \(r)->value.f\(hIdx) : NULL)"
            case .multiple(isMutable: true):
                return "((\(r) && \(r)->header.alive) ? \(r)->value.f\(hIdx) : NULL)"
            case .sync:
                return "NULL"
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            throw LilaCBackendError.unsupportedConstruct("expected channel endpoint handle, got '\(ty.displayName)'")
        }
    }

    private func channelElemType(fromEndpoint reg: IRReg, in fn: IRFunction) -> IRType {
        let ty = localType(reg, in: fn)
        switch ty {
        case .channelHandle(let elem), .pointer(_, .channelHandle(let elem)):
            return elem
        case .pipeControlHandle, .pendingHandle:
            return .void
        case .pointer(_, .objectType(let oid)):
            if ctx.module.objects.indices.contains(oid) {
                let obj = ctx.module.objects[oid]
                if let hIdx = obj.fieldRoles.handle,
                   obj.fields.indices.contains(hIdx),
                   case .channelHandle(let elem) = obj.fields[hIdx].irType {
                    return elem
                }
                for f in obj.fields {
                    if case .channelHandle(let elem) = f.irType { return elem }
                }
            }
            return .void
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            return .void
        }
    }

    private func isBufferPointerArg(_ reg: IRReg, in fn: IRFunction) -> Bool {
        let ty = localType(reg, in: fn)
        switch ty {
        case .pointer(_, .buffer), .ref(.buffer): return true
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure,
             .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            return false
        }
    }

    func emit(
        dst: IRReg,
        op: IRIntrinsic,
        args: [IRReg],
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let d = ctx.regName(dst)
        let dstType = localType(dst, in: fn)

        switch op {
        // MARK: Traps, Debug, Format, Compare, Hash
        case .trap:
            let arg = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            lines.append("    lila_panic(\(arg) ? \(arg)->data : \"trap\");")
        case .debugPrintln:
            let arg = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            lines.append("    lila_io_write_err_line(\(arg));")
        case .debugNoOp:
            break
        case .formatValue:
            let argType = localType(args[0], in: fn)
            ctx.requestFmtHelper(for: argType)
            let expr = "lila_fmt_\(ctx.typeKey(for: argType))(\(ctx.regName(args[0])))"
            emitAssign(dst, expr, .string, false, &lines)
        case .floatToString:
            let arg = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            emitAssign(dst, "lila_fmt_f64(\(arg))", .string, false, &lines)
        case .builtinCompare:
            let l = unwrapIfLocalPtr(reg: args[0], in: fn)
            let r = unwrapIfLocalPtr(reg: args[1], in: fn)
            let expr: String
            if l.valueType == .string {
                expr = "lila_string_cmp(\(l.expr), \(r.expr))"
            } else if l.valueType == .bool {
                expr = "lila_cmp_bool(\(l.expr), \(r.expr))"
            } else if let sfx = ctx.numericSuffix(for: l.valueType) {
                expr = "lila_cmp_\(sfx)(\(l.expr), \(r.expr))"
            } else {
                throw LilaCBackendError.unsupportedConstruct("builtinCompare on '\(l.valueType.displayName)'")
            }
            lines.append("    \(d) = \(expr);")
        case .builtinHash:
            let v = unwrapIfLocalPtr(reg: args[0], in: fn)
            let expr: String
            if v.valueType == .string {
                expr = "lila_hash_str(\(v.expr))"
            } else if v.valueType == .bool {
                expr = "lila_hash_bool(\(v.expr))"
            } else if let sfx = ctx.numericSuffix(for: v.valueType) {
                expr = "lila_hash_\(sfx)(\(v.expr))"
            } else {
                throw LilaCBackendError.unsupportedConstruct("builtinHash on '\(v.valueType.displayName)'")
            }
            lines.append("    \(d) = \(expr);")

        // MARK: Buffer Intrinsics (Atomic RC + COW)
        case .bufAlloc:
            guard case .buffer(let elem) = dstType else {
                throw LilaCBackendError.unsupportedConstruct("bufAlloc destination is not a buffer")
            }
            let eKey = ctx.typeKey(for: elem)
            let eCT = ctx.cTypeName(for: elem)
            let retainFn = ctx.isCManagedRC(elem) ? "lila_retain_void_\(eKey)" : "NULL"
            let dropFn = (ctx.module.typeNeedsDrop(elem) || ctx.needsCRelease(elem) || CBackendContext.isInvocationOrThreadHandle(elem)) ? "lila_drop_void_\(eKey)" : "NULL"
            let traceFn = ctx.mayReachRegionSlot(elem) ? "lila_trace_\(eKey)" : "NULL"
            let cap = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            emitAssign(dst, "lila_buffer_alloc(\(cap), sizeof(\(eCT)), \(retainFn), \(dropFn), \(traceFn))", dstType, false, &lines)

        case .bufGet:
            let buf = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let eCT = ctx.cTypeName(for: dstType)
            let expr = "(*(\(eCT)*)lila_buffer_get_ptr(\(buf), \(idx)))"
            emitAssign(dst, expr, dstType, true, &lines)

        case .bufSetMut:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let valType = localType(args[2], in: fn)
            let retainNew = ctx.isCManagedRC(valType) ? "true" : "false"
            lines.append("    lila_buffer_set_mut(\(bufPtr), \(idx), &\(ctx.regName(args[2])), \(retainNew));")

        case .bufSet:
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let valType = localType(args[2], in: fn)
            let retainNew = ctx.isCManagedRC(valType) ? "true" : "false"
            if isBufferPointerArg(args[0], in: fn) {
                let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
                lines.append("    lila_buffer_set_mut(\(bufPtr), \(idx), &\(ctx.regName(args[2])), \(retainNew));")
            } else {
                let buf = ctx.regName(args[0])
                emitAssign(dst, "lila_buffer_set_val(\(buf), \(idx), &\(ctx.regName(args[2])), \(retainNew))", dstType, false, &lines)
            }

        case .bufClear:
            let buf = ctx.regName(args[0])
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            emitAssign(dst, "lila_buffer_clear_val(\(buf), \(idx))", dstType, false, &lines)

        case .bufClearMut:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            lines.append("    lila_buffer_clear_mut(\(bufPtr), \(idx));")

        case .bufLen:
            let buf = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            lines.append("    \(d) = lila_buffer_len(\(buf));")

        case .bufAt:
            let buf = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let ct = ctx.cTypeName(for: dstType)
            lines.append("    \(d) = (\(ct))lila_buffer_get_ptr(\(buf), \(idx));")

        case .bufAtMut:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let ct = ctx.cTypeName(for: dstType)
            lines.append("    \(d) = (\(ct))lila_buffer_at_mut_ptr(\(bufPtr), \(idx));")

        case .bufSwap:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let i = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let j = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    lila_buffer_swap(\(bufPtr), \(i), \(j));")

        case .bufResize:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let len = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let newCap = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    lila_buffer_resize(\(bufPtr), \(len), \(newCap));")

        case .bufTake:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let tmp = freshTmp()
            let ct = ctx.cTypeName(for: dstType)
            lines.append("    \(ct) \(tmp) = \(ctx.zeroExpr(for: dstType));")
            lines.append("    lila_buffer_take(\(bufPtr), \(idx), &\(tmp));")
            emitAssign(dst, tmp, dstType, false, &lines)

        case .bufShiftRight:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let fromIdx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let len = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    lila_buffer_shift_right(\(bufPtr), \(fromIdx), \(len));")

        case .bufShiftLeft:
            let bufPtr = bufferPtrAddrExpr(reg: args[0], in: fn)
            let fromIdx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let len = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    lila_buffer_shift_left(\(bufPtr), \(fromIdx), \(len));")

        case .bufMutDup:
            lines.append("    \(d) = lila_buffer_mut_dup(\(ctx.regName(args[0])));")

        case .bufEmpty:
            lines.append("    \(d) = lila_buffer_empty_ref();")

        case .bufEmptyVal:
            emitAssign(dst, "lila_buffer_empty()", dstType, false, &lines)

        case .moveRootEmpty:
            emitAssign(dst, "lila_buffer_empty()", dstType, false, &lines)

        case .moveRootDetach:
            let (arrPtr, obj) = try pipeArrayObjAddr(reg: args[0], in: fn)
            guard let sIdx = obj.fieldIndex(named: "storage"),
                  let lIdx = obj.fieldIndex(named: "len"),
                  let cIdx = obj.fieldIndex(named: "cap") else {
                throw LilaCBackendError.unsupportedConstruct("Array object '\(obj.name)' missing storage/len/cap fields")
            }
            guard case .moveRoot(let elem) = dstType else {
                throw LilaCBackendError.unsupportedConstruct("moveRootDetach destination is not a move root")
            }
            let eKey = ctx.typeKey(for: elem)
            let eCT = ctx.cTypeName(for: elem)
            let retainFn = ctx.isCManagedRC(elem) ? "lila_retain_void_\(eKey)" : "NULL"
            let dropFn = (ctx.module.typeNeedsDrop(elem) || ctx.needsCRelease(elem) || CBackendContext.isInvocationOrThreadHandle(elem)) ? "lila_drop_void_\(eKey)" : "NULL"
            let traceFn = ctx.mayReachRegionSlot(elem) ? "lila_trace_\(eKey)" : "NULL"
            let replacement = freshTmp()
            let tmp = freshTmp()
            lines.append("    LilaBuffer* \(replacement) = lila_buffer_alloc(0, sizeof(\(eCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("    LilaBuffer* \(tmp) = lila_move_root_detach(&(\(arrPtr))->f\(sIdx), &(\(arrPtr))->f\(lIdx), &(\(arrPtr))->f\(cIdx), \(replacement));")
            emitAssign(dst, tmp, dstType, false, &lines)

        case .moveRootTake:
            let root = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let tmp = freshTmp()
            let ct = ctx.cTypeName(for: dstType)
            lines.append("    \(ct) \(tmp) = \(ctx.zeroExpr(for: dstType));")
            lines.append("    lila_move_root_take(\(root), \(idx), &\(tmp));")
            emitAssign(dst, tmp, dstType, false, &lines)

        case .moveRootClear:
            let root = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            lines.append("    lila_move_root_clear(\(root), \(idx));")

        case .moveRootAt:
            let root = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let idx = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let ct = ctx.cTypeName(for: dstType)
            lines.append("    \(d) = (\(ct))lila_move_root_at(\(root), \(idx));")

        // MARK: Invocations & Threads
        case .executeInvocation:
            let invBox = ctx.regName(args[0])
            let invTmp = freshTmp()
            lines.append("    if (!\(invBox) || \(invBox)->header.cleaned_up || !\(invBox)->value) lila_panic(\"invocation has already been consumed\");")
            lines.append("    LilaInvocation* \(invTmp) = (LilaInvocation*)\(invBox)->value;")
            lines.append("    \(invBox)->value = NULL;")
            lines.append("    \(invBox)->header.cleaned_up = 1;")
            if dstType == .void {
                lines.append("    lila_invocation_execute(\(invTmp), NULL);")
            } else {
                let resTmp = freshTmp()
                lines.append("    \(ctx.cTypeName(for: dstType)) \(resTmp) = \(ctx.zeroExpr(for: dstType));")
                lines.append("    lila_invocation_execute(\(invTmp), &\(resTmp));")
                emitAssign(dst, resTmp, dstType, false, &lines)
            }
            lines.append("    lila_invocation_drop(\(invTmp));")

        case .spawnUnchecked:
            let thrTmp = freshTmp()
            let boxTmp = freshTmp()
            if case .pointer(_, .invocation) = localType(args[0], in: fn) {
                let invBox = ctx.regName(args[0])
                let invTmp = freshTmp()
                lines.append("    if (!\(invBox) || \(invBox)->header.cleaned_up || !\(invBox)->value) lila_panic(\"invocation has already been consumed\");")
                lines.append("    LilaInvocation* \(invTmp) = (LilaInvocation*)\(invBox)->value;")
                lines.append("    \(invBox)->value = NULL;")
                lines.append("    \(invBox)->header.cleaned_up = 1;")
                lines.append("    LilaThreadHandle* \(thrTmp) = lila_thread_spawn(\(invTmp));")
                lines.append("    lila_invocation_drop(\(invTmp));")
            } else {
                let spec = try emitGenericTaskTrampoline(jobReg: args[0], fn: fn, into: &lines)
                lines.append("    LilaThreadHandle* \(thrTmp) = lila_thread_spawn_task(\(spec.payloadExpr), \(spec.runFn), \(spec.dropFn), \(spec.dropResultFn), \(spec.resultSizeExpr));")
            }
            lines.append("    LilaBox_thr* \(boxTmp) = (LilaBox_thr*)calloc(1, sizeof(LilaBox_thr));")
            lines.append("    if (!\(boxTmp)) lila_panic(\"out of memory\");")
            lines.append("    atomic_init(&\(boxTmp)->header.rc, 1u);")
            lines.append("    \(boxTmp)->value = \(thrTmp);")
            emitAssign(dst, boxTmp, dstType, false, &lines)

        case .joinThread:
            let thrBox = ctx.regName(args[0])
            let thrTmp = freshTmp()
            lines.append("    if (!\(thrBox) || \(thrBox)->header.cleaned_up || !\(thrBox)->value) lila_panic(\"thread handle already joined or detached\");")
            lines.append("    LilaThreadHandle* \(thrTmp) = (LilaThreadHandle*)\(thrBox)->value;")
            lines.append("    \(thrBox)->value = NULL;")
            lines.append("    \(thrBox)->header.cleaned_up = 1;")
            if dstType == .void {
                lines.append("    lila_thread_join(\(thrTmp), NULL);")
            } else {
                let resTmp = freshTmp()
                lines.append("    \(ctx.cTypeName(for: dstType)) \(resTmp) = \(ctx.zeroExpr(for: dstType));")
                lines.append("    lila_thread_join(\(thrTmp), &\(resTmp));")
                emitAssign(dst, resTmp, dstType, false, &lines)
            }

        // MARK: String Intrinsics (Unicode Scalar)
        case .strLen:
            lines.append("    \(d) = lila_str_len(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .strByteLen:
            lines.append("    \(d) = lila_str_byte_len(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .strCharAt:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let i = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            emitAssign(dst, "lila_str_char_at(\(s), \(i))", .string, false, &lines)
        case .strSlice:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let a = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let b = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            emitAssign(dst, "lila_str_slice(\(s), \(a), \(b))", .string, false, &lines)
        case .strValidateUtf8Range:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let a = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let b = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    lila_str_validate_utf8_range(\(s), \(a), \(b));")
        case .strByteSlice:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let a = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let b = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            emitAssign(dst, "lila_str_byte_slice(\(s), \(a), \(b))", .string, false, &lines)
        case .strCodePointAt:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let i = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            lines.append("    \(d) = lila_str_code_point_at(\(s), \(i));")
        case .strFromCodePoint:
            let cp = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            emitAssign(dst, "lila_str_from_code_point(\(cp))", .string, false, &lines)
        case .strIndexOf:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let n = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            let st = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            lines.append("    \(d) = lila_str_index_of(\(s), \(n), \(st));")
        case .strLastIndexOf:
            let s = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let n = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            lines.append("    \(d) = lila_str_last_index_of(\(s), \(n));")
        case .strToLower:
            emitAssign(dst, "lila_str_to_lower(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr))", .string, false, &lines)
        case .strToUpper:
            emitAssign(dst, "lila_str_to_upper(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr))", .string, false, &lines)
        case .strTrim:
            emitAssign(dst, "lila_str_trim(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr))", .string, false, &lines)
        case .strTrimStart:
            emitAssign(dst, "lila_str_trim_start(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr))", .string, false, &lines)
        case .strTrimEnd:
            emitAssign(dst, "lila_str_trim_end(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr))", .string, false, &lines)

        // MARK: Float Parsing
        case .parseFloatValid:
            lines.append("    \(d) = lila_parse_float_valid(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .parseFloatValue:
            lines.append("    \(d) = lila_parse_float_value(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")

        // MARK: Math Intrinsics
        case .mathSqrt: lines.append("    \(d) = lila_math_sqrt(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathCbrt: lines.append("    \(d) = lila_math_cbrt(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathPow:
            lines.append("    \(d) = lila_math_pow(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr), \(unwrapIfLocalPtr(reg: args[1], in: fn).expr));")
        case .mathSin: lines.append("    \(d) = lila_math_sin(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathCos: lines.append("    \(d) = lila_math_cos(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathTan: lines.append("    \(d) = lila_math_tan(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathAsin: lines.append("    \(d) = lila_math_asin(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathAcos: lines.append("    \(d) = lila_math_acos(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathAtan: lines.append("    \(d) = lila_math_atan(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathAtan2:
            lines.append("    \(d) = lila_math_atan2(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr), \(unwrapIfLocalPtr(reg: args[1], in: fn).expr));")
        case .mathHypot:
            lines.append("    \(d) = lila_math_hypot(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr), \(unwrapIfLocalPtr(reg: args[1], in: fn).expr));")
        case .mathExp: lines.append("    \(d) = lila_math_exp(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathLn: lines.append("    \(d) = lila_math_ln(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathLog10: lines.append("    \(d) = lila_math_log10(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathLog2: lines.append("    \(d) = lila_math_log2(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathFloor: lines.append("    \(d) = lila_math_floor(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathCeil: lines.append("    \(d) = lila_math_ceil(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathRound: lines.append("    \(d) = lila_math_round(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathTrunc: lines.append("    \(d) = lila_math_trunc(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathFmod:
            lines.append("    \(d) = lila_math_fmod(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr), \(unwrapIfLocalPtr(reg: args[1], in: fn).expr));")
        case .mathIsNaN: lines.append("    \(d) = lila_math_is_nan(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathIsInfinite: lines.append("    \(d) = lila_math_is_infinite(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .mathIsFinite: lines.append("    \(d) = lila_math_is_finite(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")

        // MARK: Deterministic PRNG
        case .rngNext: lines.append("    \(d) = lila_rng_next(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .rngMix: lines.append("    \(d) = lila_rng_mix(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .rngToUnitFloat: lines.append("    \(d) = lila_rng_to_unit_float(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")

        // MARK: Console I/O
        case .ioWrite:
            lines.append("    lila_io_write(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .ioWriteLine:
            lines.append("    lila_io_write_line(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .ioWriteErr:
            lines.append("    lila_io_write_err(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .ioWriteErrLine:
            lines.append("    lila_io_write_err_line(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .ioFlush:
            lines.append("    lila_io_flush();")
        case .ioReadLine:
            try emitOptionalStringResult(dst: dst, dstType: dstType, callExpr: "lila_io_read_line()", into: &lines)

        // MARK: POSIX File System
        case .fsReadText:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsTextResult(dst: dst, dstType: dstType, callExpr: "lila_fs_read_text(\(path))", into: &lines)
        case .fsWriteText:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let content = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_fs_write_text(\(path), \(content))", into: &lines)
        case .fsAppendText:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let content = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_fs_append_text(\(path), \(content))", into: &lines)
        case .fsExists:
            lines.append("    \(d) = lila_fs_exists(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .fsIsFile:
            lines.append("    \(d) = lila_fs_is_file(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .fsIsDir:
            lines.append("    \(d) = lila_fs_is_dir(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .fsRemoveFile:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_fs_remove_file(\(path))", into: &lines)
        case .fsRemoveDir:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_fs_remove_dir(\(path))", into: &lines)
        case .fsCreateDirAll:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_fs_create_dir_all(\(path))", into: &lines)
        case .fsListDir:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsListResult(dst: dst, dstType: dstType, callExpr: "lila_fs_list_dir(\(path))", into: &lines)

        // MARK: POSIX Environment
        case .envGet:
            let name = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitOptionalStringResult(dst: dst, dstType: dstType, callExpr: "lila_env_get(\(name))", into: &lines)
        case .envSet:
            let name = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            let val = unwrapIfLocalPtr(reg: args[1], in: fn).expr
            lines.append("    \(d) = lila_env_set(\(name), \(val));")
        case .envUnset:
            let name = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            lines.append("    \(d) = lila_env_unset(\(name));")
        case .envArgs:
            try emitArrayStringResult(dst: dst, dstType: dstType, bufExpr: "lila_env_args()", into: &lines)
        case .envCwd:
            let tmp = freshTmp()
            lines.append("    LilaFsTextRes \(tmp) = { true, LILA_FS_ERR_NOT_FOUND, lila_env_cwd() };")
            try emitFsTextResult(dst: dst, dstType: dstType, varName: tmp, into: &lines)
        case .envSetCwd:
            let path = unwrapIfLocalPtr(reg: args[0], in: fn).expr
            try emitFsVoidResult(dst: dst, dstType: dstType, callExpr: "lila_env_set_cwd(\(path))", into: &lines)

        // MARK: POSIX Time & System Random
        case .timeNowUnixNanos:
            lines.append("    \(d) = lila_time_now_unix_nanos();")
        case .timeMonotonicNanos:
            lines.append("    \(d) = lila_time_monotonic_nanos();")
        case .timeSleepMillis:
            lines.append("    lila_time_sleep_millis(\(unwrapIfLocalPtr(reg: args[0], in: fn).expr));")
        case .randUInt64:
            lines.append("    \(d) = lila_rand_u64();")

        // MARK: Channels (std.channels: OneShot, SPSC, MPSC)
        case .channelOneShotCreate:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_ONESHOT", capExpr: "0", into: &lines)
        case .channelBounded:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_SPSC", capExpr: unwrapIfLocalPtr(reg: args[0], in: fn).expr, into: &lines)
        case .channelRendezvous:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_SPSC", capExpr: "0", into: &lines)
        case .channelMpscBounded:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_MPSC", capExpr: unwrapIfLocalPtr(reg: args[0], in: fn).expr, into: &lines)
        case .channelMpscRendezvous:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_MPSC", capExpr: "0", into: &lines)
        case .channelMpmcBounded:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_MPMC", capExpr: unwrapIfLocalPtr(reg: args[0], in: fn).expr, into: &lines)
        case .channelMpmcRendezvous:
            try emitChannelCreate(dst: dst, dstType: dstType, family: "LILA_CHAN_FAMILY_MPMC", capExpr: "0", into: &lines)
        case .channelOneShotSend:
            try emitChannelSend(dst: dst, dstType: dstType, epReg: args[0], valReg: args[1], cFn: "lila_channel_oneshot_send", fn: fn, into: &lines)
        case .channelSend:
            try emitChannelSend(dst: dst, dstType: dstType, epReg: args[0], valReg: args[1], cFn: "lila_channel_send", fn: fn, into: &lines)
        case .channelTrySend:
            try emitChannelTrySend(dst: dst, dstType: dstType, epReg: args[0], valReg: args[1], fn: fn, into: &lines)
        case .channelOneShotRecv, .channelRecv:
            try emitChannelRecv(dst: dst, dstType: dstType, epReg: args[0], fn: fn, into: &lines)
        case .channelTryRecv:
            try emitChannelTryRecv(dst: dst, dstType: dstType, epReg: args[0], fn: fn, into: &lines)
        case .channelCloseSender:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            lines.append("    lila_channel_close_sender(\(ep));")
        case .channelCloseReceiver:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            lines.append("    lila_channel_close_receiver(\(ep));")
        case .channelSenderIsClosed:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            lines.append("    \(d) = lila_channel_sender_is_closed(\(ep));")
        case .channelReceiverIsClosed:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            lines.append("    \(d) = lila_channel_receiver_is_closed(\(ep));")
        case .channelMpscCloneSender:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            emitAssign(dst, "lila_channel_mpsc_clone_sender(\(ep))", dstType, false, &lines)
        case .channelMpmcCloneSender:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            emitAssign(dst, "lila_channel_mpmc_clone_sender(\(ep))", dstType, false, &lines)
        case .channelMpmcCloneReceiver:
            let ep = try channelEndpointExpr(reg: args[0], in: fn)
            emitAssign(dst, "lila_channel_mpmc_clone_receiver(\(ep))", dstType, false, &lines)

        // MARK: Parallel Pipelines (`std.parallel.pipe`)
        case .pipeControlCreate:
            emitAssign(dst, "lila_pipe_control_create()", dstType, false, &lines)
        case .pipeControlCancel:
            lines.append("    lila_pipe_control_cancel(\(ctx.regName(args[0])));")
        case .pipeControlIsCancelled:
            lines.append("    \(d) = lila_pipe_control_is_cancelled(\(ctx.regName(args[0])));")
        case .pipeControlThrowIfTrapped:
            lines.append("    lila_pipe_control_throw_if_trapped(\(ctx.regName(args[0])));")
        case .pipeControlDrainAborted:
            lines.append("    lila_pipe_control_drain_aborted(\(ctx.regName(args[0])));")
        case .pipeControlRegisterChannel:
            let ep = try channelEndpointExpr(reg: args[1], in: fn)
            lines.append("    lila_pipe_control_register_channel(\(ctx.regName(args[0])), \(ep));")
        case .pipeControlAttachLastReceiverCancel:
            let ep = try channelEndpointExpr(reg: args[1], in: fn)
            lines.append("    lila_pipe_control_attach_last_receiver_cancel(\(ctx.regName(args[0])), \(ep));")
        case .pipeRecvAbortable:
            try emitPipeRecvAbortable(dst: dst, dstType: dstType, ctrlReg: args[0], epReg: args[1], fn: fn, into: &lines)
        case .pipeRecvAbortablePush:
            try emitPipeRecvAbortablePush(dst: dst, ctrlReg: args[0], epReg: args[1], arrReg: args[2], fn: fn, into: &lines)
        case .pipeSpawn:
            try emitPipeSpawn(dst: dst, dstType: dstType, ctrlReg: args[0], invReg: args[1], into: &lines)
        case .pipeCallSinkGuarded:
            try emitPipeCallSinkGuarded(dst: dst, ctrlReg: args[0], sinkReg: args[1], itemReg: args[2], fn: fn, into: &lines)
        case .pipeArrayTakeAt:
            try emitPipeArrayTakeAt(dst: dst, dstType: dstType, arrReg: args[0], idxReg: args[1], fn: fn, into: &lines)
        case .pipeOptionalPush:
            try emitPipeOptionalPush(dst: dst, optReg: args[0], arrReg: args[1], fn: fn, into: &lines)

        // MARK: Non-Ambient Parallel (`std.parallel` Core & Layers 1-2)
        case .parallelOffload:
            try emitParallelLaunch(dst: dst, dstType: dstType, invReg: args[0], legacyFn: "lila_parallel_offload", taskFn: "lila_parallel_offload_task", fn: fn, into: &lines)
        case .parallelRunInline:
            try emitParallelLaunch(dst: dst, dstType: dstType, invReg: args[0], legacyFn: "lila_parallel_run_inline", taskFn: "lila_parallel_run_inline_task", fn: fn, into: &lines)
        case .parallelWait:
            lines.append("    lila_parallel_wait(\(ctx.regName(args[0])));")
        case .parallelHasTrap:
            lines.append("    \(d) = lila_parallel_has_trap(\(ctx.regName(args[0])));")
        case .parallelRethrow:
            lines.append("    lila_parallel_rethrow(\(ctx.regName(args[0])));")
        case .parallelTakeResult:
            let outTmp = freshTmp()
            lines.append("    \(ctx.cTypeName(for: dstType)) \(outTmp) = \(ctx.zeroExpr(for: dstType));")
            lines.append("    lila_parallel_take_result(\(ctx.regName(args[0])), &\(outTmp));")
            emitAssign(dst, outTmp, dstType, false, &lines)
        case .parallelPendingDrop:
            lines.append("    lila_parallel_pending_drop(\(ctx.regName(args[0])));")
        case .parallelWorkerCount:
            lines.append("    \(d) = lila_parallel_worker_count();")
        case .parallelArrayTakeAt:
            try emitPipeArrayTakeAt(dst: dst, dstType: dstType, arrReg: args[0], idxReg: args[1], fn: fn, into: &lines)
        case .parallelScopedMapChunks:
            try emitParallelScoped(kind: .mapChunks, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelScopedForEachChunkMut:
            try emitParallelScoped(kind: .forEachChunkMut, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelScopedMap:
            try emitParallelScoped(kind: .map, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelScopedForEachMut:
            try emitParallelScoped(kind: .forEachMut, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelScopedJoin:
            try emitParallelScopedTasks(dst: dst, dstType: dstType, jobRegs: args, isJoin: true, fn: fn, into: &lines)
        case .parallelScopedRun:
            try emitParallelScopedTasks(dst: dst, dstType: dstType, jobRegs: args, isJoin: false, fn: fn, into: &lines)
        case .parallelBatchSlice:
            try emitParallelBatch(kind: .slice, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelBatchMove:
            try emitParallelBatch(kind: .move, dst: dst, dstType: dstType, args: args, fn: fn, into: &lines)
        case .parallelBatchShouldStop:
            lines.append("    \(d) = lila_parallel_batch_should_stop();")
        case .parallelBatchMarkDecisive:
            lines.append("    lila_parallel_batch_mark_decisive();")
        }
    }

    private enum ParallelScopedKind {
        case mapChunks
        case forEachChunkMut
        case map
        case forEachMut
    }

    private struct GenericTaskTrampoline {
        let payloadExpr: String
        let runFn: String
        let dropFn: String
        let dropResultFn: String
        let resultSizeExpr: String
    }

    private func emitDropOrReleaseStmt(_ irType: IRType, addrExpr: String) -> String? {
        let key = ctx.typeKey(for: irType)
        if ctx.module.typeNeedsDrop(irType) || CBackendContext.isInvocationOrThreadHandle(irType) {
            return "lila_drop_\(key)(\(addrExpr));"
        }
        if ctx.isCManagedRC(irType) {
            return "lila_release_\(key)(\(addrExpr));"
        }
        return nil
    }

    private func emitGenericTaskTrampoline(
        jobReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws -> GenericTaskTrampoline {
        let jobType = localType(jobReg, in: fn)
        let resolved = try resolveParallelCallback(cbReg: jobReg, in: fn)
        let hid = parallelHelperCounter
        parallelHelperCounter += 1
        let payloadName = "LilaTaskPayload_\(hid)"
        let runFn = "lila_task_run_\(hid)"
        let dropFn = "lila_task_drop_\(hid)"

        let retType: IRType
        let isOnceDirect: Bool
        let hasJobField: Bool
        var helper: [String] = []
        switch resolved {
        case .rawFn(let sig, _):
            retType = sig.returnType
            isOnceDirect = false
            hasJobField = true
        case .erased(let sig, _):
            retType = sig.returnType
            isOnceDirect = false
            hasJobField = true
        case .direct(let sid, let funcID, let takesSelf, _):
            let callee = ctx.module.functions[funcID]
            retType = callee.returnIRType
            isOnceDirect = (ctx.module.structs[sid].callableTarget?.tier == .once)
            hasJobField = takesSelf
        }

        let jobCT = ctx.cTypeName(for: jobType)
        helper.append("typedef struct {")
        if hasJobField {
            helper.append("    \(jobCT) job;")
        } else {
            helper.append("    uint8_t _empty;")
        }
        helper.append("} \(payloadName);")

        helper.append("static void \(runFn)(void* raw, void* out_res) {")
        helper.append("    \(payloadName)* p = (\(payloadName)*)raw;")
        let callExpr: String
        switch resolved {
        case .rawFn:
            callExpr = "p->job()"
        case .erased(let sig, _):
            let fnRetCT = ctx.cTypeName(for: sig.returnType, isReturn: true)
            callExpr = "((\(fnRetCT) (*)(LilaClosureEnv*))p->job.fn)(p->job.env)"
        case .direct(_, let funcID, let takesSelf, _):
            let callee = ctx.module.functions[funcID]
            if takesSelf {
                let byPtr: Bool
                if case .pointer = callee.params[0].irType {
                    byPtr = true
                } else {
                    byPtr = ctx.isPassedByConstPtr(callee.params[0])
                }
                callExpr = "\(ctx.funcName(funcID))(\(byPtr ? "&p->job" : "p->job"))"
            } else {
                callExpr = "\(ctx.funcName(funcID))()"
            }
        }
        if retType == .void {
            helper.append("    (void)out_res;")
            helper.append("    \(callExpr);")
        } else {
            let retCT = ctx.cTypeName(for: retType)
            helper.append("    \(retCT) _res = \(callExpr);")
            helper.append("    if (out_res) *(\(retCT)*)out_res = _res;")
        }
        if hasJobField && !isOnceDirect, let dropStmt = emitDropOrReleaseStmt(jobType, addrExpr: "&p->job") {
            helper.append("    \(dropStmt)")
        }
        helper.append("    free(p);")
        helper.append("}")

        helper.append("static void \(dropFn)(void* raw) {")
        helper.append("    \(payloadName)* p = (\(payloadName)*)raw;")
        helper.append("    if (!p) return;")
        if hasJobField, let dropStmt = emitDropOrReleaseStmt(jobType, addrExpr: "&p->job") {
            helper.append("    \(dropStmt)")
        }
        helper.append("    free(p);")
        helper.append("}")

        var dropResultFn = "NULL"
        if retType != .void {
            let retCT = ctx.cTypeName(for: retType)
            if let resDropStmt = emitDropOrReleaseStmt(retType, addrExpr: "(\(retCT)*)raw") {
                let resDropName = "lila_task_res_drop_\(hid)"
                helper.append("static void \(resDropName)(void* raw) {")
                helper.append("    if (!raw) return;")
                helper.append("    \(resDropStmt)")
                helper.append("}")
                dropResultFn = resDropName
            }
        }
        helperDecls.append(contentsOf: helper)

        let pTmp = freshTmp()
        lines.append("    \(payloadName)* \(pTmp) = (\(payloadName)*)calloc(1, sizeof(\(payloadName)));")
        lines.append("    if (!\(pTmp)) lila_panic(\"out of memory\");")
        if hasJobField {
            lines.append("    \(pTmp)->job = \(ctx.regName(jobReg));")
            if ctx.module.typeNeedsDrop(jobType) || ctx.isCManagedRC(jobType) {
                lines.append("    \(ctx.regName(jobReg)) = \(ctx.zeroExpr(for: jobType));")
            }
        }
        let resSizeExpr = retType == .void ? "(size_t)0" : "sizeof(\(ctx.cTypeName(for: retType)))"
        return GenericTaskTrampoline(
            payloadExpr: pTmp,
            runFn: runFn,
            dropFn: dropFn,
            dropResultFn: dropResultFn,
            resultSizeExpr: resSizeExpr
        )
    }

    private func emitParallelLaunch(
        dst: IRReg,
        dstType: IRType,
        invReg: IRReg,
        legacyFn: String,
        taskFn: String,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        if case .pointer(_, .invocation) = localType(invReg, in: fn) {
            let invBox = ctx.regName(invReg)
            let invTmp = freshTmp()
            lines.append("    if (!\(invBox) || \(invBox)->header.cleaned_up || !\(invBox)->value) lila_panic(\"invocation has already been consumed\");")
            lines.append("    LilaInvocation* \(invTmp) = (LilaInvocation*)\(invBox)->value;")
            lines.append("    \(invBox)->value = NULL;")
            lines.append("    \(invBox)->header.cleaned_up = 1;")
            emitAssign(dst, "\(legacyFn)(\(invTmp))", dstType, false, &lines)
            lines.append("    lila_invocation_drop(\(invTmp));")
        } else {
            let spec = try emitGenericTaskTrampoline(jobReg: invReg, fn: fn, into: &lines)
            emitAssign(dst, "\(taskFn)(\(spec.payloadExpr), \(spec.runFn), \(spec.dropFn), \(spec.dropResultFn), \(spec.resultSizeExpr))", dstType, false, &lines)
        }
    }

    private func emitParallelScopedTasks(
        dst: IRReg,
        dstType: IRType,
        jobRegs: [IRReg],
        isJoin: Bool,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let n = jobRegs.count
        let hid = parallelHelperCounter
        parallelHelperCounter += 1
        let ctxStructName = "LilaScopedTaskCtx_\(hid)"
        let runFnName = "lila_scoped_task_run_\(hid)"
        let dropFnName = "lila_scoped_task_drop_\(hid)"

        struct SlotInfo {
            let jobType: IRType
            let resolved: ResolvedParallelCallback
            let retType: IRType
            let hasJobField: Bool
            let isOnceDirect: Bool
        }
        var slots: [SlotInfo] = []
        slots.reserveCapacity(n)
        for jobReg in jobRegs {
            let jobType = localType(jobReg, in: fn)
            let resolved = try resolveParallelCallback(cbReg: jobReg, in: fn)
            let retType: IRType
            let hasJobField: Bool
            let isOnceDirect: Bool
            switch resolved {
            case .rawFn(let sig, _):
                retType = sig.returnType; hasJobField = true; isOnceDirect = false
            case .erased(let sig, _):
                retType = sig.returnType; hasJobField = true; isOnceDirect = false
            case .direct(let sid, let funcID, let takesSelf, _):
                retType = ctx.module.functions[funcID].returnIRType
                hasJobField = takesSelf
                isOnceDirect = (ctx.module.structs[sid].callableTarget?.tier == .once)
            }
            slots.append(SlotInfo(jobType: jobType, resolved: resolved, retType: retType, hasJobField: hasJobField, isOnceDirect: isOnceDirect))
        }

        var helper: [String] = []
        helper.append("typedef struct {")
        for (i, s) in slots.enumerated() {
            if s.hasJobField {
                helper.append("    \(ctx.cTypeName(for: s.jobType)) job\(i);")
            }
            if isJoin && s.retType != .void {
                helper.append("    \(ctx.cTypeName(for: s.retType)) res\(i);")
            }
        }
        helper.append("    bool ran[\(n)];")
        helper.append("    bool produced[\(n)];")
        helper.append("} \(ctxStructName);")

        helper.append("static void \(runFnName)(void* raw, int64_t idx) {")
        helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
        helper.append("    switch (idx) {")
        for (i, s) in slots.enumerated() {
            helper.append("    case \(i): {")
            helper.append("        c->ran[\(i)] = true;")
            let callExpr: String
            switch s.resolved {
            case .rawFn:
                callExpr = "c->job\(i)()"
            case .erased(let sig, _):
                let fnRetCT = ctx.cTypeName(for: sig.returnType, isReturn: true)
                callExpr = "((\(fnRetCT) (*)(LilaClosureEnv*))c->job\(i).fn)(c->job\(i).env)"
            case .direct(_, let funcID, let takesSelf, _):
                let callee = ctx.module.functions[funcID]
                if takesSelf {
                    let byPtr: Bool
                    if case .pointer = callee.params[0].irType {
                        byPtr = true
                    } else {
                        byPtr = ctx.isPassedByConstPtr(callee.params[0])
                    }
                    callExpr = "\(ctx.funcName(funcID))(\(byPtr ? "&c->job\(i)" : "c->job\(i)"))"
                } else {
                    callExpr = "\(ctx.funcName(funcID))()"
                }
            }
            if isJoin && s.retType != .void {
                helper.append("        c->res\(i) = \(callExpr);")
                helper.append("        c->produced[\(i)] = true;")
            } else {
                helper.append("        \(callExpr);")
            }
            helper.append("        break;")
            helper.append("    }")
        }
        helper.append("    default: break;")
        helper.append("    }")
        helper.append("}")

        helper.append("static void \(dropFnName)(void* raw, int64_t idx) {")
        helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
        helper.append("    switch (idx) {")
        for (i, s) in slots.enumerated() {
            helper.append("    case \(i): {")
            if isJoin && s.retType != .void, let resDrop = emitDropOrReleaseStmt(s.retType, addrExpr: "&c->res\(i)") {
                helper.append("        if (c->produced[\(i)]) { \(resDrop) c->produced[\(i)] = false; }")
            }
            if s.hasJobField, let jobDrop = emitDropOrReleaseStmt(s.jobType, addrExpr: "&c->job\(i)") {
                if s.isOnceDirect {
                    helper.append("        if (!c->ran[\(i)]) { \(jobDrop) }")
                } else {
                    helper.append("        \(jobDrop)")
                }
            }
            helper.append("        break;")
            helper.append("    }")
        }
        helper.append("    default: break;")
        helper.append("    }")
        helper.append("}")
        helperDecls.append(contentsOf: helper)

        let ctxTmp = freshTmp()
        lines.append("    \(ctxStructName) \(ctxTmp);")
        lines.append("    memset(&\(ctxTmp), 0, sizeof(\(ctxTmp)));")
        for (i, s) in slots.enumerated() where s.hasJobField {
            lines.append("    \(ctxTmp).job\(i) = \(ctx.regName(jobRegs[i]));")
            if ctx.module.typeNeedsDrop(s.jobType) || ctx.isCManagedRC(s.jobType) {
                lines.append("    \(ctx.regName(jobRegs[i])) = \(ctx.zeroExpr(for: s.jobType));")
            }
        }
        lines.append("    lila_parallel_scoped_run(\(n), \(runFnName), \(dropFnName), &\(ctxTmp));")
        for (i, s) in slots.enumerated().reversed() where s.hasJobField && !s.isOnceDirect {
            if let jobDrop = emitDropOrReleaseStmt(s.jobType, addrExpr: "&\(ctxTmp).job\(i)") {
                lines.append("    \(jobDrop)")
            }
        }
        if isJoin {
            let tupTmp = freshTmp()
            lines.append("    \(ctx.cTypeName(for: dstType)) \(tupTmp) = \(ctx.zeroExpr(for: dstType));")
            for i in 0..<n {
                if slots[i].retType != .void {
                    lines.append("    \(tupTmp).f\(i) = \(ctxTmp).res\(i);")
                }
            }
            emitAssign(dst, tupTmp, dstType, false, &lines)
        }
    }

    private enum ResolvedParallelCallback {
        case rawFn(sig: IRFunctionSignature, expr: String)
        case erased(sig: IRFunctionSignature, expr: String)
        case direct(structID: IRTypeID, funcID: IRFuncID, takesSelf: Bool, selfPtrExpr: String)
    }

    private func resolveParallelCallback(cbReg: IRReg, in fn: IRFunction) throws -> ResolvedParallelCallback {
        let cbType = localType(cbReg, in: fn)
        switch cbType {
        case .function(let s):
            return .rawFn(sig: s, expr: ctx.regName(cbReg))
        case .pointer(.local, .function(let s)):
            return .rawFn(sig: s, expr: "*\(ctx.regName(cbReg))")
        case .pointer(.single, .function(let s)), .pointer(.multiple(isMutable: false), .function(let s)):
            return .rawFn(sig: s, expr: "\(ctx.regName(cbReg))->value")
        case .erasedClosure(let s):
            return .erased(sig: s, expr: ctx.regName(cbReg))
        case .pointer(.local, .erasedClosure(let s)):
            return .erased(sig: s, expr: "*\(ctx.regName(cbReg))")
        case .pointer(.single, .erasedClosure(let s)), .pointer(.multiple(isMutable: false), .erasedClosure(let s)):
            return .erased(sig: s, expr: "\(ctx.regName(cbReg))->value")
        case .structType(let sid):
            guard ctx.module.structs.indices.contains(sid),
                  let target = ctx.module.structs[sid].callableTarget else {
                throw LilaCBackendError.unsupportedConstruct("parallel scoped op expected callable struct, got '\(cbType.displayName)'")
            }
            return .direct(structID: sid, funcID: target.funcID, takesSelf: target.takesSelf, selfPtrExpr: "&\(ctx.regName(cbReg))")
        case .pointer(.local, .structType(let sid)):
            guard ctx.module.structs.indices.contains(sid),
                  let target = ctx.module.structs[sid].callableTarget else {
                throw LilaCBackendError.unsupportedConstruct("parallel scoped op expected callable struct, got '\(cbType.displayName)'")
            }
            return .direct(structID: sid, funcID: target.funcID, takesSelf: target.takesSelf, selfPtrExpr: ctx.regName(cbReg))
        case .pointer(.single, .structType(let sid)), .pointer(.multiple(isMutable: false), .structType(let sid)):
            guard ctx.module.structs.indices.contains(sid),
                  let target = ctx.module.structs[sid].callableTarget else {
                throw LilaCBackendError.unsupportedConstruct("parallel scoped op expected callable struct, got '\(cbType.displayName)'")
            }
            return .direct(structID: sid, funcID: target.funcID, takesSelf: target.takesSelf, selfPtrExpr: "&\(ctx.regName(cbReg))->value")
        default:
            throw LilaCBackendError.unsupportedConstruct("parallel scoped op expected callable callback, got '\(cbType.displayName)'")
        }
    }

    private func emitParallelScoped(
        kind: ParallelScopedKind,
        dst: IRReg,
        dstType: IRType,
        args: [IRReg],
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let isMut = (kind == .forEachChunkMut || kind == .forEachMut)
        let isMap = (kind == .mapChunks || kind == .map)
        let dataReg = args[0]
        let cbReg = args[1]
        let partsReg = args[2]

        let dataInfo = unwrapIfLocalPtr(reg: dataReg, in: fn)
        guard case .objectType(let sliceOID) = dataInfo.valueType,
              ctx.module.objects.indices.contains(sliceOID) else {
            throw LilaCBackendError.unsupportedConstruct("parallel scoped op expected Slice/MutSlice, got '\(dataInfo.valueType.displayName)'")
        }
        let sliceObj = ctx.module.objects[sliceOID]
        guard let bIdx = sliceObj.fieldIndex(named: "buf"),
              let oIdx = sliceObj.fieldIndex(named: "offset"),
              let lIdx = sliceObj.fieldIndex(named: "len") else {
            throw LilaCBackendError.unsupportedConstruct("Slice/MutSlice missing buf/offset/len fields")
        }
        let slicePtrCT = ctx.cTypeName(for: .objectType(sliceOID))
        let bufFieldType = sliceObj.fields[bIdx].irType
        let elemIRType: IRType
        switch bufFieldType {
        case .pointer(_, .buffer(let e)), .buffer(let e):
            elemIRType = e
        default:
            throw LilaCBackendError.unsupportedConstruct("Slice/MutSlice buf field has unexpected type '\(bufFieldType.displayName)'")
        }
        let elemCT = ctx.cTypeName(for: elemIRType)

        let resolvedCB = try resolveParallelCallback(cbReg: cbReg, in: fn)

        var outObjID: IRTypeID?
        var outElemType: IRType?
        var outElemCT: String?
        var outStorageIdx: Int?
        var outLenIdx: Int?
        var outCapIdx: Int?
        if isMap {
            guard case .objectType(let oid) = dstType,
                  ctx.module.objects.indices.contains(oid) else {
                throw LilaCBackendError.unsupportedConstruct("parallel scoped map expected Array return type, got '\(dstType.displayName)'")
            }
            let arrObj = ctx.module.objects[oid]
            guard let sIdx = arrObj.fieldIndex(named: "storage"),
                  let lnIdx = arrObj.fieldIndex(named: "len"),
                  let cpIdx = arrObj.fieldIndex(named: "cap"),
                  case .buffer(let oe) = arrObj.fields[sIdx].irType else {
                throw LilaCBackendError.unsupportedConstruct("Array output object missing storage/len/cap fields")
            }
            outObjID = oid
            outElemType = oe
            outElemCT = ctx.cTypeName(for: oe)
            outStorageIdx = sIdx
            outLenIdx = lnIdx
            outCapIdx = cpIdx
        }

        let hid = parallelHelperCounter
        parallelHelperCounter += 1
        let ctxStructName = "LilaParCtx_\(hid)"
        let runFnName = "lila_par_run_\(hid)"
        let dropFnName = "lila_par_drop_\(hid)"

        var helper: [String] = []
        helper.append("typedef struct {")
        helper.append("    LilaBuffer* buf;")
        helper.append("    int64_t base_offset;")
        helper.append("    int64_t total_len;")
        helper.append("    int64_t chunk_count;")
        helper.append("    int64_t base_chunk;")
        helper.append("    int64_t rem_chunk;")
        switch resolvedCB {
        case .rawFn(let sig, _):
            helper.append("    \(ctx.cTypeName(for: .function(sig))) raw_cb;")
        case .erased:
            helper.append("    LilaClosure cb;")
        case .direct(let sid, _, let takesSelf, _):
            if takesSelf {
                helper.append("    const \(ctx.cTypeName(for: .structType(sid)))* cb_ptr;")
            }
        }
        if isMap {
            helper.append("    LilaBuffer* out_buf;")
        }
        helper.append("} \(ctxStructName);")

        let isIRPointer: (IRType) -> Bool = { t in
            if case .pointer = t { return true }
            return false
        }

        func callExpr(userArgPtr: String, userArgVal: String) -> String {
            switch resolvedCB {
            case .rawFn(let sig, _):
                let uArg = sig.params.first.map(isIRPointer) == true ? userArgPtr : userArgVal
                return "c->raw_cb(\(uArg))"
            case .erased(let sig, _):
                let fnParamTypes = (["LilaClosureEnv*"] + sig.params.map { ctx.cTypeName(for: $0) }).joined(separator: ", ")
                let fnRetCT = ctx.cTypeName(for: sig.returnType, isReturn: true)
                let uArg = sig.params.first.map(isIRPointer) == true ? userArgPtr : userArgVal
                return "((\(fnRetCT) (*)(\(fnParamTypes)))c->cb.fn)(c->cb.env, \(uArg))"
            case .direct(_, let funcID, let takesSelf, _):
                let callee = ctx.module.functions[funcID]
                var cArgs: [String] = []
                if takesSelf {
                    let selfByPtr = ctx.isPassedByConstPtr(callee.params[0])
                    cArgs.append(selfByPtr ? "c->cb_ptr" : "*c->cb_ptr")
                }
                let userIdx = takesSelf ? 1 : 0
                let userByPtr = callee.params.indices.contains(userIdx)
                    && (ctx.isPassedByConstPtr(callee.params[userIdx]) || isIRPointer(callee.params[userIdx].irType))
                cArgs.append(userByPtr ? userArgPtr : userArgVal)
                return "\(ctx.funcName(funcID))(\(cArgs.joined(separator: ", ")))"
            }
        }

        helper.append("static void \(runFnName)(void* raw, int64_t i) {")
        helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
        helper.append("    int64_t _clen = c->base_chunk + (i < c->rem_chunk ? 1 : 0);")
        helper.append("    int64_t _cstart = i * c->base_chunk + (i < c->rem_chunk ? i : c->rem_chunk);")
        helper.append("    int64_t _abs_start = c->base_offset + _cstart;")
        helper.append("    LilaBuffer* _lbuf = c->buf;")

        switch kind {
        case .mapChunks:
            helper.append("    \(slicePtrCT) _sub = { &_lbuf, _abs_start, _clen };")
            helper.append("    \(outElemCT!) _res = \(callExpr(userArgPtr: "&_sub", userArgVal: "_sub"));")
            helper.append("    if (c->out_buf->elem_size > 0) memcpy((char*)c->out_buf->data + (size_t)i * c->out_buf->elem_size, &_res, c->out_buf->elem_size);")
            helper.append("    c->out_buf->init_flags[i] = 1u;")
        case .forEachChunkMut:
            helper.append("    \(slicePtrCT) _sub = { &_lbuf, _abs_start, _clen };")
            helper.append("    \(callExpr(userArgPtr: "&_sub", userArgVal: "_sub"));")
        case .map:
            helper.append("    for (int64_t _off = 0; _off < _clen; ++_off) {")
            helper.append("        int64_t _slot = _cstart + _off;")
            helper.append("        \(elemCT)* _ep = (\(elemCT)*)lila_buffer_get_ptr(_lbuf, c->base_offset + _slot);")
            helper.append("        \(outElemCT!) _res = \(callExpr(userArgPtr: "_ep", userArgVal: "*_ep"));")
            helper.append("        if (c->out_buf->elem_size > 0) memcpy((char*)c->out_buf->data + (size_t)_slot * c->out_buf->elem_size, &_res, c->out_buf->elem_size);")
            helper.append("        c->out_buf->init_flags[_slot] = 1u;")
            helper.append("    }")
        case .forEachMut:
            helper.append("    for (int64_t _off = 0; _off < _clen; ++_off) {")
            helper.append("        \(elemCT)* _ep = (\(elemCT)*)((char*)_lbuf->data + (size_t)(_abs_start + _off) * _lbuf->elem_size);")
            helper.append("        \(callExpr(userArgPtr: "_ep", userArgVal: "*_ep"));")
            helper.append("    }")
        }
        helper.append("}")

        if isMap {
            helper.append("static void \(dropFnName)(void* raw, int64_t i) {")
            helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
            helper.append("    if (c->out_buf && c->out_buf->elem_drop_fn) {")
            if kind == .mapChunks {
                helper.append("        if (c->out_buf->init_flags[i]) {")
                helper.append("            c->out_buf->elem_drop_fn((char*)c->out_buf->data + (size_t)i * c->out_buf->elem_size);")
                helper.append("            c->out_buf->init_flags[i] = 0u;")
                helper.append("        }")
            } else {
                helper.append("        int64_t _clen = c->base_chunk + (i < c->rem_chunk ? 1 : 0);")
                helper.append("        int64_t _cstart = i * c->base_chunk + (i < c->rem_chunk ? i : c->rem_chunk);")
                helper.append("        for (int64_t _off = _clen - 1; _off >= 0; --_off) {")
                helper.append("            int64_t _slot = _cstart + _off;")
                helper.append("            if (c->out_buf->init_flags[_slot]) {")
                helper.append("                c->out_buf->elem_drop_fn((char*)c->out_buf->data + (size_t)_slot * c->out_buf->elem_size);")
                helper.append("                c->out_buf->init_flags[_slot] = 0u;")
                helper.append("            }")
                helper.append("        }")
            }
            helper.append("    }")
            helper.append("    if (i == 0 && c->out_buf) { lila_buffer_release(c->out_buf); c->out_buf = NULL; }")
            helper.append("}")
        }
        helperDecls.append(contentsOf: helper)

        // Emit call site
        let partsExpr = unwrapIfLocalPtr(reg: partsReg, in: fn).expr
        let nTmp = freshTmp()
        let pTmp = freshTmp()
        let kTmp = freshTmp()
        let baseTmp = freshTmp()
        let remTmp = freshTmp()
        let bufTmp = freshTmp()
        let offTmp = freshTmp()
        let ctxTmp = freshTmp()
        let slAccess = isIRPointer(localType(dataReg, in: fn)) ? "\(ctx.regName(dataReg))->" : "\(ctx.regName(dataReg))."

        lines.append("    int64_t \(pTmp) = \(partsExpr);")
        if kind == .mapChunks || kind == .forEachChunkMut {
            lines.append("    if (\(pTmp) <= 0) lila_panic(\"parts must be >= 1\");")
        } else {
            lines.append("    if (\(pTmp) < 0) lila_panic(\"parts must be >= 0\");")
            lines.append("    if (\(pTmp) == 0) \(pTmp) = lila_parallel_worker_count();")
        }
        lines.append("    int64_t \(nTmp) = \(slAccess)f\(lIdx);")
        lines.append("    int64_t \(offTmp) = \(slAccess)f\(oIdx);")

        func emitCBInit(_ ctxVar: String) {
            switch resolvedCB {
            case .rawFn(_, let expr):
                lines.append("        \(ctxVar).raw_cb = \(expr);")
            case .erased(_, let expr):
                lines.append("        \(ctxVar).cb = \(expr);")
            case .direct(_, _, let takesSelf, let selfPtrExpr):
                if takesSelf {
                    lines.append("        \(ctxVar).cb_ptr = \(selfPtrExpr);")
                }
            }
        }

        if isMap, let oid = outObjID, let oe = outElemType, let oeCT = outElemCT,
           let sIdx = outStorageIdx, let lnIdx = outLenIdx, let cpIdx = outCapIdx {
            let eKey = ctx.typeKey(for: oe)
            let retainFn = ctx.isCManagedRC(oe) ? "lila_retain_void_\(eKey)" : "NULL"
            let dropFn = (ctx.module.typeNeedsDrop(oe) || ctx.needsCRelease(oe) || CBackendContext.isInvocationOrThreadHandle(oe)) ? "lila_drop_void_\(eKey)" : "NULL"
            let traceFn = ctx.mayReachRegionSlot(oe) ? "lila_trace_\(eKey)" : "NULL"
            let outCapTmp = freshTmp()
            let outBufTmp = freshTmp()
            let outArrTmp = freshTmp()
            lines.append("    if (\(nTmp) == 0) {")
            lines.append("        lila_obj_\(oid) \(outArrTmp) = {0};")
            lines.append("        \(outArrTmp).f\(sIdx) = lila_buffer_alloc(0, sizeof(\(oeCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("        \(outArrTmp).f\(lnIdx) = 0; \(outArrTmp).f\(cpIdx) = 0;")
            emitAssign(dst, outArrTmp, dstType, false, &lines)
            lines.append("    } else {")
            lines.append("        int64_t \(kTmp) = \(pTmp) < \(nTmp) ? \(pTmp) : \(nTmp);")
            lines.append("        int64_t \(baseTmp) = \(nTmp) / \(kTmp);")
            lines.append("        int64_t \(remTmp) = \(nTmp) % \(kTmp);")
            lines.append("        int64_t \(outCapTmp) = \(kind == .mapChunks ? kTmp : nTmp);")
            lines.append("        LilaBuffer* \(outBufTmp) = lila_buffer_alloc(\(outCapTmp), sizeof(\(oeCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("        LilaBuffer* \(bufTmp) = *(\(slAccess)f\(bIdx));")
            lines.append("        \(ctxStructName) \(ctxTmp) = {0};")
            lines.append("        \(ctxTmp).buf = \(bufTmp); \(ctxTmp).base_offset = \(offTmp); \(ctxTmp).total_len = \(nTmp);")
            lines.append("        \(ctxTmp).chunk_count = \(kTmp); \(ctxTmp).base_chunk = \(baseTmp); \(ctxTmp).rem_chunk = \(remTmp);")
            lines.append("        \(ctxTmp).out_buf = \(outBufTmp);")
            emitCBInit(ctxTmp)
            lines.append("        lila_parallel_scoped_run(\(kTmp), \(runFnName), \(dropFnName), &\(ctxTmp));")
            lines.append("        lila_obj_\(oid) \(outArrTmp) = {0};")
            lines.append("        \(outArrTmp).f\(sIdx) = \(outBufTmp); \(outArrTmp).f\(lnIdx) = \(outCapTmp); \(outArrTmp).f\(cpIdx) = \(outCapTmp);")
            emitAssign(dst, outArrTmp, dstType, false, &lines)
            lines.append("    }")
        } else {
            lines.append("    if (\(nTmp) > 0) {")
            if isMut {
                lines.append("        LilaBuffer* \(bufTmp) = lila_buffer_ensure_unique(\(slAccess)f\(bIdx));")
            } else {
                lines.append("        LilaBuffer* \(bufTmp) = *(\(slAccess)f\(bIdx));")
            }
            lines.append("        int64_t \(kTmp) = \(pTmp) < \(nTmp) ? \(pTmp) : \(nTmp);")
            lines.append("        int64_t \(baseTmp) = \(nTmp) / \(kTmp);")
            lines.append("        int64_t \(remTmp) = \(nTmp) % \(kTmp);")
            lines.append("        \(ctxStructName) \(ctxTmp) = {0};")
            lines.append("        \(ctxTmp).buf = \(bufTmp); \(ctxTmp).base_offset = \(offTmp); \(ctxTmp).total_len = \(nTmp);")
            lines.append("        \(ctxTmp).chunk_count = \(kTmp); \(ctxTmp).base_chunk = \(baseTmp); \(ctxTmp).rem_chunk = \(remTmp);")
            emitCBInit(ctxTmp)
            lines.append("        lila_parallel_scoped_run(\(kTmp), \(runFnName), NULL, &\(ctxTmp));")
            lines.append("    }")
        }
    }

    private enum ParallelBatchKind {
        case slice
        case move
    }

    private func emitParallelBatch(
        kind: ParallelBatchKind,
        dst: IRReg,
        dstType: IRType,
        args: [IRReg],
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .objectType(let outOID) = dstType,
              ctx.module.objects.indices.contains(outOID) else {
            throw LilaCBackendError.unsupportedConstruct("parallel batch op expected Array result type, got '\(dstType.displayName)'")
        }
        let outObj = ctx.module.objects[outOID]
        guard let outStorageIdx = outObj.fieldIndex(named: "storage"),
              let outLenIdx = outObj.fieldIndex(named: "len"),
              let outCapIdx = outObj.fieldIndex(named: "cap"),
              case .buffer(let outElem) = outObj.fields[outStorageIdx].irType else {
            throw LilaCBackendError.unsupportedConstruct("Array result object missing storage/len/cap fields")
        }
        let outElemCT = ctx.cTypeName(for: outElem)
        let outElemKey = ctx.typeKey(for: outElem)
        let retainFn = ctx.isCManagedRC(outElem) ? "lila_retain_void_\(outElemKey)" : "NULL"
        let dropFn = (ctx.module.typeNeedsDrop(outElem) || ctx.needsCRelease(outElem) || CBackendContext.isInvocationOrThreadHandle(outElem)) ? "lila_drop_void_\(outElemKey)" : "NULL"
        let traceFn = ctx.mayReachRegionSlot(outElem) ? "lila_trace_\(outElemKey)" : "NULL"

        let cbReg = args[1]
        let resolvedCB = try resolveParallelCallback(cbReg: cbReg, in: fn)
        let isIRPointer: (IRType) -> Bool = { t in
            if case .pointer = t { return true }
            return false
        }
        func callExpr(userArgPtr: String, userArgVal: String) -> String {
            switch resolvedCB {
            case .rawFn(let sig, _):
                let uArg = sig.params.first.map(isIRPointer) == true ? userArgPtr : userArgVal
                return "c->raw_cb(\(uArg))"
            case .erased(let sig, _):
                let fnParamTypes = (["LilaClosureEnv*"] + sig.params.map { ctx.cTypeName(for: $0) }).joined(separator: ", ")
                let fnRetCT = ctx.cTypeName(for: sig.returnType, isReturn: true)
                let uArg = sig.params.first.map(isIRPointer) == true ? userArgPtr : userArgVal
                return "((\(fnRetCT) (*)(\(fnParamTypes)))c->cb.fn)(c->cb.env, \(uArg))"
            case .direct(_, let funcID, let takesSelf, _):
                let callee = ctx.module.functions[funcID]
                var cArgs: [String] = []
                if takesSelf {
                    let selfByPtr = ctx.isPassedByConstPtr(callee.params[0])
                    cArgs.append(selfByPtr ? "c->cb_ptr" : "*c->cb_ptr")
                }
                let userIdx = takesSelf ? 1 : 0
                let userByPtr = callee.params.indices.contains(userIdx)
                    && (ctx.isPassedByConstPtr(callee.params[userIdx]) || isIRPointer(callee.params[userIdx].irType))
                cArgs.append(userByPtr ? userArgPtr : userArgVal)
                return "\(ctx.funcName(funcID))(\(cArgs.joined(separator: ", ")))"
            }
        }

        // Source-specific metadata needed by the generated helpers.
        var slicePtrCT: String?
        var sliceBufIdx: Int?
        var sliceOffIdx: Int?
        var sliceLenIdx: Int?
        var sliceAccess: String?
        var moveSliceCT: String?
        var chunksObj: IRObjectLayout?
        var chunksStorageIdx: Int?
        var chunksLenIdx: Int?
        var chunksAccess = ""

        switch kind {
        case .slice:
            let dataInfo = unwrapIfLocalPtr(reg: args[0], in: fn)
            guard case .objectType(let sliceOID) = dataInfo.valueType,
                  ctx.module.objects.indices.contains(sliceOID) else {
                throw LilaCBackendError.unsupportedConstruct("parallel batch slice expected Slice, got '\(dataInfo.valueType.displayName)'")
            }
            let sliceObj = ctx.module.objects[sliceOID]
            guard let bIdx = sliceObj.fieldIndex(named: "buf"),
                  let oIdx = sliceObj.fieldIndex(named: "offset"),
                  let lIdx = sliceObj.fieldIndex(named: "len") else {
                throw LilaCBackendError.unsupportedConstruct("Slice missing buf/offset/len fields")
            }
            slicePtrCT = ctx.cTypeName(for: .objectType(sliceOID))
            sliceBufIdx = bIdx
            sliceOffIdx = oIdx
            sliceLenIdx = lIdx
            sliceAccess = isIRPointer(localType(args[0], in: fn)) ? "\(ctx.regName(args[0]))->" : "\(ctx.regName(args[0]))."
        case .move:
            let (chunksPtr, obj) = try pipeArrayObjAddr(reg: args[0], in: fn)
            guard let sIdx = obj.fieldIndex(named: "storage"),
                  let lIdx = obj.fieldIndex(named: "len"),
                  case .buffer(let msType) = obj.fields[sIdx].irType else {
                throw LilaCBackendError.unsupportedConstruct("parallel batch move expected Array<MoveSlice<In>>")
            }
            chunksObj = obj
            chunksStorageIdx = sIdx
            chunksLenIdx = lIdx
            chunksAccess = chunksPtr
            moveSliceCT = ctx.cTypeName(for: msType)
        }

        let hid = parallelHelperCounter
        parallelHelperCounter += 1
        let ctxStructName = "LilaBatchCtx_\(hid)"
        let runFnName = "lila_batch_run_\(hid)"
        let dropFnName = "lila_batch_drop_\(hid)"
        let destroyFnName = "lila_batch_destroy_\(hid)"

        var helper: [String] = []
        helper.append("typedef struct {")
        helper.append("    LilaBuffer* out_buf;")
        switch resolvedCB {
        case .rawFn(let sig, _):
            helper.append("    \(ctx.cTypeName(for: .function(sig))) raw_cb;")
        case .erased:
            helper.append("    LilaClosure cb;")
        case .direct(let sid, _, let takesSelf, _):
            if takesSelf {
                helper.append("    const \(ctx.cTypeName(for: .structType(sid)))* cb_ptr;")
            }
        }
        switch kind {
        case .slice:
            helper.append("    LilaBuffer* buf;")
            helper.append("    int64_t base_offset;")
            helper.append("    int64_t chunk_count;")
            helper.append("    int64_t base_chunk;")
            helper.append("    int64_t rem_chunk;")
        case .move:
            helper.append("    \(moveSliceCT!)* chunks;")
            helper.append("    int64_t chunk_count;")
        }
        helper.append("} \(ctxStructName);")

        helper.append("static void \(runFnName)(void* raw, int64_t i) {")
        helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
        let callString: String
        switch kind {
        case .slice:
            helper.append("    int64_t _clen = c->base_chunk + (i < c->rem_chunk ? 1 : 0);")
            helper.append("    int64_t _cstart = i * c->base_chunk + (i < c->rem_chunk ? i : c->rem_chunk);")
            helper.append("    int64_t _abs_start = c->base_offset + _cstart;")
            helper.append("    LilaBuffer* _lbuf = c->buf;")
            helper.append("    \(slicePtrCT!) _sub = { &_lbuf, _abs_start, _clen };")
            callString = callExpr(userArgPtr: "&_sub", userArgVal: "_sub")
        case .move:
            helper.append("    \(moveSliceCT!) _ms = c->chunks[i];")
            helper.append("    c->chunks[i] = (\(moveSliceCT!)){0};")
            callString = callExpr(userArgPtr: "&_ms", userArgVal: "_ms")
        }
        helper.append("    \(outElemCT) _res = \(callString);")
        helper.append("    if (c->out_buf->elem_size > 0) memcpy((char*)c->out_buf->data + (size_t)i * c->out_buf->elem_size, &_res, c->out_buf->elem_size);")
        helper.append("    c->out_buf->init_flags[i] = 1u;")
        helper.append("}")

        helper.append("static void \(dropFnName)(void* raw, int64_t i) {")
        helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
        helper.append("    if (c->out_buf && c->out_buf->init_flags && c->out_buf->init_flags[i]) {")
        helper.append("        if (c->out_buf->elem_drop_fn) c->out_buf->elem_drop_fn((char*)c->out_buf->data + (size_t)i * c->out_buf->elem_size);")
        helper.append("        c->out_buf->init_flags[i] = 0u;")
        helper.append("    }")
        helper.append("    if (i == 0 && c->out_buf) { lila_buffer_release(c->out_buf); c->out_buf = NULL; }")
        helper.append("}")

        if kind == .move {
            helper.append("static void \(destroyFnName)(void* raw) {")
            helper.append("    \(ctxStructName)* c = (\(ctxStructName)*)raw;")
            helper.append("    if (c->chunks) { free(c->chunks); c->chunks = NULL; }")
            helper.append("}")
        }
        helperDecls.append(contentsOf: helper)

        func emitCBInit(_ ctxVar: String, lines: inout [String]) {
            switch resolvedCB {
            case .rawFn(_, let expr):
                lines.append("        \(ctxVar).raw_cb = \(expr);")
            case .erased(_, let expr):
                lines.append("        \(ctxVar).cb = \(expr);")
            case .direct(_, _, let takesSelf, let selfPtrExpr):
                if takesSelf {
                    lines.append("        \(ctxVar).cb_ptr = \(selfPtrExpr);")
                }
            }
        }

        func emitEmptyArrayResult(indent: String, lines: inout [String]) {
            let outBuf = freshTmp()
            let arrTmp = freshTmp()
            lines.append("\(indent)LilaBuffer* \(outBuf) = lila_buffer_alloc(0, sizeof(\(outElemCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("\(indent)\(ctx.cTypeName(for: dstType)) \(arrTmp) = {0};")
            lines.append("\(indent)\(arrTmp).f\(outStorageIdx) = \(outBuf); \(arrTmp).f\(outLenIdx) = 0; \(arrTmp).f\(outCapIdx) = 0;")
            emitAssign(dst, arrTmp, dstType, false, &lines)
        }

        switch kind {
        case .slice:
            let partsExpr = unwrapIfLocalPtr(reg: args[2], in: fn).expr
            let pTmp = freshTmp()
            let nTmp = freshTmp()
            lines.append("    int64_t \(pTmp) = \(partsExpr);")
            lines.append("    if (\(pTmp) < 0) lila_panic(\"parts must be >= 0\");")
            lines.append("    if (\(pTmp) == 0) \(pTmp) = lila_parallel_worker_count();")
            lines.append("    int64_t \(nTmp) = \(sliceAccess!)f\(sliceLenIdx!);")
            lines.append("    if (\(nTmp) == 0) {")
            emitEmptyArrayResult(indent: "        ", lines: &lines)
            lines.append("    } else {")
            let offTmp = freshTmp()
            let kTmp = freshTmp()
            let baseTmp = freshTmp()
            let remTmp = freshTmp()
            let bufTmp = freshTmp()
            let outBufTmp = freshTmp()
            let effTmp = freshTmp()
            let ctxTmp = freshTmp()
            let arrTmp = freshTmp()
            lines.append("        int64_t \(offTmp) = \(sliceAccess!)f\(sliceOffIdx!);")
            lines.append("        int64_t \(kTmp) = \(pTmp) < \(nTmp) ? \(pTmp) : \(nTmp);")
            lines.append("        int64_t \(baseTmp) = \(nTmp) / \(kTmp);")
            lines.append("        int64_t \(remTmp) = \(nTmp) % \(kTmp);")
            lines.append("        LilaBuffer* \(outBufTmp) = lila_buffer_alloc(\(kTmp), sizeof(\(outElemCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("        LilaBuffer* \(bufTmp) = *(\(sliceAccess!)f\(sliceBufIdx!));")
            lines.append("        \(ctxStructName) \(ctxTmp) = {0};")
            lines.append("        \(ctxTmp).out_buf = \(outBufTmp);")
            lines.append("        \(ctxTmp).buf = \(bufTmp); \(ctxTmp).base_offset = \(offTmp); \(ctxTmp).chunk_count = \(kTmp); \(ctxTmp).base_chunk = \(baseTmp); \(ctxTmp).rem_chunk = \(remTmp);")
            emitCBInit(ctxTmp, lines: &lines)
            lines.append("        int64_t \(effTmp) = lila_parallel_batch_run_scoped(\(kTmp), \(runFnName), \(dropFnName), NULL, &\(ctxTmp));")
            lines.append("        \(ctx.cTypeName(for: dstType)) \(arrTmp) = {0};")
            lines.append("        \(arrTmp).f\(outStorageIdx) = \(outBufTmp); \(arrTmp).f\(outLenIdx) = \(effTmp); \(arrTmp).f\(outCapIdx) = \(kTmp);")
            emitAssign(dst, arrTmp, dstType, false, &lines)
            lines.append("    }")
        case .move:
            let obj = chunksObj!
            let kTmp = freshTmp()
            lines.append("    int64_t \(kTmp) = (\(chunksAccess))->f\(chunksLenIdx!);")
            lines.append("    if (\(kTmp) <= 0) {")
            emitEmptyArrayResult(indent: "        ", lines: &lines)
            lines.append("    } else {")
            let outBufTmp = freshTmp()
            let ctxTmp = freshTmp()
            let effTmp = freshTmp()
            let arrTmp = freshTmp()
            let loopTmp = freshTmp()
            lines.append("        LilaBuffer* \(outBufTmp) = lila_buffer_alloc(\(kTmp), sizeof(\(outElemCT)), \(retainFn), \(dropFn), \(traceFn));")
            lines.append("        \(ctxStructName) \(ctxTmp) = {0};")
            lines.append("        \(ctxTmp).out_buf = \(outBufTmp);")
            lines.append("        \(ctxTmp).chunk_count = \(kTmp);")
            lines.append("        \(ctxTmp).chunks = (\(moveSliceCT!)*)calloc((size_t)\(kTmp), sizeof(\(moveSliceCT!)));")
            lines.append("        if (!\(ctxTmp).chunks) lila_panic(\"out of memory\");")
            lines.append("        for (int64_t \(loopTmp) = 0; \(loopTmp) < \(kTmp); ++\(loopTmp)) {")
            lines.append("            lila_buffer_take(&(\(chunksAccess))->f\(chunksStorageIdx!), \(loopTmp), &\(ctxTmp).chunks[\(loopTmp)]);")
            lines.append("        }")
            emitCBInit(ctxTmp, lines: &lines)
            lines.append("        int64_t \(effTmp) = lila_parallel_batch_run_scoped(\(kTmp), \(runFnName), \(dropFnName), \(destroyFnName), &\(ctxTmp));")
            lines.append("        \(ctx.cTypeName(for: dstType)) \(arrTmp) = {0};")
            lines.append("        \(arrTmp).f\(outStorageIdx) = \(outBufTmp); \(arrTmp).f\(outLenIdx) = \(effTmp); \(arrTmp).f\(outCapIdx) = \(kTmp);")
            emitAssign(dst, arrTmp, dstType, false, &lines)
            lines.append("    }")
        }
    }

    private func emitPipeRecvAbortable(
        dst: IRReg,
        dstType: IRType,
        ctrlReg: IRReg,
        epReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("pipeRecvAbortable expected RecvResult union")
        }
        let u = ctx.module.unions[uid]
        guard let valIdx = u.variantRoles.value, let closedIdx = u.variantRoles.closed else {
            throw LilaCBackendError.unsupportedConstruct("RecvResult missing value/closed variant roles")
        }
        let ctrl = ctx.regName(ctrlReg)
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let elemType = channelElemType(fromEndpoint: epReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    \(ctx.cTypeName(for: elemType)) \(valTmp) = \(ctx.zeroExpr(for: elemType));")
        lines.append("    LilaChanRecvStatus \(stTmp) = lila_channel_recv_abortable(\(ctrl), \(ep), &\(valTmp));")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(stTmp) == LILA_CHAN_RECV_VALUE) { \(outTmp).tag = \(valIdx)u; \(outTmp).payload.v\(valIdx).f0 = \(valTmp); }")
        lines.append("    else { \(outTmp).tag = \(closedIdx)u; }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func pipeArrayObjAddr(reg: IRReg, in fn: IRFunction) throws -> (ptrExpr: String, obj: IRObjectLayout) {
        let ty = localType(reg, in: fn)
        let r = ctx.regName(reg)
        switch ty {
        case .pointer(.local, .objectType(let oid)), .ref(.objectType(let oid)):
            guard ctx.module.objects.indices.contains(oid) else {
                throw LilaCBackendError.unsupportedConstruct("invalid Array object id \(oid)")
            }
            return (r, ctx.module.objects[oid])
        case .pointer(.single, .objectType(let oid)):
            guard ctx.module.objects.indices.contains(oid) else {
                throw LilaCBackendError.unsupportedConstruct("invalid Array object id \(oid)")
            }
            return ("&\(r)->value", ctx.module.objects[oid])
        default:
            throw LilaCBackendError.unsupportedConstruct("expected mutable Array pointer in pipe helper, got \(ty.displayName)")
        }
    }

    private func emitPipeAppendValue(
        arrExpr: String,
        obj: IRObjectLayout,
        valueExpr: String,
        elemType: IRType,
        into lines: inout [String]
    ) throws {
        guard let sIdx = obj.fieldIndex(named: "storage"),
              let lIdx = obj.fieldIndex(named: "len"),
              let cIdx = obj.fieldIndex(named: "cap") else {
            throw LilaCBackendError.unsupportedConstruct("Array object '\(obj.name)' missing storage/len/cap fields")
        }
        let newCap = freshTmp()
        let vTmp = freshTmp()
        let eKey = ctx.typeKey(for: elemType)
        let eCT = ctx.cTypeName(for: elemType)
        let retainFn = ctx.isCManagedRC(elemType) ? "lila_retain_void_\(eKey)" : "NULL"
        let dropFn = (ctx.module.typeNeedsDrop(elemType) || ctx.needsCRelease(elemType) || CBackendContext.isInvocationOrThreadHandle(elemType)) ? "lila_drop_void_\(eKey)" : "NULL"
        let traceFn = ctx.mayReachRegionSlot(elemType) ? "lila_trace_\(eKey)" : "NULL"
        lines.append("    if ((\(arrExpr))->f\(lIdx) >= (\(arrExpr))->f\(cIdx)) {")
        lines.append("        int64_t \(newCap) = (\(arrExpr))->f\(cIdx) < 4 ? 4 : (\(arrExpr))->f\(cIdx) * 2;")
        lines.append("        if ((\(arrExpr))->f\(cIdx) == 0) {")
        lines.append("            (\(arrExpr))->f\(sIdx) = lila_buffer_alloc(\(newCap), sizeof(\(eCT)), \(retainFn), \(dropFn), \(traceFn));")
        lines.append("        } else {")
        lines.append("            lila_buffer_resize(&(\(arrExpr))->f\(sIdx), (\(arrExpr))->f\(lIdx), \(newCap));")
        lines.append("        }")
        lines.append("        (\(arrExpr))->f\(cIdx) = \(newCap);")
        lines.append("    }")
        lines.append("    \(ctx.cTypeName(for: elemType)) \(vTmp) = \(valueExpr);")
        lines.append("    lila_buffer_set_mut(&(\(arrExpr))->f\(sIdx), (\(arrExpr))->f\(lIdx), &\(vTmp), false);")
        lines.append("    (\(arrExpr))->f\(lIdx) += 1;")
    }

    private func emitPipeRecvAbortablePush(
        dst: IRReg,
        ctrlReg: IRReg,
        epReg: IRReg,
        arrReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let ctrl = ctx.regName(ctrlReg)
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let elemType = channelElemType(fromEndpoint: epReg, in: fn)
        let (arrPtr, obj) = try pipeArrayObjAddr(reg: arrReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        lines.append("    \(ctx.cTypeName(for: elemType)) \(valTmp) = \(ctx.zeroExpr(for: elemType));")
        lines.append("    LilaChanRecvStatus \(stTmp) = lila_channel_recv_abortable(\(ctrl), \(ep), &\(valTmp));")
        lines.append("    if (\(stTmp) == LILA_CHAN_RECV_VALUE) {")
        try emitPipeAppendValue(arrExpr: arrPtr, obj: obj, valueExpr: valTmp, elemType: elemType, into: &lines)
        lines.append("        \(ctx.regName(dst)) = true;")
        lines.append("    } else {")
        lines.append("        \(ctx.regName(dst)) = false;")
        lines.append("    }")
    }

    private func emitPipeSpawn(
        dst: IRReg,
        dstType: IRType,
        ctrlReg: IRReg,
        invReg: IRReg,
        into lines: inout [String]
    ) throws {
        let ctrl = ctx.regName(ctrlReg)
        let invBox = ctx.regName(invReg)
        let invTmp = freshTmp()
        let thrTmp = freshTmp()
        let boxTmp = freshTmp()
        lines.append("    if (!\(invBox) || \(invBox)->header.cleaned_up || !\(invBox)->value) lila_panic(\"invocation has already been consumed\");")
        lines.append("    LilaInvocation* \(invTmp) = (LilaInvocation*)\(invBox)->value;")
        lines.append("    \(invBox)->value = NULL;")
        lines.append("    \(invBox)->header.cleaned_up = 1;")
        lines.append("    LilaThreadHandle* \(thrTmp) = lila_pipe_spawn(\(ctrl), \(invTmp));")
        lines.append("    lila_invocation_drop(\(invTmp));")
        lines.append("    LilaBox_thr* \(boxTmp) = (LilaBox_thr*)calloc(1, sizeof(LilaBox_thr));")
        lines.append("    if (!\(boxTmp)) lila_panic(\"out of memory\");")
        lines.append("    atomic_init(&\(boxTmp)->header.rc, 1u);")
        lines.append("    \(boxTmp)->value = \(thrTmp);")
        emitAssign(dst, boxTmp, dstType, false, &lines)
    }

    private func emitPipeCallSinkGuarded(
        dst: IRReg,
        ctrlReg: IRReg,
        sinkReg: IRReg,
        itemReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let ctrl = ctx.regName(ctrlReg)
        let sinkTy = localType(sinkReg, in: fn)
        let resolvedSink = try resolveParallelCallback(cbReg: sinkReg, in: fn)
        let itemTy = localType(itemReg, in: fn)
        let trapTmp = freshTmp()
        let okTmp = freshTmp()
        lines.append("    LilaTrapFrame \(trapTmp);")
        lines.append("    volatile bool \(okTmp) = false;")
        lines.append("    lila_trap_push(&\(trapTmp));")
        lines.append("    if (setjmp(\(trapTmp).env) == 0) {")
        switch resolvedSink {
        case .rawFn(_, let rawExpr):
            lines.append("        \(rawExpr)(\(ctx.regName(itemReg)));")
        case .erased(_, let closureExpr):
            let itemCT = ctx.cTypeName(for: itemTy)
            let clsTmp = freshTmp()
            lines.append("        LilaClosure \(clsTmp) = \(closureExpr);")
            lines.append("        ((void (*)(LilaClosureEnv*, \(itemCT)))\(clsTmp).fn)(\(clsTmp).env, \(ctx.regName(itemReg)));")
        case .direct(_, let funcID, let takesSelf, let selfPtrExpr):
            let callee = ctx.module.functions[funcID]
            var cArgs: [String] = []
            if takesSelf {
                let selfByPtr: Bool
                if case .pointer = callee.params[0].irType {
                    selfByPtr = true
                } else {
                    selfByPtr = ctx.isPassedByConstPtr(callee.params[0])
                }
                cArgs.append(selfByPtr ? selfPtrExpr : "*(\(selfPtrExpr))")
            }
            let itemParamIdx = takesSelf ? 1 : 0
            let itemByPtr = callee.params.indices.contains(itemParamIdx) && ctx.isPassedByConstPtr(callee.params[itemParamIdx])
            let _ = itemTy
            let _ = sinkTy
            cArgs.append(itemByPtr ? "&\(ctx.regName(itemReg))" : ctx.regName(itemReg))
            lines.append("        \(ctx.funcName(funcID))(\(cArgs.joined(separator: ", ")));")
        }
        lines.append("        lila_trap_pop(&\(trapTmp));")
        lines.append("        \(okTmp) = true;")
        lines.append("    } else {")
        lines.append("        lila_trap_pop(&\(trapTmp));")
        lines.append("        lila_pipe_control_record_sink_trap(\(ctrl), \(trapTmp).message ? \(trapTmp).message : \"trap\");")
        lines.append("        free(\(trapTmp).message);")
        lines.append("        lila_pipe_control_cancel(\(ctrl));")
        lines.append("        \(okTmp) = false;")
        lines.append("    }")
        lines.append("    \(ctx.regName(dst)) = \(okTmp);")
    }

    private func emitPipeArrayTakeAt(
        dst: IRReg,
        dstType: IRType,
        arrReg: IRReg,
        idxReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let (arrPtr, obj) = try pipeArrayObjAddr(reg: arrReg, in: fn)
        guard let sIdx = obj.fieldIndex(named: "storage"),
              let lIdx = obj.fieldIndex(named: "len") else {
            throw LilaCBackendError.unsupportedConstruct("Array object '\(obj.name)' missing storage/len fields")
        }
        let idx = unwrapIfLocalPtr(reg: idxReg, in: fn).expr
        let outTmp = freshTmp()
        lines.append("    if (\(idx) < 0 || \(idx) >= (\(arrPtr))->f\(lIdx)) lila_panic(\"pipeArrayTakeAt index out of bounds\");")
        lines.append("    \(ctx.cTypeName(for: dstType)) \(outTmp) = \(ctx.zeroExpr(for: dstType));")
        lines.append("    lila_buffer_take(&(\(arrPtr))->f\(sIdx), \(idx), &\(outTmp));")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitPipeOptionalPush(
        dst: IRReg,
        optReg: IRReg,
        arrReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        let optTy = localType(optReg, in: fn)
        guard case .unionType(let uid) = optTy else {
            throw LilaCBackendError.unsupportedConstruct("pipeOptionalPush expected Optional union type")
        }
        let u = ctx.module.unions[uid]
        guard let someIdx = u.variants.firstIndex(where: { $0.name == "Some" }),
              let elemField = u.variants[someIdx].fields.first else {
            throw LilaCBackendError.unsupportedConstruct("Optional union missing Some variant")
        }
        let (arrPtr, obj) = try pipeArrayObjAddr(reg: arrReg, in: fn)
        let optExpr = ctx.regName(optReg)
        lines.append("    if (\(optExpr).tag == \(someIdx)u) {")
        try emitPipeAppendValue(
            arrExpr: arrPtr,
            obj: obj,
            valueExpr: "\(optExpr).payload.v\(someIdx).f0",
            elemType: elemField.irType,
            into: &lines
        )
        lines.append("        \(ctx.regName(dst)) = true;")
        lines.append("    } else {")
        lines.append("        \(ctx.regName(dst)) = false;")
        lines.append("    }")
    }

    // MARK: - Result Materialization Helpers

    private func emitOptionalStringResult(dst: IRReg, dstType: IRType, callExpr: String, into lines: inout [String]) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("expected Optional<String> union return type")
        }
        let u = ctx.module.unions[uid]
        guard let someIdx = u.variantRoles.some, let noneIdx = u.variantRoles.none else {
            throw LilaCBackendError.unsupportedConstruct("Optional<String> missing some/none variant roles")
        }
        let sTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    LilaString* \(sTmp) = \(callExpr);")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(sTmp)) { \(outTmp).tag = \(someIdx)u; \(outTmp).payload.v\(someIdx).f0 = \(sTmp); }")
        lines.append("    else { \(outTmp).tag = \(noneIdx)u; }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func buildArrayStringExpr(bufVar: String, arrayType: IRType, outVar: String, into lines: inout [String]) throws {
        guard case .objectType(let oid) = arrayType else {
            throw LilaCBackendError.unsupportedConstruct("expected Array<String> object type")
        }
        let obj = ctx.module.objects[oid]
        guard let sIdx = obj.fieldRoles.storage, let lIdx = obj.fieldRoles.length else {
            throw LilaCBackendError.unsupportedConstruct("Array<String> missing storage/length field roles")
        }
        lines.append("    lila_obj_\(oid) \(outVar) = {0};")
        lines.append("    \(outVar).f\(sIdx) = \(bufVar);")
        lines.append("    \(outVar).f\(lIdx) = lila_buffer_len(\(bufVar));")
        if let cIdx = obj.fieldRoles.capacity {
            lines.append("    \(outVar).f\(cIdx) = lila_buffer_len(\(bufVar));")
        }
    }

    private func emitArrayStringResult(dst: IRReg, dstType: IRType, bufExpr: String, into lines: inout [String]) throws {
        let bufTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    LilaBuffer* \(bufTmp) = \(bufExpr);")
        try buildArrayStringExpr(bufVar: bufTmp, arrayType: dstType, outVar: outTmp, into: &lines)
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitFsErrorConstruction(
        errUnionType: IRType,
        codeExpr: String,
        detailExpr: String,
        outVar: String,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let errUID) = errUnionType else {
            throw LilaCBackendError.unsupportedConstruct("expected FsError union type")
        }
        let errLayout = ctx.module.unions[errUID]
        lines.append("    lila_union_\(errUID) \(outVar) = {0};")
        lines.append("    switch (\(codeExpr)) {")
        let mapping: [(IRFsErrorVariantRole, String)] = [
            (.notFound, "LILA_FS_ERR_NOT_FOUND"),
            (.permissionDenied, "LILA_FS_ERR_PERMISSION_DENIED"),
            (.alreadyExists, "LILA_FS_ERR_ALREADY_EXISTS"),
            (.isDirectory, "LILA_FS_ERR_IS_DIRECTORY"),
            (.notDirectory, "LILA_FS_ERR_NOT_DIRECTORY"),
            (.invalidUtf8, "LILA_FS_ERR_INVALID_UTF8"),
            (.ioFailure, "LILA_FS_ERR_IO_FAILURE"),
        ]
        for (role, cEnum) in mapping {
            guard let vIdx = errLayout.variantRoles.fsErrorRoles.firstIndex(where: { $0 == role }) else { continue }
            lines.append("    case \(cEnum): \(outVar).tag = \(vIdx)u; \(outVar).payload.v\(vIdx).f0 = \(detailExpr); break;")
        }
        if let ioIdx = errLayout.variantRoles.fsErrorRoles.firstIndex(where: { $0 == .ioFailure }) {
            lines.append("    default: \(outVar).tag = \(ioIdx)u; \(outVar).payload.v\(ioIdx).f0 = \(detailExpr); break;")
        } else {
            lines.append("    default: lila_panic(\"unknown FsError code\");")
        }
        lines.append("    }")
    }

    private func emitFsTextResult(dst: IRReg, dstType: IRType, callExpr: String, into lines: inout [String]) throws {
        let tmp = freshTmp()
        lines.append("    LilaFsTextRes \(tmp) = \(callExpr);")
        try emitFsTextResult(dst: dst, dstType: dstType, varName: tmp, into: &lines)
    }

    private func emitFsTextResult(dst: IRReg, dstType: IRType, varName tmp: String, into lines: inout [String]) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("expected Result<String, FsError> union type")
        }
        let u = ctx.module.unions[uid]
        guard let okIdx = u.variantRoles.ok, let errIdx = u.variantRoles.err,
              let errField = u.variants[errIdx].fields.first else {
            throw LilaCBackendError.unsupportedConstruct("Result<String, FsError> missing ok/err variant roles")
        }
        let outTmp = freshTmp()
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(tmp).ok) {")
        lines.append("        \(outTmp).tag = \(okIdx)u;")
        lines.append("        \(outTmp).payload.v\(okIdx).f0 = \(tmp).value;")
        lines.append("    } else {")
        let errTmp = freshTmp()
        try emitFsErrorConstruction(errUnionType: errField.irType, codeExpr: "\(tmp).err_code", detailExpr: "\(tmp).value", outVar: errTmp, into: &lines)
        lines.append("        \(outTmp).tag = \(errIdx)u;")
        lines.append("        \(outTmp).payload.v\(errIdx).f0 = \(errTmp);")
        lines.append("    }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitFsVoidResult(dst: IRReg, dstType: IRType, callExpr: String, into lines: inout [String]) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("expected Result<Void, FsError> union type")
        }
        let u = ctx.module.unions[uid]
        guard let okIdx = u.variantRoles.ok, let errIdx = u.variantRoles.err,
              let errField = u.variants[errIdx].fields.first else {
            throw LilaCBackendError.unsupportedConstruct("Result<Void, FsError> missing ok/err variant roles")
        }
        let tmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    LilaFsVoidRes \(tmp) = \(callExpr);")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(tmp).ok) {")
        lines.append("        \(outTmp).tag = \(okIdx)u;")
        lines.append("    } else {")
        let errTmp = freshTmp()
        try emitFsErrorConstruction(errUnionType: errField.irType, codeExpr: "\(tmp).err_code", detailExpr: "\(tmp).err_detail", outVar: errTmp, into: &lines)
        lines.append("        \(outTmp).tag = \(errIdx)u;")
        lines.append("        \(outTmp).payload.v\(errIdx).f0 = \(errTmp);")
        lines.append("    }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitFsListResult(dst: IRReg, dstType: IRType, callExpr: String, into lines: inout [String]) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("expected Result<Array<String>, FsError> union type")
        }
        let u = ctx.module.unions[uid]
        guard let okIdx = u.variantRoles.ok, let errIdx = u.variantRoles.err,
              let okField = u.variants[okIdx].fields.first,
              let errField = u.variants[errIdx].fields.first else {
            throw LilaCBackendError.unsupportedConstruct("Result<Array<String>, FsError> missing ok/err variant roles")
        }
        let tmp = freshTmp()
        let outTmp = freshTmp()
        let arrTmp = freshTmp()
        lines.append("    LilaFsListRes \(tmp) = \(callExpr);")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(tmp).ok) {")
        try buildArrayStringExpr(bufVar: "\(tmp).entries", arrayType: okField.irType, outVar: arrTmp, into: &lines)
        lines.append("        \(outTmp).tag = \(okIdx)u;")
        lines.append("        \(outTmp).payload.v\(okIdx).f0 = \(arrTmp);")
        lines.append("    } else {")
        let errTmp = freshTmp()
        try emitFsErrorConstruction(errUnionType: errField.irType, codeExpr: "\(tmp).err_code", detailExpr: "\(tmp).err_detail", outVar: errTmp, into: &lines)
        lines.append("        \(outTmp).tag = \(errIdx)u;")
        lines.append("        \(outTmp).payload.v\(errIdx).f0 = \(errTmp);")
        lines.append("    }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    // MARK: - Channel Materialization Helpers

    private func emitChannelCreate(
        dst: IRReg,
        dstType: IRType,
        family: String,
        capExpr: String,
        into lines: inout [String]
    ) throws {
        guard case .structType(let sid) = dstType,
              ctx.module.structs.indices.contains(sid),
              let firstField = ctx.module.structs[sid].fields.first,
              case .channelHandle(let elem) = firstField.irType else {
            throw LilaCBackendError.unsupportedConstruct("channel create expected 2-tuple of __ChannelHandle")
        }
        let eKey = ctx.typeKey(for: elem)
        let eCT = ctx.cTypeName(for: elem)
        let dropFn = (ctx.module.typeNeedsDrop(elem) || ctx.needsCRelease(elem) || CBackendContext.isInvocationOrThreadHandle(elem))
            ? "lila_drop_void_\(eKey)" : "NULL"
        let pairTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    LilaChannelPair \(pairTmp) = lila_channel_create_pair(\(family), \(capExpr), sizeof(\(eCT)), \(dropFn));")
        lines.append("    lila_struct_\(sid) \(outTmp) = {0};")
        lines.append("    \(outTmp).f0 = \(pairTmp).sender;")
        lines.append("    \(outTmp).f1 = \(pairTmp).receiver;")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitChannelSend(
        dst: IRReg,
        dstType: IRType,
        epReg: IRReg,
        valReg: IRReg,
        cFn: String,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("channel send expected SendResult union")
        }
        let u = ctx.module.unions[uid]
        guard let sentIdx = u.variantRoles.sent, let discIdx = u.variantRoles.disconnected else {
            throw LilaCBackendError.unsupportedConstruct("SendResult missing sent/disconnected variant roles")
        }
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let valType = localType(valReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        let outTmp = freshTmp()
        if ctx.isCManagedRC(valType) {
            lines.append("    \(ctx.cTypeName(for: valType)) \(valTmp) = lila_retain_\(ctx.typeKey(for: valType))(\(ctx.regName(valReg)));")
        } else {
            lines.append("    \(ctx.cTypeName(for: valType)) \(valTmp) = \(ctx.regName(valReg));")
        }
        lines.append("    LilaChanSendStatus \(stTmp) = \(cFn)(\(ep), &\(valTmp));")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(stTmp) == LILA_CHAN_SEND_SENT) { \(outTmp).tag = \(sentIdx)u; }")
        lines.append("    else { \(outTmp).tag = \(discIdx)u; \(outTmp).payload.v\(discIdx).f0 = \(valTmp); }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitChannelTrySend(
        dst: IRReg,
        dstType: IRType,
        epReg: IRReg,
        valReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("channel trySend expected TrySendResult union")
        }
        let u = ctx.module.unions[uid]
        guard let sentIdx = u.variantRoles.sent,
              let fullIdx = u.variantRoles.full,
              let discIdx = u.variantRoles.disconnected else {
            throw LilaCBackendError.unsupportedConstruct("TrySendResult missing sent/full/disconnected variant roles")
        }
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let valType = localType(valReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        let outTmp = freshTmp()
        if ctx.isCManagedRC(valType) {
            lines.append("    \(ctx.cTypeName(for: valType)) \(valTmp) = lila_retain_\(ctx.typeKey(for: valType))(\(ctx.regName(valReg)));")
        } else {
            lines.append("    \(ctx.cTypeName(for: valType)) \(valTmp) = \(ctx.regName(valReg));")
        }
        lines.append("    LilaChanTrySendStatus \(stTmp) = lila_channel_try_send(\(ep), &\(valTmp));")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(stTmp) == LILA_CHAN_TRYSEND_SENT) { \(outTmp).tag = \(sentIdx)u; }")
        lines.append("    else if (\(stTmp) == LILA_CHAN_TRYSEND_FULL) { \(outTmp).tag = \(fullIdx)u; \(outTmp).payload.v\(fullIdx).f0 = \(valTmp); }")
        lines.append("    else { \(outTmp).tag = \(discIdx)u; \(outTmp).payload.v\(discIdx).f0 = \(valTmp); }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitChannelRecv(
        dst: IRReg,
        dstType: IRType,
        epReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("channel recv expected RecvResult union")
        }
        let u = ctx.module.unions[uid]
        guard let valIdx = u.variantRoles.value, let closedIdx = u.variantRoles.closed else {
            throw LilaCBackendError.unsupportedConstruct("RecvResult missing value/closed variant roles")
        }
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let elemType = channelElemType(fromEndpoint: epReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    \(ctx.cTypeName(for: elemType)) \(valTmp) = \(ctx.zeroExpr(for: elemType));")
        lines.append("    LilaChanRecvStatus \(stTmp) = lila_channel_recv(\(ep), &\(valTmp));")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(stTmp) == LILA_CHAN_RECV_VALUE) { \(outTmp).tag = \(valIdx)u; \(outTmp).payload.v\(valIdx).f0 = \(valTmp); }")
        lines.append("    else { \(outTmp).tag = \(closedIdx)u; }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }

    private func emitChannelTryRecv(
        dst: IRReg,
        dstType: IRType,
        epReg: IRReg,
        fn: IRFunction,
        into lines: inout [String]
    ) throws {
        guard case .unionType(let uid) = dstType else {
            throw LilaCBackendError.unsupportedConstruct("channel tryRecv expected TryRecvResult union")
        }
        let u = ctx.module.unions[uid]
        guard let valIdx = u.variantRoles.value,
              let emptyIdx = u.variantRoles.empty,
              let closedIdx = u.variantRoles.closed else {
            throw LilaCBackendError.unsupportedConstruct("TryRecvResult missing value/empty/closed variant roles")
        }
        let ep = try channelEndpointExpr(reg: epReg, in: fn)
        let elemType = channelElemType(fromEndpoint: epReg, in: fn)
        let valTmp = freshTmp()
        let stTmp = freshTmp()
        let outTmp = freshTmp()
        lines.append("    \(ctx.cTypeName(for: elemType)) \(valTmp) = \(ctx.zeroExpr(for: elemType));")
        lines.append("    LilaChanTryRecvStatus \(stTmp) = lila_channel_try_recv(\(ep), &\(valTmp));")
        lines.append("    lila_union_\(uid) \(outTmp) = {0};")
        lines.append("    if (\(stTmp) == LILA_CHAN_TRYRECV_VALUE) { \(outTmp).tag = \(valIdx)u; \(outTmp).payload.v\(valIdx).f0 = \(valTmp); }")
        lines.append("    else if (\(stTmp) == LILA_CHAN_TRYRECV_EMPTY) { \(outTmp).tag = \(emptyIdx)u; }")
        lines.append("    else { \(outTmp).tag = \(closedIdx)u; }")
        emitAssign(dst, outTmp, dstType, false, &lines)
    }
}
