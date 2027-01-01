// CTypeAndHelperEmitter.swift
//
// Emits C11 type declarations/definitions, wrapper boxes/cells/slots, and
// synthesized retain/release, drop, GC trace, equality, and formatting helpers.

import Foundation

final class CTypeAndHelperEmitter {
    private let ctx: CBackendContext

    init(context: CBackendContext) {
        self.ctx = context
    }

    func emitTypesDeclarationsAndHelpers(
        closureThunkFuncIDs: Set<IRFuncID>,
        rawFnThunkFuncIDs: Set<IRFuncID>,
        invocationFuncIDs: Set<IRFuncID>
    ) throws -> String {
        var lines: [String] = []
        emitForwardTypeDecls(into: &lines)
        emitNominalTypeDefs(into: &lines)
        emitWrapperTypeDefs(into: &lines)
        emitStringLiterals(into: &lines)
        emitFunctionForwardDecls(closureThunkFuncIDs: closureThunkFuncIDs, rawFnThunkFuncIDs: rawFnThunkFuncIDs, into: &lines)
        emitHelperForwardDecls(into: &lines)
        emitRetainReleaseHelpers(into: &lines)
        emitDropHelpers(into: &lines)
        emitRecBoxHelpers(into: &lines)
        emitSyncDropHelpers(into: &lines)
        emitTraceHelpers(into: &lines)
        emitEqHelpers(into: &lines)
        emitFmtHelpers(into: &lines)
        emitInvocationHelpers(invocationFuncIDs: invocationFuncIDs, into: &lines)
        return lines.joined(separator: "\n")
    }

    // MARK: - Forward Declarations & Concrete Struct/Union Definitions

    private func emitForwardTypeDecls(into lines: inout [String]) {
        lines.append("/* Forward declarations */")
        for sid in ctx.nonComptimeStructIDs.sorted() {
            lines.append("typedef struct lila_struct_\(sid) lila_struct_\(sid);")
        }
        for oid in ctx.nonComptimeObjectIDs.sorted() {
            lines.append("typedef struct lila_obj_\(oid) lila_obj_\(oid);")
        }
        for oid in ctx.nonComptimeSyncObjectIDs.sorted() {
            lines.append("typedef struct lila_sync_\(oid) lila_sync_\(oid);")
        }
        for uid in ctx.nonComptimeUnionIDs.sorted() {
            lines.append("typedef struct lila_union_\(uid) lila_union_\(uid);")
        }
        for key in ctx.recBoxFieldTypes().keys.sorted() {
            lines.append("typedef struct LilaRecBox_\(key) LilaRecBox_\(key);")
        }
        for key in ctx.boxTypes.keys.sorted() {
            lines.append("typedef struct LilaBox_\(key) LilaBox_\(key);")
        }
        for key in ctx.cellTypes.keys.sorted() {
            lines.append("typedef struct LilaCell_\(key) LilaCell_\(key);")
        }
        for key in ctx.slotTypes.keys.sorted() {
            lines.append("typedef struct LilaSlot_\(key) LilaSlot_\(key);")
        }
        for key in ctx.rawFnPtrTypedefs.keys.sorted() {
            guard let sig = ctx.rawFnPtrTypedefs[key] else { continue }
            let ret = ctx.cTypeName(for: sig.returnType, isReturn: true)
            let params = sig.params.isEmpty ? "void" : sig.params.map { ctx.cTypeName(for: $0) }.joined(separator: ", ")
            lines.append("typedef \(ret) (*LilaFnPtr_\(key))(\(params));")
        }
        lines.append("")
    }

    private func emitNominalTypeDefs(into lines: inout [String]) {
        lines.append("/* Nominal type definitions */")
        for ref in ctx.orderedNominalDecls {
            switch ref {
            case .structType(let sid):
                let st = ctx.module.structs[sid]
                lines.append("/* struct \(st.name) */")
                lines.append("struct lila_struct_\(sid) {")
                if st.fields.isEmpty {
                    lines.append("    uint8_t _dummy;")
                } else {
                    for (idx, field) in st.fields.enumerated() {
                        lines.append("    \(ctx.cTypeName(for: field.irType)) f\(idx); /* \(field.name) */")
                    }
                }
                lines.append("};")
            case .objectType(let oid):
                let obj = ctx.module.objects[oid]
                lines.append("/* \(obj.isIsolated ? "isolated object" : "object") \(obj.name) */")
                lines.append("struct lila_obj_\(oid) {")
                if obj.isIsolated {
                    lines.append("    LilaRegion* _region;")
                }
                if obj.fields.isEmpty && !obj.isIsolated {
                    lines.append("    uint8_t _dummy;")
                } else {
                    for (idx, field) in obj.fields.enumerated() {
                        lines.append("    \(ctx.cTypeName(for: field.irType)) f\(idx); /* \(field.name) */")
                    }
                }
                lines.append("};")
            case .unionType(let uid):
                let u = ctx.module.unions[uid]
                lines.append("/* union \(u.name) */")
                lines.append("struct lila_union_\(uid) {")
                lines.append("    uint32_t tag;")
                lines.append("    union {")
                var hasPayloadField = false
                for (vIdx, variant) in u.variants.enumerated() {
                    guard !variant.fields.isEmpty else { continue }
                    hasPayloadField = true
                    lines.append("        struct {")
                    for (fIdx, field) in variant.fields.enumerated() {
                        if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                            lines.append("            \(ctx.recBoxTypeName(for: field.irType))* f\(fIdx); /* \(field.name) */")
                        } else {
                            lines.append("            \(ctx.cTypeName(for: field.irType)) f\(fIdx); /* \(field.name) */")
                        }
                    }
                    lines.append("        } v\(vIdx); /* \(variant.name) */")
                }
                if !hasPayloadField {
                    lines.append("        uint8_t _empty;")
                }
                lines.append("    } payload;")
                lines.append("};")
            }
        }
        for oid in ctx.nonComptimeSyncObjectIDs.sorted() {
            let obj = ctx.module.objects[oid]
            lines.append("/* synchronized object \(obj.name) */")
            lines.append("struct lila_sync_\(oid) {")
            lines.append("    LilaSyncHeader _hdr;")
            for (idx, field) in obj.fields.enumerated() {
                lines.append("    \(ctx.cTypeName(for: field.irType)) f\(idx); /* \(field.name) */")
            }
            lines.append("};")
        }
        emitRecBoxTypeDefs(into: &lines)
        lines.append("")
    }

    private func emitRecBoxTypeDefs(into lines: inout [String]) {
        let boxes = ctx.recBoxFieldTypes()
        guard !boxes.isEmpty else { return }
        lines.append("/* Recursive union heap indirection boxes */")
        for key in boxes.keys.sorted() {
            guard let inner = boxes[key] else { continue }
            lines.append("struct LilaRecBox_\(key) { atomic_uint rc; \(ctx.cTypeName(for: inner)) value; };")
        }
    }

    private func emitWrapperTypeDefs(into lines: inout [String]) {
        lines.append("/* Heap box, capture cell, and region slot wrappers */")
        for key in ctx.boxTypes.keys.sorted() {
            guard let inner = ctx.boxTypes[key] else { continue }
            lines.append("struct LilaBox_\(key) { LilaBoxHeader header; \(ctx.cTypeName(for: inner)) value; };")
        }
        for key in ctx.cellTypes.keys.sorted() {
            guard let inner = ctx.cellTypes[key] else { continue }
            lines.append("struct LilaCell_\(key) { LilaCellHeader header; \(ctx.cTypeName(for: inner)) value; };")
        }
        for key in ctx.slotTypes.keys.sorted() {
            guard let inner = ctx.slotTypes[key] else { continue }
            lines.append("struct LilaSlot_\(key) { LilaRegionSlotHeader header; \(ctx.cTypeName(for: inner)) value; };")
        }
        lines.append("")
    }

    private func emitStringLiterals(into lines: inout [String]) {
        guard !ctx.stringLiterals.isEmpty else { return }
        lines.append("/* Interned immortal string literals */")
        for entry in ctx.stringLiterals {
            let utf8Bytes = Array(entry.value.utf8)
            let escaped = Self.escapeCStringBytes(utf8Bytes)
            lines.append("LILA_DEFINE_STR_LIT(\(entry.symbol), \"\(escaped)\", \(utf8Bytes.count));")
        }
        lines.append("")
    }

    private func emitFunctionForwardDecls(
        closureThunkFuncIDs: Set<IRFuncID>,
        rawFnThunkFuncIDs: Set<IRFuncID>,
        into lines: inout [String]
    ) {
        lines.append("/* Reachable LILA function declarations */")
        for fid in ctx.orderedReachableFuncIDs {
            let fn = ctx.module.functions[fid]
            lines.append("static \(functionSignature(fn, name: ctx.funcName(fid)));")
        }
        for fid in closureThunkFuncIDs.sorted() {
            let fn = ctx.module.functions[fid]
            lines.append("static \(thunkSignature(fn, name: ctx.thunkName(fid)));")
        }
        for fid in rawFnThunkFuncIDs.sorted() {
            let fn = ctx.module.functions[fid]
            lines.append("static \(rawThunkSignature(fn, name: ctx.rawThunkName(fid)));")
        }
        lines.append("")
    }

    func functionSignature(_ fn: IRFunction, name: String) -> String {
        let ret = ctx.cTypeName(for: fn.returnIRType, isReturn: true)
        var params: [String] = []
        if fn.captureCount > 0 {
            params.append("LilaClosureEnv* _env")
        }
        for (idx, param) in fn.params.enumerated() {
            let ct = ctx.cTypeName(for: param.irType)
            if ctx.isPassedByConstPtr(param) {
                params.append("\(ct)* p\(idx)")
            } else {
                params.append("\(ct) p\(idx)")
            }
        }
        let paramList = params.isEmpty ? "void" : params.joined(separator: ", ")
        return "\(ret) \(name)(\(paramList))"
    }

    func thunkSignature(_ fn: IRFunction, name: String) -> String {
        let ret = ctx.cTypeName(for: fn.returnIRType, isReturn: true)
        var params: [String] = ["LilaClosureEnv* _env"]
        for (idx, param) in fn.params.enumerated() {
            params.append("\(ctx.cTypeName(for: param.irType)) p\(idx)")
        }
        return "\(ret) \(name)(\(params.joined(separator: ", ")))"
    }

    func rawThunkSignature(_ fn: IRFunction, name: String) -> String {
        let ret = ctx.cTypeName(for: fn.returnIRType, isReturn: true)
        var params: [String] = []
        for (idx, param) in fn.params.enumerated() {
            params.append("\(ctx.cTypeName(for: param.irType)) p\(idx)")
        }
        let paramList = params.isEmpty ? "void" : params.joined(separator: ", ")
        return "\(ret) \(name)(\(paramList))"
    }

    // MARK: - Helper Forward Declarations

    private func emitHelperForwardDecls(into lines: inout [String]) {
        lines.append("/* Synthesized lifecycle, trace, equality, and formatting helper declarations */")
        for key in ctx.recBoxFieldTypes().keys.sorted() {
            lines.append("static LilaRecBox_\(key)* lila_recbox_retain_\(key)(LilaRecBox_\(key)* b);")
            lines.append("static void lila_recbox_release_\(key)(LilaRecBox_\(key)** bp);")
        }
        for key in ctx.retainReleaseTypes.keys.sorted() {
            guard let ty = ctx.retainReleaseTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static \(ct) lila_retain_\(key)(\(ct) v);")
            lines.append("static void lila_release_\(key)(\(ct)* v);")
        }
        for key in ctx.retainVoidTypes.keys.sorted() {
            lines.append("static void lila_retain_void_\(key)(void* p);")
        }
        for key in ctx.dropTypes.keys.sorted() {
            guard let ty = ctx.dropTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static void lila_drop_\(key)(\(ct)* v);")
            lines.append("static void lila_drop_void_\(key)(void* p);")
        }
        for oid in ctx.nonComptimeSyncObjectIDs.sorted() {
            lines.append("static void lila_sync_drop_\(oid)(void* p);")
        }
        for key in ctx.traceTypes.keys.sorted() {
            lines.append("static void lila_trace_\(key)(void* addr, LilaRegion* target, uint64_t epoch);")
        }
        for key in ctx.eqTypes.keys.sorted() {
            guard let ty = ctx.eqTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static bool lila_eq_\(key)(\(ct) a, \(ct) b);")
        }
        for key in ctx.bufferEqElemTypes.keys.sorted() {
            lines.append("static bool lila_eq_void_\(key)(const void* a, const void* b);")
        }
        for key in ctx.fmtTypes.keys.sorted() {
            guard let ty = ctx.fmtTypes[key], !Self.isRuntimeProvidedFmtType(ty) else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static LilaString* lila_fmt_\(key)(\(ct) v);")
        }
        for key in ctx.bufferFmtElemTypes.keys.sorted() {
            lines.append("static LilaString* lila_fmt_void_\(key)(const void* p);")
        }
        lines.append("")
    }

    // MARK: - Retain / Release Helpers

    private func emitRetainReleaseHelpers(into lines: inout [String]) {
        lines.append("/* Retain / release helpers */")
        for key in ctx.retainReleaseTypes.keys.sorted() {
            guard let ty = ctx.retainReleaseTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static \(ct) lila_retain_\(key)(\(ct) v) {")
            emitRetainBody(ty, into: &lines)
            lines.append("    return v;")
            lines.append("}")
            lines.append("static void lila_release_\(key)(\(ct)* v) {")
            emitReleaseBody(ty, into: &lines)
            lines.append("}")
        }
        for key in ctx.retainVoidTypes.keys.sorted() {
            guard let ty = ctx.retainVoidTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static void lila_retain_void_\(key)(void* p) {")
            lines.append("    \(ct)* _vp = (\(ct)*)p;")
            lines.append("    *_vp = lila_retain_\(key)(*_vp);")
            lines.append("}")
        }
        lines.append("")
    }

    private func emitRetainBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .string:
            lines.append("    lila_string_retain(v);")
        case .buffer, .moveRoot:
            lines.append("    lila_buffer_retain(v);")
        case .captureCell:
            lines.append("    lila_cell_retain(&v->header);")
        case .erasedClosure:
            lines.append("    lila_closure_retain(v);")
        case .syncObjectType:
            lines.append("    lila_sync_retain(v);")
        case .channelHandle:
            lines.append("    lila_channel_endpoint_retain(v);")
        case .pipeControlHandle:
            lines.append("    lila_pipe_control_retain(v);")
        case .pendingHandle:
            lines.append("    lila_parallel_task_retain(v);")
        case .pointer(let kind, _):
            if kind == .multiple(isMutable: false) {
                lines.append("    if (v) atomic_fetch_add_explicit(&v->header.rc, 1u, memory_order_relaxed);")
            }
        case .structType(let sid):
            for (idx, f) in ctx.module.structs[sid].fields.enumerated() where ctx.needsCRelease(f.irType) {
                lines.append("    v.f\(idx) = lila_retain_\(ctx.typeKey(for: f.irType))(v.f\(idx));")
            }
        case .objectType(let oid):
            for (idx, f) in ctx.module.objects[oid].fields.enumerated() where ctx.needsCRelease(f.irType) {
                lines.append("    v.f\(idx) = lila_retain_\(ctx.typeKey(for: f.irType))(v.f\(idx));")
            }
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            lines.append("    switch (v.tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                let relFields = variant.fields.enumerated().filter { fIdx, field in
                    ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)
                        || ctx.needsCRelease(field.irType)
                }
                guard !relFields.isEmpty else { continue }
                lines.append("    case \(vIdx)u:")
                for (fIdx, field) in relFields {
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        lines.append("        v.payload.v\(vIdx).f\(fIdx) = lila_recbox_retain_\(ctx.typeKey(for: field.irType))(v.payload.v\(vIdx).f\(fIdx));")
                    } else {
                        lines.append("        v.payload.v\(vIdx).f\(fIdx) = lila_retain_\(ctx.typeKey(for: field.irType))(v.payload.v\(vIdx).f\(fIdx));")
                    }
                }
                lines.append("        break;")
            }
            lines.append("    default: break;")
            lines.append("    }")
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref:
            break
        }
    }

    private func emitReleaseBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .string:
            lines.append("    lila_string_release(*v); *v = NULL;")
        case .buffer, .moveRoot:
            lines.append("    lila_buffer_release(*v); *v = NULL;")
        case .captureCell:
            lines.append("    lila_cell_release(&(*v)->header); *v = NULL;")
        case .erasedClosure:
            lines.append("    lila_closure_release(v, true);")
        case .syncObjectType:
            lines.append("    lila_sync_release(*v); *v = NULL;")
        case .channelHandle:
            lines.append("    lila_channel_endpoint_release(*v); *v = NULL;")
        case .pipeControlHandle:
            lines.append("    lila_pipe_control_release(*v); *v = NULL;")
        case .pendingHandle:
            lines.append("    lila_parallel_task_release(*v); *v = NULL;")
        case .pointer(let kind, let pointee):
            if kind == .multiple(isMutable: false) {
                let pKey = ctx.typeKey(for: pointee)
                lines.append("    LilaBox_\(pKey)* _box = *v; *v = NULL;")
                lines.append("    if (_box && atomic_fetch_sub_explicit(&_box->header.rc, 1u, memory_order_acq_rel) == 1u) {")
                if ctx.module.typeNeedsDrop(pointee) || ctx.needsCRelease(pointee) || CBackendContext.isInvocationOrThreadHandle(pointee) {
                    lines.append("        if (!_box->header.cleaned_up) { _box->header.cleaned_up = 1; lila_drop_\(pKey)(&_box->value); }")
                }
                lines.append("        free(_box);")
                lines.append("    }")
            }
        case .structType(let sid):
            for (idx, f) in ctx.module.structs[sid].fields.enumerated().reversed() where ctx.needsCRelease(f.irType) {
                lines.append("    lila_release_\(ctx.typeKey(for: f.irType))(&v->f\(idx));")
            }
        case .objectType(let oid):
            for (idx, f) in ctx.module.objects[oid].fields.enumerated().reversed() where ctx.needsCRelease(f.irType) {
                lines.append("    lila_release_\(ctx.typeKey(for: f.irType))(&v->f\(idx));")
            }
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            lines.append("    switch (v->tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                let relFields = variant.fields.enumerated().reversed().filter { fIdx, field in
                    ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)
                        || ctx.needsCRelease(field.irType)
                }
                guard !relFields.isEmpty else { continue }
                lines.append("    case \(vIdx)u:")
                for (fIdx, field) in relFields {
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        lines.append("        lila_recbox_release_\(ctx.typeKey(for: field.irType))(&v->payload.v\(vIdx).f\(fIdx));")
                    } else {
                        lines.append("        lila_release_\(ctx.typeKey(for: field.irType))(&v->payload.v\(vIdx).f\(fIdx));")
                    }
                }
                lines.append("        break;")
            }
            lines.append("    default: break;")
            lines.append("    }")
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .invocation, .threadHandle, .function,
             .reflectDescriptor, .invocationInfo, .ref:
            break
        }
    }

    // MARK: - Recursive Union Box Helpers

    private func emitRecBoxHelpers(into lines: inout [String]) {
        let boxes = ctx.recBoxFieldTypes()
        guard !boxes.isEmpty else { return }
        lines.append("/* Recursive union box retain/release helpers */")
        for key in boxes.keys.sorted() {
            guard let inner = boxes[key] else { continue }
            let box = "LilaRecBox_\(key)"
            lines.append("static \(box)* lila_recbox_retain_\(key)(\(box)* b) {")
            lines.append("    if (b) atomic_fetch_add_explicit(&b->rc, 1u, memory_order_relaxed);")
            lines.append("    return b;")
            lines.append("}")
            lines.append("static void lila_recbox_release_\(key)(\(box)** bp) {")
            lines.append("    if (!bp || !*bp) return;")
            lines.append("    \(box)* _b = *bp; *bp = NULL;")
            lines.append("    if (atomic_fetch_sub_explicit(&_b->rc, 1u, memory_order_acq_rel) == 1u) {")
            if ctx.module.typeNeedsDrop(inner) {
                lines.append("        lila_drop_\(key)(&_b->value);")
            } else if ctx.needsCRelease(inner) {
                lines.append("        lila_release_\(key)(&_b->value);")
            }
            lines.append("        free(_b);")
            lines.append("    }")
            lines.append("}")
        }
        lines.append("")
    }

    // MARK: - Drop Helpers (Deinit + Reverse Fields + Region Dispose)

    private func emitDropHelpers(into lines: inout [String]) {
        lines.append("/* Deterministic drop / deinit helpers */")
        for key in ctx.dropTypes.keys.sorted() {
            guard let ty = ctx.dropTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static void lila_drop_\(key)(\(ct)* v) {")
            lines.append("    if (!v) return;")
            emitDropBody(ty, into: &lines)
            lines.append("}")
            lines.append("static void lila_drop_void_\(key)(void* p) {")
            lines.append("    lila_drop_\(key)((\(ct)*)p);")
            lines.append("}")
        }
        lines.append("")
    }

    private func emitFieldDropOrRelease(_ fieldType: IRType, expr: String, into lines: inout [String]) {
        let key = ctx.typeKey(for: fieldType)
        if ctx.module.typeNeedsDrop(fieldType) {
            lines.append("    lila_drop_\(key)(\(expr));")
        } else if ctx.needsCRelease(fieldType) {
            lines.append("    lila_release_\(key)(\(expr));")
        }
    }

    private func emitDropBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .structType(let sid):
            let st = ctx.module.structs[sid]
            if let deinitID = st.deinitFunc, ctx.reachableFuncIDs.contains(deinitID) {
                lines.append("    \(ctx.funcName(deinitID))(v);")
            }
            for (idx, field) in st.fields.enumerated().reversed() {
                emitFieldDropOrRelease(field.irType, expr: "&v->f\(idx)", into: &lines)
            }
        case .objectType(let oid):
            let obj = ctx.module.objects[oid]
            if let deinitID = obj.deinitFunc, ctx.reachableFuncIDs.contains(deinitID) {
                lines.append("    \(ctx.funcName(deinitID))(v);")
            }
            for (idx, field) in obj.fields.enumerated().reversed() {
                emitFieldDropOrRelease(field.irType, expr: "&v->f\(idx)", into: &lines)
            }
            if obj.isIsolated {
                lines.append("    if (v->_region) { lila_region_dispose(v->_region); v->_region = NULL; }")
            }
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            let hasSynthesizedDrop = u.deinitFunc.map { ctx.reachableFuncIDs.contains($0) } ?? false
            if let deinitID = u.deinitFunc, hasSynthesizedDrop {
                lines.append("    \(ctx.funcName(deinitID))(v);")
            }
            lines.append("    switch (v->tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                let targetFields = variant.fields.enumerated().reversed().filter { fIdx, field in
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        return true
                    }
                    if hasSynthesizedDrop {
                        return ctx.isRCOnlyManaged(field.irType)
                    }
                    return ctx.module.typeNeedsDrop(field.irType) || ctx.needsCRelease(field.irType)
                }
                guard !targetFields.isEmpty else { continue }
                lines.append("    case \(vIdx)u:")
                for (fIdx, field) in targetFields {
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        lines.append("        lila_recbox_release_\(ctx.typeKey(for: field.irType))(&v->payload.v\(vIdx).f\(fIdx));")
                    } else {
                        emitFieldDropOrRelease(field.irType, expr: "&v->payload.v\(vIdx).f\(fIdx)", into: &lines)
                    }
                }
                lines.append("        break;")
            }
            lines.append("    default: break;")
            lines.append("    }")
        case .pointer(let kind, let pointee):
            let pKey = ctx.typeKey(for: pointee)
            switch kind {
            case .single:
                lines.append("    LilaBox_\(pKey)* _box = *v; *v = NULL;")
                lines.append("    if (_box && !_box->header.cleaned_up) {")
                lines.append("        _box->header.cleaned_up = 1;")
                if case .erasedClosure = pointee {
                    lines.append("        lila_closure_release_unique(&_box->value, true);")
                    lines.append("        free(_box);")
                } else {
                    if ctx.module.typeNeedsDrop(pointee) || ctx.needsCRelease(pointee) || CBackendContext.isInvocationOrThreadHandle(pointee) {
                        lines.append("        lila_drop_\(pKey)(&_box->value);")
                    }
                    lines.append("        if (atomic_fetch_sub_explicit(&_box->header.rc, 1u, memory_order_acq_rel) == 1u) free(_box);")
                }
                lines.append("    }")
            case .multiple(isMutable: false):
                lines.append("    lila_release_\(ctx.typeKey(for: ty))(v);")
            case .multiple(isMutable: true), .local, .sync:
                break
            }
        case .string:
            lines.append("    lila_string_release(*v); *v = NULL;")
        case .buffer, .moveRoot:
            lines.append("    lila_buffer_release(*v); *v = NULL;")
        case .captureCell:
            lines.append("    lila_cell_release(&(*v)->header); *v = NULL;")
        case .erasedClosure:
            lines.append("    lila_closure_release(v, true);")
        case .syncObjectType:
            lines.append("    lila_sync_release(*v); *v = NULL;")
        case .channelHandle:
            lines.append("    lila_channel_endpoint_release(*v); *v = NULL;")
        case .pipeControlHandle:
            lines.append("    lila_pipe_control_release(*v); *v = NULL;")
        case .pendingHandle:
            lines.append("    lila_parallel_task_release(*v); *v = NULL;")
        case .invocation:
            lines.append("    if (*v) { lila_invocation_drop((LilaInvocation*)*v); *v = NULL; }")
        case .threadHandle:
            lines.append("    if (*v) { lila_thread_handle_drop((LilaThreadHandle*)*v); *v = NULL; }")
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .reflectDescriptor, .invocationInfo, .ref:
            break
        }
    }

    private func emitSyncDropHelpers(into lines: inout [String]) {
        guard !ctx.nonComptimeSyncObjectIDs.isEmpty else { return }
        lines.append("/* Synchronized object finalizers (run when handle rc hits 0) */")
        for oid in ctx.nonComptimeSyncObjectIDs.sorted() {
            let obj = ctx.module.objects[oid]
            lines.append("static void lila_sync_drop_\(oid)(void* p) {")
            lines.append("    lila_sync_\(oid)* v = (lila_sync_\(oid)*)p;")
            lines.append("    if (!v) return;")
            if let deinitID = obj.deinitFunc, ctx.reachableFuncIDs.contains(deinitID) {
                lines.append("    \(ctx.funcName(deinitID))(&v);")
            }
            for (idx, field) in obj.fields.enumerated().reversed() {
                emitFieldDropOrRelease(field.irType, expr: "&v->f\(idx)", into: &lines)
            }
            lines.append("}")
        }
        lines.append("")
    }

    // MARK: - GC Trace Helpers (Stage 2b)

    private func emitTraceHelpers(into lines: inout [String]) {
        lines.append("/* Per-region mark-and-sweep GC trace helpers */")
        for key in ctx.traceTypes.keys.sorted() {
            guard let ty = ctx.traceTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static void lila_trace_\(key)(void* addr, LilaRegion* target, uint64_t epoch) {")
            lines.append("    if (!addr) return;")
            lines.append("    \(ct)* v = (\(ct)*)addr;")
            emitTraceBody(ty, into: &lines)
            lines.append("}")
        }
        lines.append("")
    }

    private func emitTraceBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .pointer(let kind, let pointee):
            let pKey = ctx.typeKey(for: pointee)
            switch kind {
            case .multiple(isMutable: true):
                lines.append("    if (*v) lila_region_mark_slot(&(*v)->header, target, epoch);")
            case .single, .multiple(isMutable: false):
                if ctx.mayReachRegionSlot(pointee) {
                    lines.append("    if (*v && !(*v)->header.cleaned_up) lila_trace_\(pKey)(&(*v)->value, target, epoch);")
                }
            case .local:
                if ctx.mayReachRegionSlot(pointee) {
                    lines.append("    if (*v) lila_trace_\(pKey)(*v, target, epoch);")
                }
            case .sync:
                break
            }
        case .ref(let inner):
            if ctx.mayReachRegionSlot(inner) {
                lines.append("    if (*v) lila_trace_\(ctx.typeKey(for: inner))(*v, target, epoch);")
            }
        case .captureCell(let inner):
            if ctx.mayReachRegionSlot(inner) {
                lines.append("    if (*v && !(*v)->header.value_dropped) lila_trace_\(ctx.typeKey(for: inner))(&(*v)->value, target, epoch);")
            }
        case .erasedClosure:
            lines.append("    lila_closure_trace(v, target, epoch);")
        case .function:
            break
        case .buffer, .moveRoot:
            lines.append("    lila_buffer_trace(*v, target, epoch);")
        case .structType(let sid):
            for (idx, field) in ctx.module.structs[sid].fields.enumerated() where ctx.mayReachRegionSlot(field.irType) {
                lines.append("    lila_trace_\(ctx.typeKey(for: field.irType))(&v->f\(idx), target, epoch);")
            }
        case .objectType(let oid):
            let obj = ctx.module.objects[oid]
            for (idx, field) in obj.fields.enumerated() where ctx.mayReachRegionSlot(field.irType) {
                lines.append("    lila_trace_\(ctx.typeKey(for: field.irType))(&v->f\(idx), target, epoch);")
            }
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            lines.append("    switch (v->tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                let fields = variant.fields.enumerated().filter { fIdx, field in
                    ctx.mayReachRegionSlot(field.irType)
                        || ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)
                }
                guard !fields.isEmpty else { continue }
                lines.append("    case \(vIdx)u:")
                for (fIdx, field) in fields {
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        lines.append("        if (v->payload.v\(vIdx).f\(fIdx)) lila_trace_\(ctx.typeKey(for: field.irType))(&v->payload.v\(vIdx).f\(fIdx)->value, target, epoch);")
                    } else {
                        lines.append("        lila_trace_\(ctx.typeKey(for: field.irType))(&v->payload.v\(vIdx).f\(fIdx), target, epoch);")
                    }
                }
                lines.append("        break;")
            }
            lines.append("    default: break;")
            lines.append("    }")
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .syncObjectType, .channelHandle, .pipeControlHandle, .pendingHandle, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo:
            break
        }
    }

    // MARK: - Synthesized Structural Equality Helpers

    private func emitEqHelpers(into lines: inout [String]) {
        lines.append("/* Synthesized equality helpers */")
        for key in ctx.eqTypes.keys.sorted() {
            guard let ty = ctx.eqTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static bool lila_eq_\(key)(\(ct) a, \(ct) b) {")
            emitEqBody(ty, into: &lines)
            lines.append("}")
        }
        for key in ctx.bufferEqElemTypes.keys.sorted() {
            guard let ty = ctx.bufferEqElemTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static bool lila_eq_void_\(key)(const void* a, const void* b) {")
            lines.append("    return lila_eq_\(key)(*(const \(ct)*)a, *(const \(ct)*)b);")
            lines.append("}")
        }
        lines.append("")
    }

    private func emitEqBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool:
            lines.append("    return a == b;")
        case .void, .reflectDescriptor, .invocationInfo:
            lines.append("    (void)a; (void)b; return true;")
        case .string:
            lines.append("    return lila_string_eq(a, b);")
        case .pointer(let kind, let pointee):
            if kind.isLocal {
                lines.append("    if (a == b) return true;")
                lines.append("    if (!a || !b) return false;")
                lines.append("    return lila_eq_\(ctx.typeKey(for: pointee))(*a, *b);")
            } else {
                lines.append("    return a == b;")
            }
        case .structType(let sid):
            let st = ctx.module.structs[sid]
            for (idx, field) in st.fields.enumerated() {
                lines.append("    if (!lila_eq_\(ctx.typeKey(for: field.irType))(a.f\(idx), b.f\(idx))) return false;")
            }
            lines.append("    return true;")
        case .objectType(let oid):
            let obj = ctx.module.objects[oid]
            if let kind = obj.specialKind {
                switch kind {
                case .array:
                    if let sIdx = obj.fieldRoles.storage,
                       let lIdx = obj.fieldRoles.length,
                       let elem = ctx.bufferElementType(forSpecialObject: obj) {
                        let eKey = ctx.typeKey(for: elem)
                        lines.append("    if (a.f\(lIdx) != b.f\(lIdx) || a.f\(lIdx) < 0) return false;")
                        lines.append("    return lila_buffer_eq_window(a.f\(sIdx), 0, b.f\(sIdx), 0, a.f\(lIdx), lila_eq_void_\(eKey));")
                        return
                    }
                case .slice, .mutSlice:
                    if let bIdx = obj.fieldRoles.buffer,
                       let oIdx = obj.fieldRoles.offset,
                       let lIdx = obj.fieldRoles.length,
                       let elem = ctx.bufferElementType(forSpecialObject: obj) {
                        let eKey = ctx.typeKey(for: elem)
                        let aBuf = obj.fields[bIdx].irType.isLocalPointerType ? "(a.f\(bIdx) ? *a.f\(bIdx) : NULL)" : "a.f\(bIdx)"
                        let bBuf = obj.fields[bIdx].irType.isLocalPointerType ? "(b.f\(bIdx) ? *b.f\(bIdx) : NULL)" : "b.f\(bIdx)"
                        lines.append("    if (a.f\(lIdx) != b.f\(lIdx)) return false;")
                        lines.append("    return lila_buffer_eq_window(\(aBuf), a.f\(oIdx), \(bBuf), b.f\(oIdx), a.f\(lIdx), lila_eq_void_\(eKey));")
                        return
                    }
                case .stringSlice:
                    if let baseIdx = obj.fieldRoles.base,
                       let oIdx = obj.fieldRoles.byteOffset,
                       let lIdx = obj.fieldRoles.byteLength {
                        let aBase = obj.fields[baseIdx].irType.isLocalPointerType ? "(a.f\(baseIdx) ? *a.f\(baseIdx) : NULL)" : "a.f\(baseIdx)"
                        let bBase = obj.fields[baseIdx].irType.isLocalPointerType ? "(b.f\(baseIdx) ? *b.f\(baseIdx) : NULL)" : "b.f\(baseIdx)"
                        lines.append("    if (a.f\(lIdx) != b.f\(lIdx)) return false;")
                        lines.append("    return lila_str_eq_range(\(aBase), a.f\(oIdx), \(bBase), b.f\(oIdx), a.f\(lIdx));")
                        return
                    }
                case .fixedArray, .channelEndpoint:
                    break
                }
            }
            for (idx, field) in obj.fields.enumerated() {
                lines.append("    if (!lila_eq_\(ctx.typeKey(for: field.irType))(a.f\(idx), b.f\(idx))) return false;")
            }
            lines.append("    return true;")
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            lines.append("    if (a.tag != b.tag) return false;")
            lines.append("    switch (a.tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                lines.append("    case \(vIdx)u:")
                for (fIdx, field) in variant.fields.enumerated() {
                    if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                        let fk = ctx.typeKey(for: field.irType)
                        lines.append("        if (!a.payload.v\(vIdx).f\(fIdx) || !b.payload.v\(vIdx).f\(fIdx)) { if (a.payload.v\(vIdx).f\(fIdx) != b.payload.v\(vIdx).f\(fIdx)) return false; } else if (!lila_eq_\(fk)(a.payload.v\(vIdx).f\(fIdx)->value, b.payload.v\(vIdx).f\(fIdx)->value)) return false;")
                    } else {
                        lines.append("        if (!lila_eq_\(ctx.typeKey(for: field.irType))(a.payload.v\(vIdx).f\(fIdx), b.payload.v\(vIdx).f\(fIdx))) return false;")
                    }
                }
                lines.append("        return true;")
            }
            lines.append("    default: return false;")
            lines.append("    }")
        case .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .syncObjectType, .invocation, .threadHandle, .ref, .captureCell, .function:
            lines.append("    return a == b;")
        case .erasedClosure:
            lines.append("    return a.fn == b.fn && a.env == b.env;")
        }
    }

    // MARK: - Synthesized Formatting Helpers

    private static func isRuntimeProvidedFmtType(_ ty: IRType) -> Bool {
        switch ty {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool:
            return true
        case .string, .void, .structType, .objectType, .syncObjectType,
             .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure,
             .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            return false
        }
    }

    private func emitFmtHelpers(into lines: inout [String]) {
        lines.append("/* Synthesized value formatting helpers */")
        for key in ctx.fmtTypes.keys.sorted() {
            guard let ty = ctx.fmtTypes[key], !Self.isRuntimeProvidedFmtType(ty) else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static LilaString* lila_fmt_\(key)(\(ct) v) {")
            emitFmtBody(ty, into: &lines)
            lines.append("}")
        }
        for key in ctx.bufferFmtElemTypes.keys.sorted() {
            guard let ty = ctx.bufferFmtElemTypes[key] else { continue }
            let ct = ctx.cTypeName(for: ty)
            lines.append("static LilaString* lila_fmt_void_\(key)(const void* p) {")
            lines.append("    return lila_fmt_\(key)(*(const \(ct)*)p);")
            lines.append("}")
        }
        lines.append("")
    }

    private func emitFmtBody(_ ty: IRType, into lines: inout [String]) {
        switch ty {
        case .int8: lines.append("    return lila_fmt_i8(v);")
        case .int16: lines.append("    return lila_fmt_i16(v);")
        case .int32: lines.append("    return lila_fmt_i32(v);")
        case .int64: lines.append("    return lila_fmt_i64(v);")
        case .uint8: lines.append("    return lila_fmt_u8(v);")
        case .uint16: lines.append("    return lila_fmt_u16(v);")
        case .uint32: lines.append("    return lila_fmt_u32(v);")
        case .uint64: lines.append("    return lila_fmt_u64(v);")
        case .float32: lines.append("    return lila_fmt_f32(v);")
        case .float64: lines.append("    return lila_fmt_f64(v);")
        case .bool: lines.append("    return lila_fmt_bool(v);")
        case .string: lines.append("    return lila_string_retain(v);")
        case .void, .reflectDescriptor, .invocationInfo:
            lines.append("    (void)v; return lila_string_from_cstr(\"\");")
        case .pointer(let kind, let pointee):
            let pKey = ctx.typeKey(for: pointee)
            switch kind {
            case .local:
                lines.append("    if (!v) return lila_string_from_cstr(\"<ref>\");")
                lines.append("    return lila_fmt_\(pKey)(*v);")
            case .single, .multiple(isMutable: false):
                lines.append("    if (!v) return lila_string_from_cstr(\"<null>\");")
                lines.append("    return lila_fmt_\(pKey)(v->value);")
            case .multiple(isMutable: true):
                lines.append("    if (!v || !v->header.alive) return lila_string_from_cstr(\"<link>\");")
                lines.append("    return lila_fmt_\(pKey)(v->value);")
            case .sync:
                lines.append("    (void)v; return lila_string_from_cstr(\"<synchronized>\");")
            }
        case .structType(let sid):
            let st = ctx.module.structs[sid]
            lines.append("    LilaStrBuilder sb; lila_sb_init(&sb);")
            if st.isTuple {
                lines.append("    lila_sb_append_cstr(&sb, \"(\");")
                for (idx, field) in st.fields.enumerated() {
                    if idx > 0 { lines.append("    lila_sb_append_cstr(&sb, \", \");") }
                    lines.append("    lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: field.irType))(v.f\(idx)));")
                }
                lines.append("    lila_sb_append_cstr(&sb, \")\");")
            } else if let kind = st.specialKind,
                      let startIdx = st.fieldRoles.start,
                      let endIdx = st.fieldRoles.end,
                      st.fields.indices.contains(startIdx),
                      st.fields.indices.contains(endIdx) {
                let sep = (kind == .range) ? "..<" : ".."
                lines.append("    lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: st.fields[startIdx].irType))(v.f\(startIdx)));")
                lines.append("    lila_sb_append_cstr(&sb, \"\(sep)\");")
                lines.append("    lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: st.fields[endIdx].irType))(v.f\(endIdx)));")
            } else {
                let escapedName = Self.escapeCString(st.name)
                lines.append("    lila_sb_append_cstr(&sb, \"\(escapedName)(\");")
                let sortedFields = st.fields.enumerated().sorted { $0.element.name < $1.element.name }
                for (pos, pair) in sortedFields.enumerated() {
                    if pos > 0 { lines.append("    lila_sb_append_cstr(&sb, \", \");") }
                    let label = Self.escapeCString(pair.element.name)
                    lines.append("    lila_sb_append_cstr(&sb, \"\(label): \");")
                    lines.append("    lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: pair.element.irType))(v.f\(pair.offset)));")
                }
                lines.append("    lila_sb_append_cstr(&sb, \")\");")
            }
            lines.append("    return lila_sb_finish(&sb);")
        case .objectType(let oid):
            let obj = ctx.module.objects[oid]
            if let kind = obj.specialKind {
                switch kind {
                case .array:
                    if let sIdx = obj.fieldRoles.storage,
                       let lIdx = obj.fieldRoles.length,
                       let elem = ctx.bufferElementType(forSpecialObject: obj) {
                        let eKey = ctx.typeKey(for: elem)
                        lines.append("    return lila_buffer_format_window(v.f\(sIdx), 0, v.f\(lIdx), lila_fmt_void_\(eKey));")
                        return
                    }
                case .fixedArray:
                    if let sIdx = obj.fieldRoles.storage,
                       let elem = ctx.bufferElementType(forSpecialObject: obj) {
                        let eKey = ctx.typeKey(for: elem)
                        lines.append("    return lila_buffer_format_window(v.f\(sIdx), 0, lila_buffer_len(v.f\(sIdx)), lila_fmt_void_\(eKey));")
                        return
                    }
                case .slice, .mutSlice:
                    if let bIdx = obj.fieldRoles.buffer,
                       let oIdx = obj.fieldRoles.offset,
                       let lIdx = obj.fieldRoles.length,
                       let elem = ctx.bufferElementType(forSpecialObject: obj) {
                        let eKey = ctx.typeKey(for: elem)
                        let bufExpr = obj.fields[bIdx].irType.isLocalPointerType ? "(v.f\(bIdx) ? *v.f\(bIdx) : NULL)" : "v.f\(bIdx)"
                        lines.append("    return lila_buffer_format_window(\(bufExpr), v.f\(oIdx), v.f\(lIdx), lila_fmt_void_\(eKey));")
                        return
                    }
                case .stringSlice:
                    if let baseIdx = obj.fieldRoles.base,
                       let oIdx = obj.fieldRoles.byteOffset,
                       let lIdx = obj.fieldRoles.byteLength {
                        let baseExpr = obj.fields[baseIdx].irType.isLocalPointerType ? "(v.f\(baseIdx) ? *v.f\(baseIdx) : NULL)" : "v.f\(baseIdx)"
                        lines.append("    return lila_str_byte_slice(\(baseExpr), v.f\(oIdx), lila_add_i64(v.f\(oIdx), v.f\(lIdx)));")
                        return
                    }
                case .channelEndpoint:
                    break
                }
            }
            let escapedName = Self.escapeCString(obj.name)
            lines.append("    LilaStrBuilder sb; lila_sb_init(&sb);")
            lines.append("    lila_sb_append_cstr(&sb, \"\(escapedName)(\");")
            let sortedFields = obj.fields.enumerated().sorted { $0.element.name < $1.element.name }
            for (pos, pair) in sortedFields.enumerated() {
                if pos > 0 { lines.append("    lila_sb_append_cstr(&sb, \", \");") }
                let label = Self.escapeCString(pair.element.name)
                lines.append("    lila_sb_append_cstr(&sb, \"\(label): \");")
                lines.append("    lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: pair.element.irType))(v.f\(pair.offset)));")
            }
            lines.append("    lila_sb_append_cstr(&sb, \")\");")
            lines.append("    return lila_sb_finish(&sb);")
        case .unionType(let uid):
            let u = ctx.module.unions[uid]
            lines.append("    switch (v.tag) {")
            for (vIdx, variant) in u.variants.enumerated() {
                let vName = Self.escapeCString(variant.name)
                lines.append("    case \(vIdx)u: {")
                if variant.fields.isEmpty {
                    lines.append("        return lila_string_from_cstr(\"\(vName)\");")
                } else {
                    lines.append("        LilaStrBuilder sb; lila_sb_init(&sb);")
                    lines.append("        lila_sb_append_cstr(&sb, \"\(vName)(\");")
                    for (fIdx, field) in variant.fields.enumerated() {
                        if fIdx > 0 { lines.append("        lila_sb_append_cstr(&sb, \", \");") }
                        let fName = Self.escapeCString(field.name)
                        lines.append("        lila_sb_append_cstr(&sb, \"\(fName): \");")
                        if ctx.isBoxedUnionField(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx) {
                            let fk = ctx.typeKey(for: field.irType)
                            let ct = ctx.cTypeName(for: field.irType)
                            lines.append("        lila_sb_append_str_owned(&sb, lila_fmt_\(fk)(v.payload.v\(vIdx).f\(fIdx) ? v.payload.v\(vIdx).f\(fIdx)->value : (\(ct)){0}));")
                        } else {
                            lines.append("        lila_sb_append_str_owned(&sb, lila_fmt_\(ctx.typeKey(for: field.irType))(v.payload.v\(vIdx).f\(fIdx)));")
                        }
                    }
                    lines.append("        lila_sb_append_cstr(&sb, \")\");")
                    lines.append("        return lila_sb_finish(&sb);")
                }
                lines.append("    }")
            }
            lines.append("    default: return lila_string_from_cstr(\"<invalid-union>\");")
            lines.append("    }")
        case .buffer:
            lines.append("    char _buf[64]; snprintf(_buf, sizeof(_buf), \"<buffer capacity=%\" PRId64 \">\", v ? v->capacity : (int64_t)0); return lila_string_from_cstr(_buf);")
        case .moveRoot:
            lines.append("    (void)v; return lila_string_from_cstr(\"<move root>\");")
        case .channelHandle:
            lines.append("    (void)v; return lila_string_from_cstr(\"<channel handle>\");")
        case .pipeControlHandle:
            lines.append("    (void)v; return lila_string_from_cstr(\"<pipe control handle>\");")
        case .pendingHandle:
            lines.append("    (void)v; return lila_string_from_cstr(\"<pending handle>\");")
        case .syncObjectType:
            lines.append("    (void)v; return lila_string_from_cstr(\"<synchronized>\");")
        case .function, .erasedClosure:
            lines.append("    (void)v; return lila_string_from_cstr(\"<function>\");")
        case .invocation:
            lines.append("    (void)v; return lila_string_from_cstr(\"<invocation>\");")
        case .threadHandle:
            lines.append("    (void)v; return lila_string_from_cstr(\"<thread>\");")
        case .ref, .captureCell:
            lines.append("    (void)v; return lila_string_from_cstr(\"<ref>\");")
        }
    }

    // MARK: - Invocation Payload & Trampoline Helpers (Stage 4)

    private func emitInvocationHelpers(invocationFuncIDs: Set<IRFuncID>, into lines: inout [String]) {
        guard !invocationFuncIDs.isEmpty else { return }
        lines.append("/* Monomorphized invocation payloads and trampolines */")
        for fid in invocationFuncIDs.sorted() {
            let fn = ctx.module.functions[fid]
            let payloadName = "LilaInvPayload_\(fid)"
            lines.append("typedef struct {")
            if fn.captureCount == 0 && fn.params.isEmpty {
                lines.append("    uint8_t _empty;")
            } else {
                if fn.captureCount > 0 {
                    lines.append("    LilaClosureEnv* env;")
                }
                for (idx, param) in fn.params.enumerated() {
                    lines.append("    \(ctx.cTypeName(for: param.irType)) a\(idx);")
                }
            }
            lines.append("} \(payloadName);")

            lines.append("static void lila_inv_run_\(fid)(void* raw, void* out_res) {")
            lines.append("    \(payloadName)* p = (\(payloadName)*)raw;")
            var callArgs: [String] = []
            if fn.captureCount > 0 {
                callArgs.append("p->env")
            }
            for idx in fn.params.indices {
                if ctx.isPassedByConstPtr(fn.params[idx]) {
                    callArgs.append("&p->a\(idx)")
                } else {
                    callArgs.append("p->a\(idx)")
                }
            }
            let callExpr = "\(ctx.funcName(fid))(\(callArgs.joined(separator: ", ")))"
            if fn.returnIRType == .void {
                lines.append("    (void)out_res;")
                lines.append("    \(callExpr);")
            } else {
                let retCT = ctx.cTypeName(for: fn.returnIRType)
                lines.append("    \(retCT) _res = \(callExpr);")
                lines.append("    if (out_res) *(\(retCT)*)out_res = _res;")
            }
            // Drop/release borrowed args after the callee returns (matching VM collectInvocationBorrowedDrops).
            for (idx, param) in fn.params.enumerated() {
                if !param.passMode.calleeOwnsParameter {
                    let pKey = ctx.typeKey(for: param.irType)
                    if ctx.module.typeNeedsDrop(param.irType) || CBackendContext.isInvocationOrThreadHandle(param.irType) {
                        lines.append("    lila_drop_\(pKey)(&p->a\(idx));")
                    } else if ctx.isCManagedRC(param.irType) {
                        lines.append("    lila_release_\(pKey)(&p->a\(idx));")
                    }
                }
            }
            if fn.captureCount > 0 {
                lines.append("    if (p->env) { LilaClosure _c = { NULL, p->env }; lila_closure_release(&_c, true); }")
            }
            lines.append("    free(p);")
            lines.append("}")

            lines.append("static void lila_inv_drop_unconsumed_\(fid)(void* raw) {")
            lines.append("    \(payloadName)* p = (\(payloadName)*)raw;")
            lines.append("    if (!p) return;")
            for (idx, param) in fn.params.enumerated().reversed() {
                let pKey = ctx.typeKey(for: param.irType)
                if ctx.module.typeNeedsDrop(param.irType) || CBackendContext.isInvocationOrThreadHandle(param.irType) {
                    lines.append("    lila_drop_\(pKey)(&p->a\(idx));")
                } else if ctx.isCManagedRC(param.irType) {
                    lines.append("    lila_release_\(pKey)(&p->a\(idx));")
                }
            }
            if fn.captureCount > 0 {
                lines.append("    if (p->env) { LilaClosure _c = { NULL, p->env }; lila_closure_release(&_c, true); }")
            }
            lines.append("    free(p);")
            lines.append("}")
        }
        lines.append("")
    }

    // MARK: - String Escaping

    static func escapeCString(_ s: String) -> String {
        escapeCStringBytes(Array(s.utf8))
    }

    static func escapeCStringBytes(_ bytes: [UInt8]) -> String {
        var out = ""
        out.reserveCapacity(bytes.count)
        for b in bytes {
            switch b {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x20...0x7E: out.append(Character(UnicodeScalar(b)))
            default:
                out += String(format: "\\%03o", b)
            }
        }
        return out
    }
}

private extension IRType {
    var isLocalPointerType: Bool {
        if case .pointer(.local, _) = self { return true }
        return false
    }
}
