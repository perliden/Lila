// CManglingAndTypes.swift
//
// Reachability filtering, deterministic C type mangling, topological layout
// ordering, and ownership/GC lifecycle queries for `LilaCBackend`.

import Foundation

/// Shared mutable analysis context for one `IRModule -> C11` emission pass.
final class CBackendContext {
    let module: IRModule
    let reachableFuncIDs: Set<IRFuncID>
    let orderedReachableFuncIDs: [IRFuncID]
    let nonComptimeStructIDs: Set<IRTypeID>
    let nonComptimeObjectIDs: Set<IRTypeID>
    let nonComptimeSyncObjectIDs: Set<IRTypeID>
    let nonComptimeUnionIDs: Set<IRTypeID>
    let orderedNominalDecls: [NominalRef]
    let boxedUnionFields: Set<BoxedUnionFieldKey>

    // On-demand wrapper types discovered while scanning layouts and emitting bodies.
    var boxTypes: [String: IRType] = [:]
    var cellTypes: [String: IRType] = [:]
    var slotTypes: [String: IRType] = [:]
    var bufferElemTypes: [String: IRType] = [:]
    var bufferFmtElemTypes: [String: IRType] = [:]
    var bufferEqElemTypes: [String: IRType] = [:]
    var retainReleaseTypes: [String: IRType] = [:]
    var retainVoidTypes: [String: IRType] = [:]
    var dropTypes: [String: IRType] = [:]
    var traceTypes: [String: IRType] = [:]
    var eqTypes: [String: IRType] = [:]
    var fmtTypes: [String: IRType] = [:]
    var stringLiterals: [(symbol: String, value: String)] = []
    private var stringLiteralIndex: [String: String] = [:]

    // Cache for cycle-safe type property queries.
    private var comptimeOnlyCache: [IRType: Bool] = [:]
    private var needsCReleaseCache: [IRType: Bool] = [:]
    private var mayReachRegionCache: [IRType: Bool] = [:]

    // Canonical function-signature C typedefs for raw function pointers and erased closures.
    private var fnKeyBySig: [IRFunctionSignature: String] = [:]
    private var nextFnSigID = 0
    var rawFnPtrTypedefs: [String: IRFunctionSignature] = [:]
    private var eclsKeyBySig: [IRFunctionSignature: String] = [:]
    private var nextEclsSigID = 0

    enum NominalRef: Equatable, Hashable {
        case structType(IRTypeID)
        case objectType(IRTypeID)
        case unionType(IRTypeID)
    }

    struct BoxedUnionFieldKey: Hashable {
        let unionID: IRTypeID
        let variantIndex: Int
        let fieldIndex: Int
    }

    func isBoxedUnionField(unionID: IRTypeID, variantIndex: Int, fieldIndex: Int) -> Bool {
        boxedUnionFields.contains(BoxedUnionFieldKey(unionID: unionID, variantIndex: variantIndex, fieldIndex: fieldIndex))
    }

    func recBoxTypeName(for irType: IRType) -> String {
        "LilaRecBox_\(typeKey(for: irType))"
    }
    func recBoxFieldTypes() -> [String: IRType] {
        var out: [String: IRType] = [:]
        for key in boxedUnionFields {
            guard module.unions.indices.contains(key.unionID),
                  module.unions[key.unionID].variants.indices.contains(key.variantIndex),
                  module.unions[key.unionID].variants[key.variantIndex].fields.indices.contains(key.fieldIndex) else { continue }
            let t = module.unions[key.unionID].variants[key.variantIndex].fields[key.fieldIndex].irType
            out[typeKey(for: t)] = t
        }
        return out
    }

    /// Union fields that close a value-layout cycle back to their owning union are
    /// represented through refcounted heap boxes in the C backend. Special/built-in
    /// unions (Optional/Result/channel/reflect) are never boxed internally because
    /// intrinsic emitters access their payload slots directly; their user-union side
    /// of any cycle is boxed instead.
    private static func computeBoxedUnionFields(
        module: IRModule,
        unionIDs: Set<IRTypeID>
    ) -> Set<BoxedUnionFieldKey> {
        func reaches(_ start: IRType, targetUnion: IRTypeID, visited: inout Set<NominalRef>) -> Bool {
            let ref: NominalRef
            switch start {
            case .structType(let sid): ref = .structType(sid)
            case .objectType(let oid): ref = .objectType(oid)
            case .unionType(let uid):
                if uid == targetUnion { return true }
                ref = .unionType(uid)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .syncObjectType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
                 .function, .erasedClosure, .invocation, .threadHandle,
                 .reflectDescriptor, .invocationInfo, .ref, .captureCell:
                return false
            }
            guard visited.insert(ref).inserted else { return false }
            switch ref {
            case .structType(let sid):
                guard module.structs.indices.contains(sid) else { return false }
                return module.structs[sid].fields.contains {
                    reaches($0.irType, targetUnion: targetUnion, visited: &visited)
                }
            case .objectType(let oid):
                guard module.objects.indices.contains(oid) else { return false }
                return module.objects[oid].fields.contains {
                    reaches($0.irType, targetUnion: targetUnion, visited: &visited)
                }
            case .unionType(let uid):
                guard module.unions.indices.contains(uid) else { return false }
                return module.unions[uid].variants.contains { variant in
                    variant.fields.contains {
                        reaches($0.irType, targetUnion: targetUnion, visited: &visited)
                    }
                }
            }
        }

        var result = Set<BoxedUnionFieldKey>()
        for uid in unionIDs.sorted() {
            guard module.unions.indices.contains(uid),
                  module.unions[uid].specialKind == nil else { continue }
            let u = module.unions[uid]
            for (vIdx, variant) in u.variants.enumerated() {
                for (fIdx, field) in variant.fields.enumerated() {
                    var visited = Set<NominalRef>()
                    if reaches(field.irType, targetUnion: uid, visited: &visited) {
                        result.insert(BoxedUnionFieldKey(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx))
                    }
                }
            }
        }
        return result
    }

    init(module: IRModule) throws {
        self.module = module

        var structIDs = Set<IRTypeID>()
        var objectIDs = Set<IRTypeID>()
        var syncObjectIDs = Set<IRTypeID>()
        var unionIDs = Set<IRTypeID>()
        for st in module.structs where !Self.computeIsComptimeOnly(.structType(st.id), in: module.layouts) {
            structIDs.insert(st.id)
        }
        for obj in module.objects {
            if obj.isSynchronized {
                if !Self.computeIsComptimeOnly(.syncObjectType(obj.id), in: module.layouts) {
                    syncObjectIDs.insert(obj.id)
                }
            } else if !Self.computeIsComptimeOnly(.objectType(obj.id), in: module.layouts) {
                objectIDs.insert(obj.id)
            }
        }
        for u in module.unions where !Self.computeIsComptimeOnly(.unionType(u.id), in: module.layouts) {
            unionIDs.insert(u.id)
        }
        self.nonComptimeStructIDs = structIDs
        self.nonComptimeObjectIDs = objectIDs
        self.nonComptimeSyncObjectIDs = syncObjectIDs
        self.nonComptimeUnionIDs = unionIDs

        let boxedFields = Self.computeBoxedUnionFields(module: module, unionIDs: unionIDs)
        self.boxedUnionFields = boxedFields
        self.orderedNominalDecls = Self.topologicallyOrderNominals(
            module: module,
            structIDs: structIDs,
            objectIDs: objectIDs,
            unionIDs: unionIDs,
            boxedUnionFields: boxedFields
        )

        let reachable = Self.collectReachableFunctions(module: module)
        self.reachableFuncIDs = reachable
        self.orderedReachableFuncIDs = reachable.sorted()

        preseedUsedTypes()
    }

    // MARK: - String Literal Interning

    func internStringLiteral(_ value: String) -> String {
        if let existing = stringLiteralIndex[value] {
            return existing
        }
        let symbol = "lila_strlit_\(stringLiterals.count)"
        stringLiteralIndex[value] = symbol
        stringLiterals.append((symbol: symbol, value: value))
        return symbol
    }

    // MARK: - Pre-seeding Wrappers & Helper Types

    private func preseedUsedTypes() {
        for sid in nonComptimeStructIDs.sorted() {
            let st = module.structs[sid]
            let ty = IRType.structType(sid)
            recordType(ty)
            for f in st.fields { recordType(f.irType) }
        }
        for oid in nonComptimeObjectIDs.sorted() {
            let obj = module.objects[oid]
            let ty = IRType.objectType(oid)
            recordType(ty)
            for f in obj.fields { recordType(f.irType) }
        }
        for oid in nonComptimeSyncObjectIDs.sorted() {
            let obj = module.objects[oid]
            let ty = IRType.syncObjectType(oid)
            recordType(ty)
            for f in obj.fields { recordType(f.irType) }
        }
        for uid in nonComptimeUnionIDs.sorted() {
            let u = module.unions[uid]
            let ty = IRType.unionType(uid)
            recordType(ty)
            for v in u.variants {
                for f in v.fields { recordType(f.irType) }
            }
        }
        for g in module.globals where !isComptimeOnlyType(g.irType) {
            recordType(g.irType)
        }
        for fid in orderedReachableFuncIDs {
            let fn = module.functions[fid]
            recordType(fn.returnIRType)
            for p in fn.params { recordType(p.irType) }
            for c in fn.captures { recordType(c.type) }
            for l in fn.locals { recordType(l.type) }
            for block in fn.blocks {
                for inst in block.instructions {
                    switch inst {
                    case .dropValue(_, let drop), .dropIfLive(_, _, let drop):
                        recordType(drop.type)
                    case .numericConvert(_, let target, _):
                        recordType(target)
                    case .loadConst, .copy, .unary, .binary,
                         .loadGlobal, .storeGlobal, .takeGlobal, .markGlobalMoved,
                         .allocCell, .loadCell, .storeCell, .makeClosure, .loadCapture,
                         .constructStruct, .constructObject, .constructSyncObject,
                         .constructUnion, .constructBuffer, .getField, .getUnionTag,
                         .getUnionField, .refLocal, .refGlobal, .refCell, .refPointer,
                         .refField, .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
                         .allocPointer, .convertPointer, .derefPointer,
                         .initMoveFlag, .markMoved, .markLive, .checkNotMoved,
                         .pushDropGuard, .pushConditionalDropGuard, .popDropGuard, .pushRegion, .popRegion,
                         .callDirect, .callIndirect, .lockMonitor, .unlockMonitor,
                         .createInvocation, .intrinsic, .compileError, .reflect, .reflectMethod:
                        break
                    }
                }
            }
        }
    }

    func recordType(_ irType: IRType) {
        var visited = Set<IRType>()
        recordType(irType, visited: &visited)
    }

    private func recordType(_ irType: IRType, visited: inout Set<IRType>) {
        guard !isComptimeOnlyType(irType) else { return }
        guard visited.insert(irType).inserted else { return }
        let key = typeKey(for: irType)

        if needsCRelease(irType) {
            retainReleaseTypes[key] = irType
        }
        if module.typeNeedsDrop(irType) || needsCRelease(irType) || Self.isInvocationOrThreadHandle(irType) {
            dropTypes[key] = irType
        }
        if mayReachRegionSlot(irType) {
            traceTypes[key] = irType
        }

        switch irType {
        case .pointer(let kind, let pointee):
            recordType(pointee, visited: &visited)
            let pKey = typeKey(for: pointee)
            switch kind {
            case .single, .multiple(isMutable: false):
                boxTypes[pKey] = pointee
            case .multiple(isMutable: true):
                slotTypes[pKey] = pointee
            case .local, .sync:
                break
            }
        case .captureCell(let inner):
            recordType(inner, visited: &visited)
            cellTypes[typeKey(for: inner)] = inner
        case .buffer(let elem):
            recordType(elem, visited: &visited)
            let eKey = typeKey(for: elem)
            bufferElemTypes[eKey] = elem
            if isCManagedRC(elem) {
                retainReleaseTypes[eKey] = elem
                retainVoidTypes[eKey] = elem
            }
        case .moveRoot(let elem):
            recordType(elem, visited: &visited)
            let eKey = typeKey(for: elem)
            if module.typeNeedsDrop(elem) || needsCRelease(elem) || Self.isInvocationOrThreadHandle(elem) {
                dropTypes[eKey] = elem
            }
        case .ref(let inner):
            recordType(inner, visited: &visited)
        case .channelHandle(let elem):
            recordType(elem, visited: &visited)
            let eKey = typeKey(for: elem)
            if module.typeNeedsDrop(elem) || needsCRelease(elem) || Self.isInvocationOrThreadHandle(elem) {
                dropTypes[eKey] = elem
            }
        case .pipeControlHandle:
            break
        case .pendingHandle:
            break
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
            for p in sig.params { recordType(p, visited: &visited) }
            recordType(sig.returnType, visited: &visited)
            for c in sig.captures { recordType(c.type, visited: &visited) }
        case .structType(let sid):
            if module.structs.indices.contains(sid) {
                for f in module.structs[sid].fields {
                    recordType(f.irType, visited: &visited)
                }
            }
        case .objectType(let oid), .syncObjectType(let oid):
            if module.objects.indices.contains(oid) {
                for f in module.objects[oid].fields {
                    recordType(f.irType, visited: &visited)
                }
            }
        case .unionType(let uid):
            if module.unions.indices.contains(uid) {
                for v in module.unions[uid].variants {
                    for f in v.fields {
                        recordType(f.irType, visited: &visited)
                    }
                }
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo:
            break
        }
    }

    func requestEqHelper(for irType: IRType) {
        var visited = Set<IRType>()
        requestEqHelper(for: irType, visited: &visited)
    }

    private func requestEqHelper(for irType: IRType, visited: inout Set<IRType>) {
        guard !isComptimeOnlyType(irType) else { return }
        guard visited.insert(irType).inserted else { return }
        let key = typeKey(for: irType)
        eqTypes[key] = irType
        switch irType {
        case .structType(let sid):
            if module.structs.indices.contains(sid) {
                for f in module.structs[sid].fields {
                    requestEqHelper(for: f.irType, visited: &visited)
                }
            }
        case .objectType(let oid):
            if module.objects.indices.contains(oid) {
                let obj = module.objects[oid]
                if let elem = bufferElementType(forSpecialObject: obj) {
                    bufferEqElemTypes[typeKey(for: elem)] = elem
                    requestEqHelper(for: elem, visited: &visited)
                } else if obj.specialKind != .stringSlice {
                    for f in obj.fields {
                        requestEqHelper(for: f.irType, visited: &visited)
                    }
                }
            }
        case .unionType(let uid):
            if module.unions.indices.contains(uid) {
                for v in module.unions[uid].variants {
                    for f in v.fields {
                        requestEqHelper(for: f.irType, visited: &visited)
                    }
                }
            }
        case .pointer(.local, let pointee):
            requestEqHelper(for: pointee, visited: &visited)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .syncObjectType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            break
        }
    }

    func requestFmtHelper(for irType: IRType) {
        var visited = Set<IRType>()
        requestFmtHelper(for: irType, visited: &visited)
    }

    private func requestFmtHelper(for irType: IRType, visited: inout Set<IRType>) {
        guard !isComptimeOnlyType(irType) else { return }
        guard visited.insert(irType).inserted else { return }
        let key = typeKey(for: irType)
        fmtTypes[key] = irType
        switch irType {
        case .structType(let sid):
            if module.structs.indices.contains(sid) {
                for f in module.structs[sid].fields {
                    requestFmtHelper(for: f.irType, visited: &visited)
                }
            }
        case .objectType(let oid):
            if module.objects.indices.contains(oid) {
                let obj = module.objects[oid]
                if let elem = bufferElementType(forSpecialObject: obj) {
                    bufferFmtElemTypes[typeKey(for: elem)] = elem
                    requestFmtHelper(for: elem, visited: &visited)
                } else if obj.specialKind != .stringSlice {
                    for f in obj.fields {
                        requestFmtHelper(for: f.irType, visited: &visited)
                    }
                }
            }
        case .unionType(let uid):
            if module.unions.indices.contains(uid) {
                for v in module.unions[uid].variants {
                    for f in v.fields {
                        requestFmtHelper(for: f.irType, visited: &visited)
                    }
                }
            }
        case .pointer(_, let pointee):
            recordType(irType)
            requestFmtHelper(for: pointee, visited: &visited)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .syncObjectType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle,
             .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            break
        }
    }

    // MARK: - C Type Names & Mangled Keys

    func cTypeName(for irType: IRType, isReturn: Bool = false) -> String {
        switch irType {
        case .int8: return "int8_t"
        case .int16: return "int16_t"
        case .int32: return "int32_t"
        case .int64: return "int64_t"
        case .uint8: return "uint8_t"
        case .uint16: return "uint16_t"
        case .uint32: return "uint32_t"
        case .uint64: return "uint64_t"
        case .float32: return "float"
        case .float64: return "double"
        case .string: return "LilaString*"
        case .bool: return "bool"
        case .void: return isReturn ? "void" : "LilaUnit"
        case .structType(let sid): return "lila_struct_\(sid)"
        case .objectType(let oid): return "lila_obj_\(oid)"
        case .syncObjectType(let oid): return "lila_sync_\(oid)*"
        case .unionType(let uid): return "lila_union_\(uid)"
        case .buffer, .moveRoot: return "LilaBuffer*"
        case .channelHandle: return "LilaChannelEndpoint*"
        case .pipeControlHandle: return "LilaPipeControl*"
        case .pendingHandle: return "LilaParallelTask*"
        case .pointer(let kind, let pointee):
            switch kind {
            case .single, .multiple(isMutable: false):
                return "LilaBox_\(typeKey(for: pointee))*"
            case .multiple(isMutable: true):
                return "LilaSlot_\(typeKey(for: pointee))*"
            case .local:
                return "\(cTypeName(for: pointee))*"
            case .sync:
                return "void*"
            }
        case .ref(let inner):
            return "\(cTypeName(for: inner))*"
        case .captureCell(let inner):
            return "LilaCell_\(typeKey(for: inner))*"
        case .function(let sig):
            let key = typeKey(for: .function(sig))
            rawFnPtrTypedefs[key] = IRFunctionSignature(
                params: sig.params,
                paramIsTake: sig.paramIsTake,
                returnType: sig.returnType,
                effects: sig.effects,
                captures: []
            )
            return "LilaFnPtr_\(key)"
        case .erasedClosure:
            return "LilaClosure"
        case .invocation, .threadHandle:
            return "void*"
        case .reflectDescriptor, .invocationInfo:
            return "LilaUnit"
        }
    }

    func typeKey(for irType: IRType) -> String {
        switch irType {
        case .int8: return "i8"
        case .int16: return "i16"
        case .int32: return "i32"
        case .int64: return "i64"
        case .uint8: return "u8"
        case .uint16: return "u16"
        case .uint32: return "u32"
        case .uint64: return "u64"
        case .float32: return "f32"
        case .float64: return "f64"
        case .string: return "str"
        case .bool: return "bool"
        case .void: return "unit"
        case .structType(let sid): return "st\(sid)"
        case .objectType(let oid): return "ob\(oid)"
        case .syncObjectType(let oid): return "sync\(oid)"
        case .unionType(let uid): return "un\(uid)"
        case .buffer(let elem): return "buf_\(typeKey(for: elem))"
        case .moveRoot(let elem): return "mr_\(typeKey(for: elem))"
        case .channelHandle(let elem): return "ch_\(typeKey(for: elem))"
        case .pipeControlHandle: return "pctrl"
        case .pendingHandle: return "ptask"
        case .pointer(let kind, let pointee):
            let tag: String
            switch kind {
            case .single(false): tag = "psc"
            case .single(true): tag = "psm"
            case .multiple(false): tag = "pmc"
            case .multiple(true): tag = "pl"
            case .sync(false): tag = "psyc"
            case .sync(true): tag = "psym"
            case .local(false): tag = "pv"
            case .local(true): tag = "pm"
            }
            return "\(tag)_\(typeKey(for: pointee))"
        case .ref(let inner):
            return "ref_\(typeKey(for: inner))"
        case .captureCell(let inner):
            return "cell_\(typeKey(for: inner))"
        case .function(let sig):
            let norm = IRFunctionSignature(params: sig.params, paramIsTake: sig.paramIsTake, returnType: sig.returnType, effects: sig.effects, captures: [])
            if let existing = fnKeyBySig[norm] { return existing }
            let key = "fn\(nextFnSigID)"
            nextFnSigID += 1
            fnKeyBySig[norm] = key
            return key
        case .erasedClosure(let sig):
            let norm = IRFunctionSignature(params: sig.params, paramIsTake: sig.paramIsTake, returnType: sig.returnType, effects: sig.effects, captures: [])
            if let existing = eclsKeyBySig[norm] { return existing }
            let key = "ecls\(nextEclsSigID)"
            nextEclsSigID += 1
            eclsKeyBySig[norm] = key
            return key
        case .invocation:
            return "inv"
        case .threadHandle:
            return "thr"
        case .reflectDescriptor:
            return "rdesc"
        case .invocationInfo:
            return "invinfo"
        }
    }

    func zeroExpr(for irType: IRType) -> String {
        switch irType {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64:
            return "0"
        case .float32:
            return "0.0f"
        case .float64:
            return "0.0"
        case .bool:
            return "false"
        case .string, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .ref, .captureCell,
             .syncObjectType, .invocation, .threadHandle, .function:
            return "NULL"
        case .void, .reflectDescriptor, .invocationInfo:
            return "(LilaUnit){0}"
        case .erasedClosure:
            return "(LilaClosure){NULL, NULL}"
        case .structType, .objectType, .unionType:
            return "(\(cTypeName(for: irType))){0}"
        }
    }

    func funcName(_ id: IRFuncID) -> String { "lila_fn_\(id)" }
    func thunkName(_ id: IRFuncID) -> String { "lila_thunk_\(id)" }
    func rawThunkName(_ id: IRFuncID) -> String { "lila_raw_thunk_\(id)" }
    func globalName(_ id: IRGlobalID) -> String { "lila_g_\(id)" }
    func globalMovedName(_ id: IRGlobalID) -> String { "lila_g_moved_\(id)" }
    func regName(_ reg: IRReg) -> String { "r\(reg)" }

    func numericSuffix(for irType: IRType) -> String? {
        switch irType {
        case .int8: return "i8"
        case .int16: return "i16"
        case .int32: return "i32"
        case .int64: return "i64"
        case .uint8: return "u8"
        case .uint16: return "u16"
        case .uint32: return "u32"
        case .uint64: return "u64"
        case .float32: return "f32"
        case .float64: return "f64"
        case .string, .bool, .void, .structType, .objectType, .syncObjectType,
             .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure,
             .invocation, .threadHandle, .reflectDescriptor, .invocationInfo,
             .ref, .captureCell:
            return nil
        }
    }

    func isIntegerType(_ irType: IRType) -> Bool {
        switch irType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64: return true
        case .float32, .float64, .string, .bool, .void, .structType, .objectType,
             .syncObjectType, .unionType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .function, .erasedClosure, .invocation, .threadHandle, .reflectDescriptor,
             .invocationInfo, .ref, .captureCell:
            return false
        }
    }

    func isFloatType(_ irType: IRType) -> Bool {
        irType == .float32 || irType == .float64
    }

    func isPassedByConstPtr(_ param: IRParam) -> Bool {
        guard param.passMode == .borrowReadOnly else { return false }
        switch param.irType {
        case .pointer, .ref, .void, .reflectDescriptor, .invocationInfo:
            return false
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .function, .erasedClosure, .invocation, .threadHandle,
             .captureCell:
            return true
        }
    }

    // MARK: - Ownership & GC Lifecycle Queries

    func isComptimeOnlyType(_ irType: IRType) -> Bool {
        if let cached = comptimeOnlyCache[irType] { return cached }
        let result = Self.computeIsComptimeOnly(irType, in: module.layouts)
        comptimeOnlyCache[irType] = result
        return result
    }

    static func computeIsComptimeOnly(_ irType: IRType, in layouts: IRLayoutTable) -> Bool {
        var visited = Set<IRType>()
        func visit(_ t: IRType) -> Bool {
            guard visited.insert(t).inserted else { return false }
            switch t {
            case .reflectDescriptor, .invocationInfo:
                return true
            case .structType(let sid):
                guard layouts.structs.indices.contains(sid) else { return false }
                return layouts.structs[sid].fields.contains { visit($0.irType) }
            case .objectType(let oid), .syncObjectType(let oid):
                guard layouts.objects.indices.contains(oid) else { return false }
                return layouts.objects[oid].fields.contains { visit($0.irType) }
            case .unionType(let uid):
                guard layouts.unions.indices.contains(uid) else { return false }
                return layouts.unions[uid].variants.contains { v in v.fields.contains { visit($0.irType) } }
            case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem),
                 .ref(let elem), .captureCell(let elem):
                return visit(elem)
            case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
                return sig.params.contains(where: visit) || visit(sig.returnType)
                    || sig.captures.contains { visit($0.type) }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .pipeControlHandle, .pendingHandle:
                return false
            }
        }
        return visit(irType)
    }

    /// True if `irType` directly or transitively owns C refcounted storage
    /// (`String`, `multiple const ptr`, `captureCell`, `buffer`, `erasedClosure`,
    /// `syncObject`, `channelHandle`).
    func needsCRelease(_ irType: IRType) -> Bool {
        if let cached = needsCReleaseCache[irType] { return cached }
        var visited = Set<IRType>()
        func visit(_ t: IRType) -> Bool {
            guard visited.insert(t).inserted else { return false }
            switch t {
            case .string, .captureCell, .buffer, .moveRoot, .erasedClosure, .syncObjectType, .channelHandle, .pipeControlHandle, .pendingHandle:
                return true
            case .pointer(let kind, _):
                return kind == .multiple(isMutable: false)
            case .structType(let sid):
                guard module.structs.indices.contains(sid) else { return false }
                return module.structs[sid].fields.contains { visit($0.irType) }
            case .objectType(let oid):
                guard module.objects.indices.contains(oid) else { return false }
                return module.objects[oid].fields.contains { visit($0.irType) }
            case .unionType(let uid):
                guard module.unions.indices.contains(uid) else { return false }
                let u = module.unions[uid]
                for (vIdx, v) in u.variants.enumerated() {
                    for (fIdx, f) in v.fields.enumerated() {
                        if boxedUnionFields.contains(BoxedUnionFieldKey(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)) {
                            return true
                        }
                        if visit(f.irType) { return true }
                    }
                }
                return false
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .bool, .void,
                 .function, .invocation, .threadHandle,
                 .reflectDescriptor, .invocationInfo, .ref:
                return false
            }
        }
        let result = visit(irType)
        needsCReleaseCache[irType] = result
        return result
    }

    /// True when C must automatically retain/release `irType` because `IRLayoutTable.typeNeedsDrop`
    /// is false (so the IR does not emit `dropValue`/`dropIfLive` for it).
    func isRCOnlyManaged(_ irType: IRType) -> Bool {
        needsCRelease(irType) && !module.typeNeedsDrop(irType)
    }

    /// True when copying/assigning/dropping `irType` always goes through C refcounting
    /// (RC-only aggregates, erased closures, synchronized object handles, and channel handles).
    func isCManagedRC(_ irType: IRType) -> Bool {
        switch irType {
        case .erasedClosure, .syncObjectType, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle:
            return true
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .unionType,
             .buffer, .pointer, .function, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            return isRCOnlyManaged(irType)
        }
    }

    static func isInvocationOrThreadHandle(_ irType: IRType) -> Bool {
        switch irType {
        case .invocation, .threadHandle:
            return true
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            return false
        }
    }

    func bufferElementType(forSpecialObject obj: IRObjectLayout) -> IRType? {
        let bufFieldIdx: Int?
        switch obj.specialKind {
        case .array, .fixedArray:
            bufFieldIdx = obj.fieldRoles.storage
        case .slice, .mutSlice:
            bufFieldIdx = obj.fieldRoles.buffer
        case .stringSlice, .channelEndpoint, nil:
            return nil
        }
        guard let idx = bufFieldIdx, obj.fields.indices.contains(idx) else { return nil }
        let fType = obj.fields[idx].irType
        switch fType {
        case .buffer(let elem):
            return elem
        case .pointer(_, .buffer(let elem)):
            return elem
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .structType, .objectType, .syncObjectType, .unionType,
             .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .reflectDescriptor, .invocationInfo, .ref, .captureCell:
            return nil
        }
    }

    /// True when `irType` may transitively hold or point to a `link T` region slot.
    func mayReachRegionSlot(_ irType: IRType) -> Bool {
        if let cached = mayReachRegionCache[irType] { return cached }
        var visited = Set<IRType>()
        func visit(_ t: IRType) -> Bool {
            guard visited.insert(t).inserted else { return false }
            switch t {
            case .pointer(let kind, let pointee):
                return kind.isLink || visit(pointee)
            case .objectType(let oid):
                guard module.objects.indices.contains(oid) else { return false }
                let obj = module.objects[oid]
                return obj.isIsolated || obj.fields.contains { visit($0.irType) }
            case .structType(let sid):
                guard module.structs.indices.contains(sid) else { return false }
                return module.structs[sid].fields.contains { visit($0.irType) }
            case .unionType(let uid):
                guard module.unions.indices.contains(uid) else { return false }
                let u = module.unions[uid]
                for (vIdx, v) in u.variants.enumerated() {
                    for (fIdx, f) in v.fields.enumerated() {
                        if boxedUnionFields.contains(BoxedUnionFieldKey(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)) {
                            return true
                        }
                        if visit(f.irType) { return true }
                    }
                }
                return false
            case .buffer(let elem), .moveRoot(let elem), .ref(let elem), .captureCell(let elem):
                return visit(elem)
            case .erasedClosure(let sig):
                return sig.captures.contains { visit($0.type) } || sig.params.contains(where: visit)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .function, .syncObjectType, .channelHandle, .pipeControlHandle, .pendingHandle, .invocation, .threadHandle,
                 .reflectDescriptor, .invocationInfo:
                return false
            }
        }
        let result = visit(irType)
        mayReachRegionCache[irType] = result
        return result
    }

    // MARK: - Function Reachability

    private static func collectReachableFunctions(module: IRModule) -> Set<IRFuncID> {
        var reachable = Set<IRFuncID>()
        var worklist: [IRFuncID] = []

        func enqueue(_ id: IRFuncID?) {
            guard let id, module.functions.indices.contains(id) else { return }
            let fn = module.functions[id]
            guard !fn.isComptimeOnly else { return }
            guard !computeIsComptimeOnly(fn.returnIRType, in: module.layouts) else { return }
            if fn.params.contains(where: { computeIsComptimeOnly($0.irType, in: module.layouts) }) {
                return
            }
            if reachable.insert(id).inserted {
                worklist.append(id)
            }
        }

        enqueue(module.mainFuncID)
        for gid in module.globalInitOrder {
            guard module.globals.indices.contains(gid) else { continue }
            enqueue(module.globals[gid].initFunc)
        }

        var scannedNominals = Set<NominalRef>()
        func scanTypeForDeinit(_ ty: IRType, visited: inout Set<IRType>) {
            guard visited.insert(ty).inserted else { return }
            switch ty {
            case .structType(let sid):
                if scannedNominals.insert(.structType(sid)).inserted, module.structs.indices.contains(sid) {
                    let st = module.structs[sid]
                    enqueue(st.deinitFunc)
                    enqueue(st.callableTarget?.funcID)
                    for f in st.fields { scanTypeForDeinit(f.irType, visited: &visited) }
                }
            case .objectType(let oid), .syncObjectType(let oid):
                if scannedNominals.insert(.objectType(oid)).inserted, module.objects.indices.contains(oid) {
                    let obj = module.objects[oid]
                    enqueue(obj.deinitFunc)
                    for f in obj.fields { scanTypeForDeinit(f.irType, visited: &visited) }
                }
            case .unionType(let uid):
                if scannedNominals.insert(.unionType(uid)).inserted, module.unions.indices.contains(uid) {
                    let u = module.unions[uid]
                    enqueue(u.deinitFunc)
                    for v in u.variants {
                        for f in v.fields { scanTypeForDeinit(f.irType, visited: &visited) }
                    }
                }
            case .buffer(let e), .moveRoot(let e), .channelHandle(let e), .pointer(_, let e), .ref(let e), .captureCell(let e):
                scanTypeForDeinit(e, visited: &visited)
            case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
                for p in sig.params { scanTypeForDeinit(p, visited: &visited) }
                scanTypeForDeinit(sig.returnType, visited: &visited)
                for c in sig.captures { scanTypeForDeinit(c.type, visited: &visited) }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
                break
            }
        }

        var typeVisited = Set<IRType>()
        for gid in module.globalInitOrder {
            guard module.globals.indices.contains(gid) else { continue }
            scanTypeForDeinit(module.globals[gid].irType, visited: &typeVisited)
        }

        while let fid = worklist.popLast() {
            let fn = module.functions[fid]
            scanTypeForDeinit(fn.returnIRType, visited: &typeVisited)
            for p in fn.params { scanTypeForDeinit(p.irType, visited: &typeVisited) }
            for c in fn.captures { scanTypeForDeinit(c.type, visited: &typeVisited) }
            for l in fn.locals { scanTypeForDeinit(l.type, visited: &typeVisited) }
            for block in fn.blocks {
                for inst in block.instructions {
                    switch inst {
                    case .callDirect(_, let callee, _):
                        enqueue(callee)
                    case .makeClosure(_, let callee, _):
                        enqueue(callee)
                    case .createInvocation(_, let callee, _, _):
                        enqueue(callee)
                    case .reflectMethod(_, let target, _, let methodID, _):
                        if let methodID,
                           fn.locals.indices.contains(target),
                           case .objectType(let oid) = fn.locals[target].type,
                           module.objects.indices.contains(oid),
                           let entry = module.objects[oid].methodEntry(id: methodID) {
                            enqueue(entry.funcID)
                        }
                    case .dropValue(_, let drop), .dropIfLive(_, _, let drop):
                        enqueue(drop.destructor.deinitFunc)
                        scanTypeForDeinit(drop.type, visited: &typeVisited)
                    case .constructStruct(_, let sid, _):
                        scanTypeForDeinit(.structType(sid), visited: &typeVisited)
                    case .constructObject(_, let oid, _), .constructSyncObject(_, let oid, _):
                        scanTypeForDeinit(.objectType(oid), visited: &typeVisited)
                    case .constructUnion(_, let uid, _, _):
                        scanTypeForDeinit(.unionType(uid), visited: &typeVisited)
                    case .loadConst, .copy, .unary, .binary, .numericConvert,
                         .loadGlobal, .storeGlobal, .takeGlobal, .markGlobalMoved,
                         .allocCell, .loadCell, .storeCell, .loadCapture,
                         .constructBuffer,
                         .getField, .getUnionTag, .getUnionField,
                         .refLocal, .refGlobal, .refCell, .refPointer, .refField,
                         .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
                         .allocPointer, .convertPointer, .derefPointer,
                         .initMoveFlag, .markMoved, .markLive, .checkNotMoved,
                         .pushDropGuard, .pushConditionalDropGuard, .popDropGuard, .pushRegion, .popRegion,
                         .callIndirect, .lockMonitor, .unlockMonitor,
                         .intrinsic, .compileError, .reflect:
                        break
                    }
                }
            }
        }

        return reachable
    }

    // MARK: - Topological Nominal Ordering

    private static func topologicallyOrderNominals(
        module: IRModule,
        structIDs: Set<IRTypeID>,
        objectIDs: Set<IRTypeID>,
        unionIDs: Set<IRTypeID>,
        boxedUnionFields: Set<BoxedUnionFieldKey>
    ) -> [NominalRef] {
        var allRefs: [NominalRef] = []
        for sid in structIDs.sorted() { allRefs.append(.structType(sid)) }
        for oid in objectIDs.sorted() { allRefs.append(.objectType(oid)) }
        for uid in unionIDs.sorted() { allRefs.append(.unionType(uid)) }

        var state: [NominalRef: Int] = [:] // 1 visiting, 2 done
        var ordered: [NominalRef] = []

        func embeddedRef(_ irType: IRType) -> NominalRef? {
            switch irType {
            case .structType(let sid): return structIDs.contains(sid) ? .structType(sid) : nil
            case .objectType(let oid): return objectIDs.contains(oid) ? .objectType(oid) : nil
            case .unionType(let uid): return unionIDs.contains(uid) ? .unionType(uid) : nil
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .syncObjectType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
                 .function, .erasedClosure, .invocation, .threadHandle,
                 .reflectDescriptor, .invocationInfo, .ref, .captureCell:
                return nil
            }
        }

        func visit(_ ref: NominalRef) {
            if let s = state[ref], s != 0 { return }
            state[ref] = 1
            switch ref {
            case .structType(let sid):
                for f in module.structs[sid].fields {
                    if let dep = embeddedRef(f.irType) { visit(dep) }
                }
            case .objectType(let oid):
                for f in module.objects[oid].fields {
                    if let dep = embeddedRef(f.irType) { visit(dep) }
                }
            case .unionType(let uid):
                for (vIdx, v) in module.unions[uid].variants.enumerated() {
                    for (fIdx, f) in v.fields.enumerated() {
                        if boxedUnionFields.contains(BoxedUnionFieldKey(unionID: uid, variantIndex: vIdx, fieldIndex: fIdx)) {
                            continue
                        }
                        if let dep = embeddedRef(f.irType) { visit(dep) }
                    }
                }
            }
            state[ref] = 2
            ordered.append(ref)
        }

        for ref in allRefs {
            visit(ref)
        }
        return ordered
    }
}
