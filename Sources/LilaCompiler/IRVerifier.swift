// IRVerifier.swift
//
// Structural, bounds, def-before-use, type/metadata agreement, ABI metadata,
// layout recursion, and drop-guard / monitor / region balance verifier for
// lowered `IRModule` graphs before bytecode compilation or native codegen.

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
    case invalidNominalTypeReference(context: String, kind: String, id: Int, count: Int)
    case invalidSyncObjectReference(context: String, id: Int, detail: String)
    case mismatchedSignature(kind: String, detail: String)
    case invalidInstructionType(funcID: IRFuncID, name: String, blockID: IRBlockID, detail: String)
    case recursiveLayout(kind: String, name: String, cycle: String)
    case invalidABIMetadata(detail: String)
    case invalidMonitorUnwindContract(funcID: IRFuncID, name: String, detail: String)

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
        case .invalidNominalTypeReference(let context, let kind, let id, let count):
            return "IR verification error: invalid \(kind) id \(id) (count \(count)) in \(context)"
        case .invalidSyncObjectReference(let context, let id, let detail):
            return "IR verification error: invalid sync object type id \(id) in \(context): \(detail)"
        case .mismatchedSignature(let kind, let detail):
            return "IR verification error: mismatched \(kind) metadata: \(detail)"
        case .invalidInstructionType(let funcID, let name, let blockID, let detail):
            return "IR verification error: invalid instruction type in '\(name)' (#\(funcID)) at bb\(blockID): \(detail)"
        case .recursiveLayout(let kind, let name, let cycle):
            return "IR verification error: value-recursive \(kind) layout '\(name)' (\(cycle))"
        case .invalidABIMetadata(let detail):
            return "IR verification error: invalid ABI metadata: \(detail)"
        case .invalidMonitorUnwindContract(let funcID, let name, let detail):
            return "IR verification error: invalid monitor unwind contract in '\(name)' (#\(funcID)): \(detail)"
        }
    }
}

public enum IRVerifier {
    public static func verify(
        _ module: IRModule,
        startingAtFunction: Int = 0,
        checkValueRecursiveLayouts: Bool = true
    ) throws {
        try verifyModuleMetadata(module, checkValueRecursiveLayouts: checkValueRecursiveLayouts)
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
        for (idx, local) in fn.locals.enumerated() {
            try validateIRType(
                local.type,
                context: "function '\(fn.name)' local %r\(idx) '\(local.name)'",
                module: module
            )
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
        guard fn.params.count == fn.paramRegs.count else {
            throw IRVerificationError.mismatchedSignature(
                kind: "function '\(fn.name)'",
                detail: "params=\(fn.params.count) but paramRegs=\(fn.paramRegs.count)"
            )
        }
        for (idx, param) in fn.params.enumerated() {
            let reg = fn.paramRegs[idx]
            guard fn.locals[reg].type == param.irType else {
                throw IRVerificationError.mismatchedSignature(
                    kind: "function '\(fn.name)' parameter '\(param.name)'",
                    detail: "param irType \(param.irType.displayName) != local %r\(reg) type \(fn.locals[reg].type.displayName)"
                )
            }
        }
        if fn.captureCount > 0 || !fn.captures.isEmpty {
            guard fn.captureCount == fn.captures.count else {
                throw IRVerificationError.mismatchedSignature(
                    kind: "function '\(fn.name)' captures",
                    detail: "captureCount=\(fn.captureCount) but captures=\(fn.captures.count)"
                )
            }
            for (idx, capture) in fn.captures.enumerated() where capture.index != idx {
                throw IRVerificationError.mismatchedID(
                    kind: "capture in '\(fn.name)'",
                    expected: idx,
                    actual: capture.index
                )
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

        // 3. Validate all IR types and instruction operand compatibility.
        try verifyFunctionTypes(fn, in: module)

        // 4. Validate explicit trap/unwind monitor contract.
        let expectedContract = IRMonitorUnwindContract.compute(blocks: fn.blocks)
        if fn.monitorUnwind.policy != expectedContract.policy || fn.monitorUnwind.sites != expectedContract.sites {
            throw IRVerificationError.invalidMonitorUnwindContract(
                funcID: fn.id,
                name: fn.name,
                detail: "contract does not match CFG monitor/trap sites"
            )
        }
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

    private static func validateIRType(
        _ type: IRType,
        context: String,
        module: IRModule,
        visited: inout Set<IRType>
    ) throws {
        guard visited.insert(type).inserted else { return }
        switch type {
        case .structType(let id):
            guard module.structs.indices.contains(id) else {
                throw IRVerificationError.invalidNominalTypeReference(
                    context: context,
                    kind: "structTypeID",
                    id: id,
                    count: module.structs.count
                )
            }
        case .objectType(let id):
            guard module.objects.indices.contains(id) else {
                throw IRVerificationError.invalidNominalTypeReference(
                    context: context,
                    kind: "objectTypeID",
                    id: id,
                    count: module.objects.count
                )
            }
        case .syncObjectType(let id):
            guard module.objects.indices.contains(id) else {
                throw IRVerificationError.invalidNominalTypeReference(
                    context: context,
                    kind: "syncObjectTypeID",
                    id: id,
                    count: module.objects.count
                )
            }
            guard module.objects[id].isSynchronized else {
                throw IRVerificationError.invalidSyncObjectReference(
                    context: context,
                    id: id,
                    detail: "object '\(module.objects[id].name)' is not synchronized"
                )
            }
        case .unionType(let id):
            guard module.unions.indices.contains(id) else {
                throw IRVerificationError.invalidNominalTypeReference(
                    context: context,
                    kind: "unionTypeID",
                    id: id,
                    count: module.unions.count
                )
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .reflectDescriptor, .invocationInfo, .pipeControlHandle, .pendingHandle:
            break
        case .buffer, .moveRoot, .channelHandle, .pointer, .function, .erasedClosure, .invocation, .threadHandle, .ref, .captureCell:
            var children: [IRType] = []
            switch type {
            case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem),
                 .ref(let elem), .captureCell(let elem):
                children = [elem]
            case .function(let sig), .erasedClosure(let sig), .invocation(let sig), .threadHandle(let sig):
                children = sig.params + [sig.returnType] + sig.captures.map(\.type)
            default:
                break
            }
            for child in children {
                try validateIRType(child, context: context, module: module, visited: &visited)
            }
        }
    }

    private static func validateIRType(_ type: IRType, context: String, module: IRModule) throws {
        var visited = Set<IRType>()
        try validateIRType(type, context: context, module: module, visited: &visited)
    }

    private static func validateInvocationDescriptor(
        _ descriptor: IRInvocationDescriptor,
        context: String,
        module: IRModule
    ) throws {
        // Invocation descriptors carry IR-owned name/descriptor records (not nominal IDs);
        // only structural type descriptors need no ID-table validation here.
        _ = descriptor
        _ = context
        _ = module
    }

    private static func verifyObjectMetadata(_ obj: IRObjectLayout, funcCount: Int, module: IRModule) throws {
        try checkOptionalFuncID(obj.initFunc, funcCount: funcCount, detail: "object '\(obj.name)' initFunc")
        try checkOptionalFuncID(obj.deinitFunc, funcCount: funcCount, detail: "object '\(obj.name)' deinitFunc")
        for field in obj.fields {
            try checkOptionalFuncID(
                field.defaultFunc,
                funcCount: funcCount,
                detail: "object '\(obj.name)' field '\(field.name)' defaultFunc"
            )
            try validateIRType(field.irType, context: "object '\(obj.name)' field '\(field.name)'", module: module)
        }
        for (idx, method) in obj.methods.enumerated() {
            try checkModuleIndex(
                method.funcID,
                count: funcCount,
                kind: "funcID",
                detail: "object '\(obj.name)' method '\(method.name)'"
            )
            guard method.methodID == idx else {
                throw IRVerificationError.mismatchedID(
                    kind: "object '\(obj.name)' method '\(method.name)'",
                    expected: idx,
                    actual: method.methodID
                )
            }
            try validateIRMethodSignature(
                method,
                owner: "object '\(obj.name)'",
                expectedSelfType: obj.isSynchronized
                    ? .syncObjectType(obj.id)
                    : (method.isMutating ? .ref(.objectType(obj.id)) : .objectType(obj.id)),
                module: module
            )
        }
        if let initFunc = obj.initFunc {
            let fn = module.functions[initFunc]
            guard fn.params.count == obj.initParams.count + 1 else {
                throw IRVerificationError.mismatchedSignature(
                    kind: "object '\(obj.name)' init",
                    detail: "init function has \(fn.params.count) params, expected self + \(obj.initParams.count)"
                )
            }
            for (idx, param) in obj.initParams.enumerated() {
                let fnParam = fn.params[idx + 1]
                guard param.name == fnParam.name, param.irType == fnParam.irType else {
                    throw IRVerificationError.mismatchedSignature(
                        kind: "object '\(obj.name)' init param '\(param.name)'",
                        detail: "layout param metadata disagrees with function param '\(fnParam.name)'"
                    )
                }
            }
            try verifySelfABI(
                object: obj,
                function: fn,
                expectedSelfType: obj.isSynchronized ? .syncObjectType(obj.id) : .ref(.objectType(obj.id))
            )
        }
        if let deinitFunc = obj.deinitFunc {
            let fn = module.functions[deinitFunc]
            try verifyDeinitABI(
                function: fn,
                expectedRefType: .ref(obj.isSynchronized ? .syncObjectType(obj.id) : .objectType(obj.id)),
                kind: "object '\(obj.name)' deinit"
            )
        }
    }

    private static func verifyUnionMetadata(_ union: IRUnionLayout, funcCount: Int, module: IRModule) throws {
        for variant in union.variants {
            for field in variant.fields {
                try validateIRType(field.irType, context: "union '\(union.name)' variant '\(variant.name)' field '\(field.name)'", module: module)
            }
        }
        for (idx, method) in union.methods.enumerated() {
            try checkModuleIndex(
                method.funcID,
                count: funcCount,
                kind: "funcID",
                detail: "union '\(union.name)' method '\(method.name)'"
            )
            guard method.methodID == idx else {
                throw IRVerificationError.mismatchedID(
                    kind: "union '\(union.name)' method '\(method.name)'",
                    expected: idx,
                    actual: method.methodID
                )
            }
            try validateIRMethodSignature(
                method,
                owner: "union '\(union.name)'",
                expectedSelfType: method.isMutating ? .ref(.unionType(union.id)) : .unionType(union.id),
                module: module
            )
        }
        if let deinitFunc = union.deinitFunc {
            let fn = module.functions[deinitFunc]
            try verifyDeinitABI(
                function: fn,
                expectedRefType: .ref(.unionType(union.id)),
                kind: "union '\(union.name)' deinit"
            )
        }
    }

    private static func validateIRMethodSignature(
        _ method: IRMethodEntry,
        owner: String,
        expectedSelfType: IRType,
        module: IRModule
    ) throws {
        let fn = module.functions[method.funcID]
        guard fn.params.count == method.params.count + 1 else {
            throw IRVerificationError.mismatchedSignature(
                kind: "\(owner) method '\(method.name)'",
                detail: "method params=\(method.params.count) but callee has \(fn.params.count) (including self)"
            )
        }
        for (idx, param) in method.params.enumerated() {
            let fnParam = fn.params[idx + 1]
            guard param.name == fnParam.name, param.irType == fnParam.irType else {
                throw IRVerificationError.mismatchedSignature(
                    kind: "\(owner) method '\(method.name)' param '\(param.name)'",
                    detail: "method param metadata disagrees with callee param '\(fnParam.name)'"
                )
            }
        }
        guard let selfParam = fn.params.first,
              selfParam.name == "self",
              selfParam.irType == expectedSelfType else {
            throw IRVerificationError.mismatchedSignature(
                kind: "\(owner) method '\(method.name)'",
                detail: "self parameter must be \(expectedSelfType.displayName) for isMutating=\(method.isMutating)"
            )
        }
        if method.isConsuming && selfParam.passMode != .ownedTransfer {
            throw IRVerificationError.mismatchedSignature(
                kind: "\(owner) method '\(method.name)'",
                detail: "consuming method self parameter must use ownedTransfer pass mode, got \(selfParam.passMode)"
            )
        }
        guard method.returnIRType == fn.returnIRType else {
            throw IRVerificationError.mismatchedSignature(
                kind: "\(owner) method '\(method.name)'",
                detail: "returnIRType \(method.returnIRType.displayName) != callee \(fn.returnIRType.displayName)"
            )
        }
    }

    private static func verifySelfABI(object: IRObjectLayout, function fn: IRFunction, expectedSelfType: IRType) throws {
        guard let first = fn.params.first else {
            throw IRVerificationError.mismatchedSignature(
                kind: "object '\(object.name)' method/init",
                detail: "missing self parameter"
            )
        }
        guard first.name == "self", first.irType == expectedSelfType else {
            throw IRVerificationError.mismatchedSignature(
                kind: "object '\(object.name)' self parameter",
                detail: "expected self: \(expectedSelfType.displayName), got \(first.name): \(first.irType.displayName)"
            )
        }
    }

    private static func verifyDeinitABI(function fn: IRFunction, expectedRefType: IRType, kind: String) throws {
        guard fn.params.count == 1, let selfParam = fn.params.first else {
            throw IRVerificationError.mismatchedSignature(
                kind: kind,
                detail: "T_deinit(T*) ABI requires exactly one self parameter, found \(fn.params.count)"
            )
        }
        guard selfParam.name == "self", selfParam.irType == expectedRefType else {
            throw IRVerificationError.mismatchedSignature(
                kind: kind,
                detail: "T_deinit(T*) self must be \(expectedRefType.displayName), got \(selfParam.irType.displayName)"
            )
        }
        guard selfParam.passMode == .borrowMutable else {
            throw IRVerificationError.mismatchedSignature(
                kind: kind,
                detail: "T_deinit(T*) self must use borrowMutable pass mode"
            )
        }
        guard fn.returnIRType == .void else {
            throw IRVerificationError.mismatchedSignature(
                kind: kind,
                detail: "deinit function must return Void"
            )
        }
    }

    private static func verifyLayoutRecursion(_ module: IRModule) throws {
        enum Node: Hashable {
            case structType(IRTypeID)
            case objectType(IRTypeID)
            case unionType(IRTypeID)
        }
        var visiting = Set<Node>()
        var visited = Set<Node>()
        var stack: [(Node, String)] = []

        func children(of type: IRType) -> [Node] {
            switch type {
            case .structType(let id):
                guard module.structs.indices.contains(id) else { return [] }
                return module.structs[id].fields.map { childNode(from: $0.irType) }.compactMap { $0 }
            case .objectType(let id):
                guard module.objects.indices.contains(id), !module.objects[id].isSynchronized else { return [] }
                return module.objects[id].fields.map { childNode(from: $0.irType) }.compactMap { $0 }
            case .unionType(let id):
                guard module.unions.indices.contains(id) else { return [] }
                return module.unions[id].variants.flatMap { variant in
                    variant.fields.map { childNode(from: $0.irType) }.compactMap { $0 }
                }
            default:
                return []
            }
        }

        func childNode(from type: IRType) -> Node? {
            switch type {
            case .structType(let id): return .structType(id)
            case .objectType(let id):
                guard module.objects.indices.contains(id), !module.objects[id].isSynchronized else { return nil }
                return .objectType(id)
            case .unionType(let id): return .unionType(id)
            default:
                // Pointers, refs, capture cells, buffers, handles, callables, and sync handles
                // are indirections and intentionally break value-recursion cycles.
                return nil
            }
        }

        func describe(_ node: Node) -> (kind: String, name: String) {
            switch node {
            case .structType(let id):
                return ("struct", module.structs.indices.contains(id) ? module.structs[id].name : "struct#\(id)")
            case .objectType(let id):
                return ("object", module.objects.indices.contains(id) ? module.objects[id].name : "object#\(id)")
            case .unionType(let id):
                return ("union", module.unions.indices.contains(id) ? module.unions[id].name : "union#\(id)")
            }
        }

        func dfs(_ node: Node) throws {
            if visited.contains(node) { return }
            if visiting.contains(node) {
                let start = stack.firstIndex(where: { $0.0 == node }) ?? 0
                let cycle = (stack[start...].map { describe($0.0).name } + [describe(node).name]).joined(separator: " -> ")
                let info = describe(node)
                throw IRVerificationError.recursiveLayout(kind: info.kind, name: info.name, cycle: cycle)
            }
            visiting.insert(node)
            let type: IRType
            switch node {
            case .structType(let id): type = .structType(id)
            case .objectType(let id): type = .objectType(id)
            case .unionType(let id): type = .unionType(id)
            }
            stack.append((node, describe(node).name))
            for child in children(of: type) {
                try dfs(child)
            }
            stack.removeLast()
            visiting.remove(node)
            visited.insert(node)
        }

        for sid in module.structs.indices { try dfs(.structType(sid)) }
        for oid in module.objects.indices { try dfs(.objectType(oid)) }
        for uid in module.unions.indices { try dfs(.unionType(uid)) }
    }

    private static func verifySpecialLayoutMetadata(_ module: IRModule) throws {
        func fail(_ detail: String) -> IRVerificationError {
            .invalidABIMetadata(detail: detail)
        }
        func checkRole(_ index: Int?, count: Int, context: String) throws {
            guard let index else { return }
            guard index >= 0 && index < count else {
                throw fail("\(context) role index \(index) out of bounds (count \(count))")
            }
        }
        func requireRole(_ index: Int?, count: Int, context: String, role: String) throws {
            guard let index else { throw fail("\(context) missing required '\(role)' role") }
            try checkRole(index, count: count, context: context)
        }
        for st in module.structs {
            let context = "struct '\(st.name)'"
            let count = st.fields.count
            if let kind = st.specialKind {
                switch kind {
                case .range, .closedRange:
                    try requireRole(st.fieldRoles.start, count: count, context: context, role: "start")
                    try requireRole(st.fieldRoles.end, count: count, context: context, role: "end")
                }
                try checkRole(st.fieldRoles.start, count: count, context: context)
                try checkRole(st.fieldRoles.end, count: count, context: context)
            } else if !st.fieldRoles.isEmpty {
                throw fail("\(context) has field roles without a special-layout kind")
            }
        }
        for obj in module.objects {
            let context = "object '\(obj.name)'"
            let count = obj.fields.count
            let roles = obj.fieldRoles
            for index in [roles.storage, roles.length, roles.capacity, roles.buffer,
                          roles.offset, roles.base, roles.byteOffset, roles.byteLength, roles.handle] {
                try checkRole(index, count: count, context: context)
            }
            if let kind = obj.specialKind {
                switch kind {
                case .array:
                    try requireRole(roles.storage, count: count, context: context, role: "storage")
                    try requireRole(roles.length, count: count, context: context, role: "length")
                    try requireRole(roles.capacity, count: count, context: context, role: "capacity")
                case .fixedArray:
                    try requireRole(roles.storage, count: count, context: context, role: "storage")
                case .slice, .mutSlice:
                    try requireRole(roles.buffer, count: count, context: context, role: "buffer")
                    try requireRole(roles.offset, count: count, context: context, role: "offset")
                    try requireRole(roles.length, count: count, context: context, role: "length")
                case .stringSlice:
                    try requireRole(roles.base, count: count, context: context, role: "base")
                    try requireRole(roles.byteOffset, count: count, context: context, role: "byteOffset")
                    try requireRole(roles.byteLength, count: count, context: context, role: "byteLength")
                case .channelEndpoint:
                    try requireRole(roles.handle, count: count, context: context, role: "handle")
                }
            } else if !roles.isEmpty {
                throw fail("\(context) has field roles without a special-layout kind")
            }
        }
        for union in module.unions {
            let context = "union '\(union.name)'"
            let count = union.variants.count
            let roles = union.variantRoles
            let numericRoles: [(String, Int?)] = [
                ("some", roles.some), ("none", roles.none), ("ok", roles.ok), ("err", roles.err),
                ("sent", roles.sent), ("full", roles.full), ("disconnected", roles.disconnected),
                ("value", roles.value), ("empty", roles.empty), ("closed", roles.closed),
                ("pure", roles.pure), ("contained", roles.contained),
                ("single", roles.single), ("multiple", roles.multiple), ("sync", roles.sync),
                ("isolated", roles.isolated), ("local", roles.local), ("notAPointer", roles.notAPointer),
                ("take", roles.take),
            ]
            for (name, index) in numericRoles {
                try checkRole(index, count: count, context: "\(context).\(name)")
            }
            if let kind = union.specialKind {
                switch kind {
                case .optional:
                    try requireRole(roles.some, count: count, context: context, role: "some")
                    try requireRole(roles.none, count: count, context: context, role: "none")
                case .result:
                    try requireRole(roles.ok, count: count, context: context, role: "ok")
                    try requireRole(roles.err, count: count, context: context, role: "err")
                case .fsError:
                    guard roles.fsErrorRoles.count == count,
                          roles.fsErrorRoles.allSatisfy({ $0 != nil }) else {
                        throw fail("\(context) missing FsError variant role metadata")
                    }
                case .channelSendResult:
                    try requireRole(roles.sent, count: count, context: context, role: "sent")
                    try requireRole(roles.disconnected, count: count, context: context, role: "disconnected")
                    guard roles.channelElementType != nil else {
                        throw fail("\(context) missing channel element type metadata")
                    }
                case .channelTrySendResult:
                    try requireRole(roles.sent, count: count, context: context, role: "sent")
                    try requireRole(roles.full, count: count, context: context, role: "full")
                    try requireRole(roles.disconnected, count: count, context: context, role: "disconnected")
                    guard roles.channelElementType != nil else {
                        throw fail("\(context) missing channel element type metadata")
                    }
                case .channelRecvResult:
                    try requireRole(roles.value, count: count, context: context, role: "value")
                    try requireRole(roles.closed, count: count, context: context, role: "closed")
                    guard roles.channelElementType != nil else {
                        throw fail("\(context) missing channel element type metadata")
                    }
                case .channelTryRecvResult:
                    try requireRole(roles.value, count: count, context: context, role: "value")
                    try requireRole(roles.empty, count: count, context: context, role: "empty")
                    try requireRole(roles.closed, count: count, context: context, role: "closed")
                    guard roles.channelElementType != nil else {
                        throw fail("\(context) missing channel element type metadata")
                    }
                case .reflectSideEffect:
                    guard roles.reflectSideEffectRoles.count == count else {
                        throw fail("\(context) reflectSideEffect roles count \(roles.reflectSideEffectRoles.count) != variants \(count)")
                    }
                    try requireRole(roles.pure, count: count, context: context, role: "pure")
                    try requireRole(roles.contained, count: count, context: context, role: "contained")
                case .reflectPointerAccess:
                    try requireRole(roles.single, count: count, context: context, role: "single")
                    try requireRole(roles.multiple, count: count, context: context, role: "multiple")
                    try requireRole(roles.sync, count: count, context: context, role: "sync")
                    try requireRole(roles.isolated, count: count, context: context, role: "isolated")
                    try requireRole(roles.local, count: count, context: context, role: "local")
                    try requireRole(roles.notAPointer, count: count, context: context, role: "notAPointer")
                case .reflectParamAccess:
                    try requireRole(roles.value, count: count, context: context, role: "value")
                    try requireRole(roles.take, count: count, context: context, role: "take")
                    try requireRole(roles.single, count: count, context: context, role: "single")
                    try requireRole(roles.multiple, count: count, context: context, role: "multiple")
                    try requireRole(roles.sync, count: count, context: context, role: "sync")
                    try requireRole(roles.isolated, count: count, context: context, role: "isolated")
                    try requireRole(roles.local, count: count, context: context, role: "local")
                }
            } else if !roles.isEmpty {
                throw fail("\(context) has variant roles without a special-layout kind")
            }
        }
    }

    private static func verifyABIMetadata(_ module: IRModule) throws {
        var copy = module.layouts
        let source = module.layouts
        let hasABI = !source.builtinLayouts.isEmpty
            || !source.bufferLayouts.isEmpty
            || source.structs.contains(where: { $0.size != 0 || $0.alignment != 1 || $0.fields.contains(where: { $0.offset != 0 || $0.size != 0 }) })
            || source.objects.contains(where: { $0.size != 0 || $0.alignment != 1 || $0.fields.contains(where: { $0.offset != 0 || $0.size != 0 }) })
            || source.unions.contains(where: { $0.size != 0 || $0.alignment != 1 || $0.tagWidth != 0 || $0.payloadOffset != 0 })
        guard hasABI else {
            try verifySpecialLayoutMetadata(module)
            return
        }
        do {
            try copy.finalizeABI(extraBufferElementTypes: module.collectBufferElementTypes())
        } catch {
            throw IRVerificationError.invalidABIMetadata(detail: "layout finalization failed: \(error)")
        }
        try verifySpecialLayoutMetadata(module)
        for idx in source.structs.indices where idx < copy.structs.count {
            let actual = source.structs[idx]
            let expected = copy.structs[idx]
            guard actual.size == expected.size,
                  actual.alignment == expected.alignment,
                  actual.representation == expected.representation,
                  actual.fields.count == expected.fields.count,
                  actual.specialKind == expected.specialKind,
                  actual.fieldRoles == expected.fieldRoles else {
                throw IRVerificationError.invalidABIMetadata(detail: "struct '\(actual.name)' size/alignment/field metadata mismatch")
            }
            for fIdx in actual.fields.indices {
                let af = actual.fields[fIdx]
                let ef = expected.fields[fIdx]
                guard af.offset == ef.offset, af.size == ef.size, af.alignment == ef.alignment else {
                    throw IRVerificationError.invalidABIMetadata(detail: "struct '\(actual.name)' field '\(af.name)' offset/size/alignment mismatch")
                }
            }
            guard actual.destructor == expected.destructor, actual.needsDrop == expected.needsDrop else {
                throw IRVerificationError.invalidABIMetadata(detail: "struct '\(actual.name)' destructor/needsDrop mismatch")
            }
        }
        for idx in source.objects.indices where idx < copy.objects.count {
            let actual = source.objects[idx]
            let expected = copy.objects[idx]
            guard actual.size == expected.size,
                  actual.alignment == expected.alignment,
                  actual.representation == expected.representation,
                  actual.fields.count == expected.fields.count,
                  actual.specialKind == expected.specialKind,
                  actual.fieldRoles == expected.fieldRoles else {
                throw IRVerificationError.invalidABIMetadata(detail: "object '\(actual.name)' size/alignment/field metadata mismatch")
            }
            for fIdx in actual.fields.indices {
                let af = actual.fields[fIdx]
                let ef = expected.fields[fIdx]
                guard af.offset == ef.offset, af.size == ef.size, af.alignment == ef.alignment else {
                    throw IRVerificationError.invalidABIMetadata(detail: "object '\(actual.name)' field '\(af.name)' offset/size/alignment mismatch")
                }
            }
            guard actual.destructor == expected.destructor, actual.needsDrop == expected.needsDrop else {
                throw IRVerificationError.invalidABIMetadata(detail: "object '\(actual.name)' destructor/needsDrop mismatch")
            }
        }
        for idx in source.unions.indices where idx < copy.unions.count {
            let actual = source.unions[idx]
            let expected = copy.unions[idx]
            guard actual.size == expected.size,
                  actual.alignment == expected.alignment,
                  actual.tagWidth == expected.tagWidth,
                  actual.tagEncoding == expected.tagEncoding,
                  actual.payloadOffset == expected.payloadOffset,
                  actual.representation == expected.representation,
                  actual.destructor == expected.destructor,
                  actual.needsDrop == expected.needsDrop,
                  actual.specialKind == expected.specialKind,
                  actual.variantRoles == expected.variantRoles,
                  actual.variants.count == expected.variants.count else {
                throw IRVerificationError.invalidABIMetadata(detail: "union '\(actual.name)' ABI metadata mismatch")
            }
            for vIdx in actual.variants.indices {
                let av = actual.variants[vIdx]
                let ev = expected.variants[vIdx]
                guard av.payloadOffset == ev.payloadOffset,
                      av.payloadSize == ev.payloadSize,
                      av.payloadAlignment == ev.payloadAlignment,
                      av.fields.count == ev.fields.count else {
                    throw IRVerificationError.invalidABIMetadata(detail: "union '\(actual.name)' variant '\(av.name)' payload metadata mismatch")
                }
                for fIdx in av.fields.indices {
                    let af = av.fields[fIdx]
                    let ef = ev.fields[fIdx]
                    guard af.offset == ef.offset, af.size == ef.size, af.alignment == ef.alignment else {
                        throw IRVerificationError.invalidABIMetadata(detail: "union '\(actual.name)' variant '\(av.name)' field '\(af.name)' mismatch")
                    }
                }
            }
        }
        guard source.builtinLayouts == copy.builtinLayouts else {
            throw IRVerificationError.invalidABIMetadata(detail: "builtin ABI layout records mismatch")
        }
        for layout in source.bufferLayouts {
            try validateIRType(layout.elementType, context: "buffer layout metadata", module: module)
            let (size, alignment) = source.layoutSizeAndAlignment(of: layout.elementType)
            let elementNeedsDrop = source.typeNeedsDrop(layout.elementType)
            let expectedDestructor = elementNeedsDrop ? source.destructorRecord(for: layout.elementType) : .none
            guard layout.elementSize == size,
                  layout.elementAlignment == alignment,
                  layout.elementNeedsDrop == elementNeedsDrop,
                  layout.elementDestructor == expectedDestructor,
                  layout.skipsUninitializedSlots,
                  layout.dropStrategy == (elementNeedsDrop ? .traverseElements : .none) else {
                throw IRVerificationError.invalidABIMetadata(
                    detail: "buffer layout '\(layout.elementType.displayName(in: source))' drop metadata mismatch"
                )
            }
        }
        guard source.bufferLayouts == copy.bufferLayouts else {
            throw IRVerificationError.invalidABIMetadata(detail: "buffer storage layout records mismatch")
        }
        for idx in source.globals.indices where idx < copy.globals.count {
            let actual = source.globals[idx]
            let expected = copy.globals[idx]
            guard actual.needsDrop == expected.needsDrop,
                  actual.destructor == expected.destructor,
                  actual.hasMovedState == expected.hasMovedState else {
                throw IRVerificationError.invalidABIMetadata(detail: "global '\(actual.name)' needsDrop/destructor/moved-state mismatch")
            }
        }
    }

    /// Verifies only the incrementally appended function and layout entries when
    /// `module` extends `previousLayouts`/`previousFunctionCount` monotonically.
    /// Falls back to full structural verification whenever a previously verified
    /// prefix changed.
    public static func verifyIncremental(
        _ module: IRModule,
        previousLayouts: IRLayoutTable,
        previousFunctionCount: Int,
        checkValueRecursiveLayouts: Bool = false
    ) throws {
        guard previousFunctionCount >= 0,
              previousFunctionCount <= module.functions.count,
              layoutPrefixIsStable(previousLayouts, module.layouts) else {
            try verify(module, startingAtFunction: 0, checkValueRecursiveLayouts: checkValueRecursiveLayouts)
            return
        }
        let funcCount = module.functions.count
        let globalCount = module.globals.count
        if let mainID = module.mainFuncID {
            try checkModuleIndex(mainID, count: funcCount, kind: "mainFuncID", detail: "module.mainFuncID")
        }
        for gid in module.globalInitOrder {
            try checkModuleIndex(gid, count: globalCount, kind: "globalID", detail: "module.globalInitOrder")
        }

        let oldStructs = previousLayouts.structs.count
        for idx in oldStructs..<module.structs.count {
            try verifyStructLayoutEntry(module.structs[idx], index: idx, funcCount: funcCount, module: module)
        }
        let oldObjects = previousLayouts.objects.count
        for idx in oldObjects..<module.objects.count {
            try verifyObjectLayoutEntry(module.objects[idx], index: idx, funcCount: funcCount, module: module)
        }
        let oldUnions = previousLayouts.unions.count
        for idx in oldUnions..<module.unions.count {
            try verifyUnionLayoutEntry(module.unions[idx], index: idx, funcCount: funcCount, module: module)
        }
        let oldGlobals = previousLayouts.globals.count
        for idx in oldGlobals..<module.globals.count {
            try verifyGlobalLayoutEntry(module.globals[idx], index: idx, funcCount: funcCount, module: module)
        }

        for fid in previousFunctionCount..<module.functions.count {
            let fn = module.functions[fid]
            guard fn.id == fid else {
                throw IRVerificationError.mismatchedID(kind: "function", expected: fid, actual: fn.id)
            }
            try verifyFunctionSignatureMetadata(fn, module: module)
            try verify(function: fn, in: module)
        }

        let layoutsEqual = previousLayouts == module.layouts
        if !layoutsEqual {
            if checkValueRecursiveLayouts {
                try verifyLayoutRecursion(module)
            }
            try verifyABIMetadata(module)
        }
    }

    private static func layoutPrefixIsStable(
        _ previous: IRLayoutTable,
        _ current: IRLayoutTable
    ) -> Bool {
        guard previous.structs.count <= current.structs.count,
              previous.unions.count <= current.unions.count,
              previous.objects.count <= current.objects.count,
              previous.globals.count <= current.globals.count,
              previous.globalInitOrder.count <= current.globalInitOrder.count,
              previous.structIDByName.count <= current.structIDByName.count,
              previous.unionIDByName.count <= current.unionIDByName.count,
              previous.objectIDByName.count <= current.objectIDByName.count,
              previous.globalIDByName.count <= current.globalIDByName.count else {
            return false
        }
        guard previous.structs.elementsEqual(current.structs.prefix(previous.structs.count)),
              previous.unions.elementsEqual(current.unions.prefix(previous.unions.count)),
              previous.objects.elementsEqual(current.objects.prefix(previous.objects.count)),
              previous.globals.elementsEqual(current.globals.prefix(previous.globals.count)),
              previous.globalInitOrder.elementsEqual(current.globalInitOrder.prefix(previous.globalInitOrder.count)),
              previous.builtinLayouts.elementsEqual(current.builtinLayouts.prefix(previous.builtinLayouts.count)),
              previous.bufferLayouts.elementsEqual(current.bufferLayouts.prefix(previous.bufferLayouts.count)) else {
            return false
        }
        return true
    }

    private static func verifyStructLayoutEntry(
        _ st: IRStructLayout,
        index idx: Int,
        funcCount: Int,
        module: IRModule
    ) throws {
        guard st.id == idx else {
            throw IRVerificationError.mismatchedID(kind: "struct", expected: idx, actual: st.id)
        }
        try checkOptionalFuncID(st.deinitFunc, funcCount: funcCount, detail: "struct '\(st.name)' deinitFunc")
        for field in st.fields {
            try validateIRType(field.irType, context: "struct '\(st.name)' field '\(field.name)'", module: module)
        }
        if let deinitFunc = st.deinitFunc {
            try verifyDeinitABI(
                function: module.functions[deinitFunc],
                expectedRefType: .ref(.structType(st.id)),
                kind: "struct '\(st.name)' deinit"
            )
        }
    }

    private static func verifyObjectLayoutEntry(
        _ obj: IRObjectLayout,
        index idx: Int,
        funcCount: Int,
        module: IRModule
    ) throws {
        guard obj.id == idx else {
            throw IRVerificationError.mismatchedID(kind: "object", expected: idx, actual: obj.id)
        }
        try verifyObjectMetadata(obj, funcCount: funcCount, module: module)
    }

    private static func verifyUnionLayoutEntry(
        _ union: IRUnionLayout,
        index idx: Int,
        funcCount: Int,
        module: IRModule
    ) throws {
        guard union.id == idx else {
            throw IRVerificationError.mismatchedID(kind: "union", expected: idx, actual: union.id)
        }
        try verifyUnionMetadata(union, funcCount: funcCount, module: module)
    }

    private static func verifyGlobalLayoutEntry(
        _ global: IRGlobal,
        index idx: Int,
        funcCount: Int,
        module: IRModule
    ) throws {
        guard global.id == idx else {
            throw IRVerificationError.mismatchedID(kind: "global", expected: idx, actual: global.id)
        }
        try checkOptionalFuncID(global.initFunc, funcCount: funcCount, detail: "global '\(global.name)' initFunc")
        try validateIRType(global.irType, context: "global '\(global.name)'", module: module)
    }

    private static func verifyFunctionSignatureMetadata(_ fn: IRFunction, module: IRModule) throws {
        try validateIRType(fn.returnIRType, context: "function '\(fn.name)' return type", module: module)
        for (idx, param) in fn.params.enumerated() {
            try validateIRType(param.irType, context: "function '\(fn.name)' param #\(idx) '\(param.name)'", module: module)
        }
        for capture in fn.captures {
            try validateIRType(capture.type, context: "function '\(fn.name)' capture '\(capture.name)'", module: module)
        }
    }

    private static func verifyModuleMetadata(_ module: IRModule, checkValueRecursiveLayouts: Bool) throws {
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
            for field in st.fields {
                try validateIRType(field.irType, context: "struct '\(st.name)' field '\(field.name)'", module: module)
            }
            if let deinitFunc = st.deinitFunc {
                let fn = module.functions[deinitFunc]
                try verifyDeinitABI(
                    function: fn,
                    expectedRefType: .ref(.structType(st.id)),
                    kind: "struct '\(st.name)' deinit"
                )
            }
        }

        for (idx, obj) in module.objects.enumerated() {
            guard obj.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "object", expected: idx, actual: obj.id)
            }
            try verifyObjectMetadata(obj, funcCount: funcCount, module: module)
        }

        for (idx, union) in module.unions.enumerated() {
            guard union.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "union", expected: idx, actual: union.id)
            }
            try verifyUnionMetadata(union, funcCount: funcCount, module: module)
        }

        for (idx, g) in module.globals.enumerated() {
            guard g.id == idx else {
                throw IRVerificationError.mismatchedID(kind: "global", expected: idx, actual: g.id)
            }
            try checkOptionalFuncID(g.initFunc, funcCount: funcCount, detail: "global '\(g.name)' initFunc")
            try validateIRType(g.irType, context: "global '\(g.name)'", module: module)
        }

        for (idx, fn) in module.functions.enumerated() where fn.id != idx {
            throw IRVerificationError.mismatchedID(kind: "function", expected: idx, actual: fn.id)
        }
        for fn in module.functions {
            try validateIRType(fn.returnIRType, context: "function '\(fn.name)' return type", module: module)
            for (idx, param) in fn.params.enumerated() {
                try validateIRType(param.irType, context: "function '\(fn.name)' param #\(idx) '\(param.name)'", module: module)
            }
            for capture in fn.captures {
                try validateIRType(capture.type, context: "function '\(fn.name)' capture '\(capture.name)'", module: module)
            }
        }

        if checkValueRecursiveLayouts {
            try verifyLayoutRecursion(module)
        }
        try verifyABIMetadata(module)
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

        // Inline IR types carried by instructions must reference valid nominal IDs.
        case .numericConvert(_, let target, _):
            try validateIRType(target, context: "numericConvert in '\(fn.name)'", module: module)
        case .intrinsic(_, _, let typeArgs, _):
            for arg in typeArgs {
                if case .pointer(let kind, let pointee) = arg, let irPointee = pointee.primitiveIRType {
                    try validateIRType(.pointer(kind, irPointee), context: "intrinsic in '\(fn.name)'", module: module)
                } else if case .buffer(let elem) = arg, let irElem = elem.primitiveIRType {
                    try validateIRType(.buffer(irElem), context: "intrinsic in '\(fn.name)'", module: module)
                } else if case .moveRoot(let elem) = arg, let irElem = elem.primitiveIRType {
                    try validateIRType(.moveRoot(irElem), context: "intrinsic in '\(fn.name)'", module: module)
                } else if case .channelHandle(let elem) = arg, let irElem = elem.primitiveIRType {
                    try validateIRType(.channelHandle(irElem), context: "intrinsic in '\(fn.name)'", module: module)
                }
            }
        case .loadConst(_, let value):
            if case .invocationInfo(let descriptor) = value {
                try validateInvocationDescriptor(descriptor, context: "invocationInfo in '\(fn.name)'", module: module)
            }
        case .dropValue(_, let drop):
            try validateIRType(drop.type, context: "dropValue in '\(fn.name)'", module: module)
        case .dropIfLive(_, _, let drop):
            try validateIRType(drop.type, context: "dropIfLive in '\(fn.name)'", module: module)
        case .reflect(_, _, let targetType, _):
            if let targetType, case .pointer(let kind, let pointee) = targetType, let irPointee = pointee.primitiveIRType {
                try validateIRType(.pointer(kind, irPointee), context: "reflect in '\(fn.name)'", module: module)
            }
        case .reflectMethod(_, let target, _, let methodID, _):
            if let methodID {
                let targetType = fn.locals[target].type
                let nominal = nominalIRType(targetType)
                if case .objectType(let oid) = nominal {
                    guard module.objects.indices.contains(oid),
                          module.objects[oid].methodEntry(id: methodID) != nil else {
                        throw IRVerificationError.outOfBoundsOperandID(
                            funcID: fn.id,
                            name: fn.name,
                            blockID: blockID,
                            kind: "methodID",
                            id: methodID,
                            count: module.objects.indices.contains(oid) ? module.objects[oid].methods.count : 0
                        )
                    }
                } else if case .unionType(let uid) = nominal {
                    guard module.unions.indices.contains(uid),
                          module.unions[uid].methodEntry(id: methodID) != nil else {
                        throw IRVerificationError.outOfBoundsOperandID(
                            funcID: fn.id,
                            name: fn.name,
                            blockID: blockID,
                            kind: "methodID",
                            id: methodID,
                            count: module.unions.indices.contains(uid) ? module.unions[uid].methods.count : 0
                        )
                    }
                }
            }

        case .copy, .unary, .binary,
             .allocCell, .loadCell, .storeCell,
             .constructBuffer, .getUnionTag,
             .refLocal, .refCell, .refPointer, .loadRef, .storeRef, .swapRef, .makeLocalPtrFromRef,
             .allocPointer, .convertPointer, .derefPointer,
             .initMoveFlag, .markMoved, .markLive, .checkNotMoved,
             .pushDropGuard, .pushConditionalDropGuard, .popDropGuard, .pushRegion, .popRegion,
             .callIndirect, .lockMonitor, .unlockMonitor, .compileError:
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
        case .unionType(let id):
            guard module.unions.indices.contains(id) else { return }
            let maxFields = module.unions[id].variants.map(\.fields.count).max() ?? 0
            try checkID(fieldIndex, count: maxFields, kind: "fieldIndex", in: fn, blockID: blockID)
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

    private static func unionTypeID(of reg: IRReg, in fn: IRFunction) -> IRTypeID? {
        if case .unionType(let id) = fn.locals[reg].type { return id }
        return nil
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
            // Resolve tag provenance from `getUnionTag` instructions in this function.
            var tagUnionID: IRTypeID? = nil
            for block in fn.blocks {
                for inst in block.instructions {
                    if case .getUnionTag(let dst, let target) = inst, dst == tag {
                        if let uid = unionTypeID(of: target, in: fn) {
                            tagUnionID = uid
                        }
                    }
                }
            }
            if let uid = tagUnionID, module.unions.indices.contains(uid) {
                let variantCount = module.unions[uid].variants.count
                for c in cases {
                    try checkID(c.variantIndex, count: variantCount, kind: "variantIndex", in: fn, blockID: blockID)
                }
            } else {
                // A switchTag on an untracked tag still cannot use a negative variant index.
                for c in cases where c.variantIndex < 0 {
                    throw IRVerificationError.outOfBoundsOperandID(
                        funcID: fn.id,
                        name: fn.name,
                        blockID: blockID,
                        kind: "variantIndex",
                        id: c.variantIndex,
                        count: 0
                    )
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

    // MARK: - Type & Signature Verification

    private static func isNumericType(_ type: IRType) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64:
            return true
        default:
            return false
        }
    }

    private static func isIntegerType(_ type: IRType) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64:
            return true
        default:
            return false
        }
    }

    private static func isSignedOrFloatType(_ type: IRType) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64, .float32, .float64:
            return true
        default:
            return false
        }
    }

    private static func typesCompatible(_ actual: IRType, _ expected: IRType) -> Bool {
        if actual == expected { return true }
        switch (actual, expected) {
        case (.pointer(let actualKind, let actualPointee), .pointer(let expectedKind, let expectedPointee)):
            if actualPointee == .invocationInfo {
                switch expectedPointee {
                case .invocation, .invocationInfo:
                    return actualKind == expectedKind
                default:
                    break
                }
            }
            return actualKind == expectedKind && typesCompatible(actualPointee, expectedPointee)
        case (.buffer(let actualElem), .buffer(let expectedElem)),
             (.moveRoot(let actualElem), .moveRoot(let expectedElem)),
             (.channelHandle(let actualElem), .channelHandle(let expectedElem)),
             (.ref(let actualElem), .ref(let expectedElem)),
             (.captureCell(let actualElem), .captureCell(let expectedElem)):
            return typesCompatible(actualElem, expectedElem)
        case (.function(let actualSig), .function(let expectedSig)),
             (.erasedClosure(let actualSig), .erasedClosure(let expectedSig)):
            guard actualSig.params.count == expectedSig.params.count else { return false }
            guard zip(actualSig.params, expectedSig.params).allSatisfy({ typesCompatible($0.0, $0.1) }),
                  typesCompatible(actualSig.returnType, expectedSig.returnType),
                  actualSig.effects.isSubset(of: expectedSig.effects) else { return false }
            // Capture lists are ABI metadata on closure values; source function types do
            // not encode captures for assignability. Instruction-level verification checks
            // `makeClosure`/`createInvocation` capture counts against the callee signature.
            return true
        case (.invocation(let actualSig), .invocation(let expectedSig)):
            // A source-level `Invocation<R>` may omit bound parameter types; when present
            // both sides must agree. Effects obey normal subset assignability.
            guard expectedSig.params.isEmpty
                    || (actualSig.params.count == expectedSig.params.count
                        && zip(actualSig.params, expectedSig.params).allSatisfy({ typesCompatible($0.0, $0.1) })),
                  typesCompatible(actualSig.returnType, expectedSig.returnType),
                  actualSig.effects.isSubset(of: expectedSig.effects) else { return false }
            return true
        case (.threadHandle(let actualSig), .threadHandle(let expectedSig)):
            return typesCompatible(actualSig.returnType, expectedSig.returnType)
                && actualSig.effects.isSubset(of: expectedSig.effects)
        default:
            return false
        }
    }

    private static func verifyInstructionTypes(
        _ inst: IRInst,
        in fn: IRFunction,
        blockID: IRBlockID,
        module: IRModule,
        constructedVariants: inout [IRReg: (unionID: IRTypeID, variantIndex: Int)]
    ) throws {
        func local(_ reg: IRReg) -> IRType { fn.locals[reg].type }
        func fail(_ detail: String) -> IRVerificationError {
            IRVerificationError.invalidInstructionType(funcID: fn.id, name: fn.name, blockID: blockID, detail: detail)
        }
        func expect(_ actual: IRType, _ expected: IRType, _ what: String) throws {
            guard typesCompatible(actual, expected) else {
                throw fail("\(what): expected \(expected.displayName), got \(actual.displayName)")
            }
        }

        switch inst {
        case .loadConst(let dst, let value):
            let dstType = local(dst)
            switch value {
            case .int8: try expect(dstType, .int8, "loadConst int8")
            case .int16: try expect(dstType, .int16, "loadConst int16")
            case .int32: try expect(dstType, .int32, "loadConst int32")
            case .int64: try expect(dstType, .int64, "loadConst int64")
            case .uint8: try expect(dstType, .uint8, "loadConst uint8")
            case .uint16: try expect(dstType, .uint16, "loadConst uint16")
            case .uint32: try expect(dstType, .uint32, "loadConst uint32")
            case .uint64: try expect(dstType, .uint64, "loadConst uint64")
            case .float32: try expect(dstType, .float32, "loadConst float32")
            case .float64: try expect(dstType, .float64, "loadConst float64")
            case .string: try expect(dstType, .string, "loadConst string")
            case .bool: try expect(dstType, .bool, "loadConst bool")
            case .void: try expect(dstType, .void, "loadConst void")
            case .uninitialized:
                break
            case .invocationInfo:
                try expect(dstType, .invocationInfo, "loadConst invocationInfo")
            case .methodReference:
                try expect(dstType, .string, "loadConst methodReference")
            }

        case .copy(let dst, let src):
            let dstType = local(dst)
            let srcType = local(src)
            guard typesCompatible(srcType, dstType) || typesCompatible(dstType, srcType) else {
                throw fail("copy destination/source mismatch: destination \(dstType.displayName), source \(srcType.displayName)")
            }

        case .unary(let dst, let op, let src):
            let srcType = local(src)
            let dstType = local(dst)
            switch op {
            case .not:
                try expect(srcType, .bool, "unary not operand")
                try expect(dstType, .bool, "unary not result")
            case .negate:
                guard isSignedOrFloatType(srcType) else {
                    throw fail("unary negate requires signed numeric operand, got \(srcType.displayName)")
                }
                try expect(dstType, srcType, "unary negate result")
            case .bitNot:
                guard isIntegerType(srcType) else {
                    throw fail("unary bitNot requires integer operand, got \(srcType.displayName)")
                }
                try expect(dstType, srcType, "unary bitNot result")
            }

        case .binary(let dst, let op, let lhs, let rhs):
            let lhsType = local(lhs)
            let rhsType = local(rhs)
            let dstType = local(dst)
            switch op {
            case .equal, .notEqual:
                guard typesCompatible(lhsType, rhsType) else {
                    throw fail("binary \(op.symbol) operand types differ: \(lhsType.displayName) vs \(rhsType.displayName)")
                }
                try expect(dstType, .bool, "comparison result")
            case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
                guard typesCompatible(lhsType, rhsType) else {
                    throw fail("binary \(op.symbol) operand types differ: \(lhsType.displayName) vs \(rhsType.displayName)")
                }
                guard isNumericType(lhsType) || lhsType == .string else {
                    throw fail("ordering comparison requires numeric/string operands, got \(lhsType.displayName)")
                }
                try expect(dstType, .bool, "comparison result")
            case .logicalAnd, .logicalOr, .logicalXor:
                try expect(lhsType, .bool, "logical lhs")
                try expect(rhsType, .bool, "logical rhs")
                try expect(dstType, .bool, "logical result")
            case .concat:
                try expect(lhsType, .string, "concat lhs")
                try expect(rhsType, .string, "concat rhs")
                try expect(dstType, .string, "concat result")
            case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
                 .bitAnd, .bitOr, .bitXor, .shl, .shr:
                guard typesCompatible(lhsType, rhsType) else {
                    throw fail("binary \(op.symbol) operand types differ: \(lhsType.displayName) vs \(rhsType.displayName)")
                }
                try expect(dstType, lhsType, "binary \(op.symbol) result")
                if op == .divide {
                    guard lhsType == .float32 || lhsType == .float64 else {
                        throw fail("binary / requires floating-point operands, got \(lhsType.displayName)")
                    }
                } else if op == .intDivide || op == .intModulo || op == .bitAnd || op == .bitOr || op == .bitXor || op == .shl || op == .shr {
                    guard isIntegerType(lhsType) else {
                        throw fail("binary \(op.symbol) requires integer operands, got \(lhsType.displayName)")
                    }
                } else if op == .add || op == .subtract || op == .multiply {
                    guard isNumericType(lhsType) else {
                        throw fail("binary \(op.symbol) requires numeric operands, got \(lhsType.displayName)")
                    }
                }
            }

        case .numericConvert(let dst, let target, let src):
            guard isNumericType(target) else {
                throw fail("numericConvert target must be numeric, got \(target.displayName)")
            }
            guard isNumericType(local(src)) else {
                throw fail("numericConvert source must be numeric, got \(local(src).displayName)")
            }
            try expect(local(dst), target, "numericConvert destination")

        case .loadGlobal(let dst, let gid):
            try expect(local(dst), module.globals[gid].irType, "loadGlobal result")

        case .storeGlobal(let gid, let src):
            try expect(local(src), module.globals[gid].irType, "storeGlobal value")

        case .takeGlobal(let dst, let gid, _):
            try expect(local(dst), module.globals[gid].irType, "takeGlobal result")

        case .markGlobalMoved:
            break

        case .allocCell(let dst, let initial):
            try expect(local(dst), .captureCell(local(initial)), "allocCell type")

        case .loadCell(let dst, let cell):
            guard case .captureCell(let inner) = local(cell) else {
                throw fail("loadCell requires captureCell register, got \(local(cell).displayName)")
            }
            try expect(local(dst), inner, "loadCell result")

        case .storeCell(let cell, let src, _):
            guard case .captureCell(let inner) = local(cell) else {
                throw fail("storeCell requires captureCell register, got \(local(cell).displayName)")
            }
            try expect(local(src), inner, "storeCell value")

        case .makeClosure(let dst, let funcID, let captures):
            let fn = module.functions[funcID]
            guard captures.count == fn.captureCount else {
                throw fail("makeClosure capture count \(captures.count) != function '\(fn.name)' captureCount \(fn.captureCount)")
            }
            for (idx, reg) in captures.enumerated() {
                guard case .captureCell = local(reg) else {
                    throw fail("makeClosure capture #\(idx) must be a captureCell register, got \(local(reg).displayName)")
                }
            }
            let erasedSig = IRFunctionSignature(
                params: fn.signature.params,
                paramIsTake: fn.signature.paramIsTake,
                returnType: fn.signature.returnType,
                effects: fn.signature.effects,
                captures: []
            )
            if fn.captureCount > 0 {
                try expect(local(dst), .erasedClosure(erasedSig), "makeClosure result")
            } else if case .erasedClosure = local(dst) {
                try expect(local(dst), .erasedClosure(erasedSig), "makeClosure result")
            } else {
                try expect(local(dst), .function(erasedSig), "makeClosure result")
            }

        case .loadCapture(let dst, let index):
            guard fn.captures.indices.contains(index) else {
                throw fail("loadCapture index \(index) has no capture signature")
            }
            try expect(local(dst), .captureCell(fn.captures[index].type), "loadCapture result")

        case .constructStruct(let dst, let typeID, let fieldRegs):
            let st = module.structs[typeID]
            guard fieldRegs.count == st.fields.count else {
                throw fail("constructStruct '\(st.name)' has \(fieldRegs.count) fields, expected \(st.fields.count)")
            }
            for (idx, reg) in fieldRegs.enumerated() {
                try expect(local(reg), st.fields[idx].irType, "constructStruct '\(st.name)' field '\(st.fields[idx].name)'")
            }
            try expect(local(dst), .structType(typeID), "constructStruct result")

        case .constructObject(let dst, let typeID, let fieldRegs):
            let obj = module.objects[typeID]
            guard fieldRegs.count == obj.fields.count else {
                throw fail("constructObject '\(obj.name)' has \(fieldRegs.count) fields, expected \(obj.fields.count)")
            }
            for (idx, reg) in fieldRegs.enumerated() {
                try expect(local(reg), obj.fields[idx].irType, "constructObject '\(obj.name)' field '\(obj.fields[idx].name)'")
            }
            try expect(local(dst), .objectType(typeID), "constructObject result")

        case .constructSyncObject(let dst, let typeID, let fieldRegs):
            let obj = module.objects[typeID]
            guard obj.isSynchronized else {
                throw fail("constructSyncObject '\(obj.name)' layout is not synchronized")
            }
            guard fieldRegs.count == obj.fields.count else {
                throw fail("constructSyncObject '\(obj.name)' has \(fieldRegs.count) fields, expected \(obj.fields.count)")
            }
            for (idx, reg) in fieldRegs.enumerated() {
                try expect(local(reg), obj.fields[idx].irType, "constructSyncObject '\(obj.name)' field '\(obj.fields[idx].name)'")
            }
            try expect(local(dst), .syncObjectType(typeID), "constructSyncObject result")

        case .constructUnion(let dst, let typeID, let variantIndex, let fieldRegs):
            let union = module.unions[typeID]
            guard union.variants.indices.contains(variantIndex) else {
                throw fail("constructUnion variant index \(variantIndex) out of bounds")
            }
            let variant = union.variants[variantIndex]
            guard fieldRegs.count == variant.fields.count else {
                throw fail("constructUnion '\(union.name).\(variant.name)' has \(fieldRegs.count) fields, expected \(variant.fields.count)")
            }
            for (idx, reg) in fieldRegs.enumerated() {
                try expect(local(reg), variant.fields[idx].irType, "constructUnion '\(union.name).\(variant.name)' field '\(variant.fields[idx].name)'")
            }
            try expect(local(dst), .unionType(typeID), "constructUnion result")
            constructedVariants[dst] = (typeID, variantIndex)

        case .constructBuffer(let dst, let elements, _):
            guard case .buffer(let elemType) = local(dst) else {
                throw fail("constructBuffer destination must be buffer type, got \(local(dst).displayName)")
            }
            for reg in elements {
                try expect(local(reg), elemType, "constructBuffer element")
            }

        case .getField(let dst, let target, let fieldIndex):
            let fieldType: IRType
            switch local(target) {
            case .structType(let sid):
                fieldType = module.structs[sid].fields[fieldIndex].irType
            case .objectType(let oid), .syncObjectType(let oid):
                fieldType = module.objects[oid].fields[fieldIndex].irType
            default:
                throw fail("getField target must be struct/object/syncObject, got \(local(target).displayName)")
            }
            try expect(local(dst), fieldType, "getField result")

        case .getUnionTag(let dst, let target):
            guard case .unionType = local(target) else {
                throw fail("getUnionTag target must be union, got \(local(target).displayName)")
            }
            try expect(local(dst), .int64, "getUnionTag result")

        case .getUnionField(let dst, let target, let fieldIndex):
            guard case .unionType(let uid) = local(target) else {
                throw fail("getUnionField target must be union, got \(local(target).displayName)")
            }
            let union = module.unions[uid]
            if let known = constructedVariants[target], known.unionID == uid {
                let field = union.variants[known.variantIndex].fields[fieldIndex]
                try expect(local(dst), field.irType, "getUnionField variant field")
            } else {
                let candidateTypes = union.variants.compactMap { variant -> IRType? in
                    variant.fields.indices.contains(fieldIndex) ? variant.fields[fieldIndex].irType : nil
                }
                if !candidateTypes.contains(where: { typesCompatible(local(dst), $0) }) {
                    throw fail("getUnionField result type \(local(dst).displayName) does not match any variant field at index \(fieldIndex)")
                }
            }

        case .refLocal(let dst, let target):
            try expect(local(dst), .ref(local(target)), "refLocal result")

        case .refGlobal(let dst, let gid):
            try expect(local(dst), .ref(module.globals[gid].irType), "refGlobal result")

        case .refCell(let dst, let cell):
            guard case .captureCell(let inner) = local(cell) else {
                throw fail("refCell requires captureCell register, got \(local(cell).displayName)")
            }
            try expect(local(dst), .ref(inner), "refCell result")

        case .refPointer(let dst, let ptr):
            guard case .pointer(_, let pointee) = local(ptr) else {
                throw fail("refPointer requires pointer register, got \(local(ptr).displayName)")
            }
            try expect(local(dst), .ref(pointee), "refPointer result")

        case .refField(let dst, let baseRef, let fieldIndex, let autoDeref):
            guard case .ref(let baseType) = local(baseRef) else {
                throw fail("refField requires Ref base, got \(local(baseRef).displayName)")
            }
            guard case .ref(let dstInner) = local(dst) else {
                throw fail("refField result must be Ref, got \(local(dst).displayName)")
            }
            switch baseType {
            case .structType(let sid):
                let fieldType = module.structs[sid].fields[fieldIndex].irType
                if autoDeref {
                    guard case .pointer(_, let pointee) = fieldType else {
                        throw fail("refField autoDerefPointer requires pointer field, got \(fieldType.displayName)")
                    }
                    try expect(local(dst), .ref(pointee), "refField auto-deref result")
                } else {
                    try expect(local(dst), .ref(fieldType), "refField result")
                }
            case .objectType(let oid), .syncObjectType(let oid):
                let fieldType = module.objects[oid].fields[fieldIndex].irType
                if autoDeref {
                    guard case .pointer(_, let pointee) = fieldType else {
                        throw fail("refField autoDerefPointer requires pointer field, got \(fieldType.displayName)")
                    }
                    try expect(local(dst), .ref(pointee), "refField auto-deref result")
                } else {
                    try expect(local(dst), .ref(fieldType), "refField result")
                }
            case .unionType(let uid):
                guard module.unions.indices.contains(uid) else {
                    throw fail("refField references unknown union #\(uid)")
                }
                let candidateTypes = module.unions[uid].variants.compactMap { variant -> IRType? in
                    variant.fields.indices.contains(fieldIndex) ? variant.fields[fieldIndex].irType : nil
                }
                if autoDeref {
                    let candidatePointees = candidateTypes.compactMap { type -> IRType? in
                        guard case .pointer(_, let pointee) = type else { return nil }
                        return pointee
                    }
                    guard candidatePointees.contains(where: { typesCompatible(dstInner, $0) }) else {
                        throw fail("refField autoDerefPointer result type \(dstInner.displayName) does not match any union variant pointer field at index \(fieldIndex)")
                    }
                } else {
                    guard candidateTypes.contains(where: { typesCompatible(dstInner, $0) }) else {
                        throw fail("refField result type \(dstInner.displayName) does not match any union variant field at index \(fieldIndex)")
                    }
                }
            default:
                throw fail("refField base ref type must be nominal aggregate, got \(baseType.displayName)")
            }

        case .loadRef(let dst, let ref):
            guard case .ref(let inner) = local(ref) else {
                throw fail("loadRef requires Ref register, got \(local(ref).displayName)")
            }
            try expect(local(dst), inner, "loadRef result")

        case .storeRef(let ref, let src, _):
            guard case .ref(let inner) = local(ref) else {
                throw fail("storeRef requires Ref register, got \(local(ref).displayName)")
            }
            try expect(local(src), inner, "storeRef value")

        case .swapRef(let dst, let ref, let src):
            guard case .ref(let inner) = local(ref) else {
                throw fail("swapRef requires Ref register, got \(local(ref).displayName)")
            }
            try expect(local(src), inner, "swapRef value")
            try expect(local(dst), inner, "swapRef result")

        case .makeLocalPtrFromRef(let dst, let kind, let ref):
            guard case .ref(let inner) = local(ref) else {
                throw fail("makeLocalPtrFromRef requires Ref register, got \(local(ref).displayName)")
            }
            guard kind.isLocal else {
                throw fail("makeLocalPtrFromRef requires local pointer kind, got \(kind.modifierDescription)")
            }
            try expect(local(dst), .pointer(kind, inner), "makeLocalPtrFromRef result")

        case .allocPointer(let dst, let kind, let src):
            try expect(local(dst), .pointer(kind, local(src)), "allocPointer result")

        case .convertPointer(let dst, let kind, let src):
            guard case .pointer(_, let srcPointee) = local(src) else {
                throw fail("convertPointer requires pointer source, got \(local(src).displayName)")
            }
            try expect(local(dst), .pointer(kind, srcPointee), "convertPointer result")

        case .derefPointer(let dst, let ptr):
            guard case .pointer(_, let pointee) = local(ptr) else {
                throw fail("derefPointer requires pointer source, got \(local(ptr).displayName)")
            }
            try expect(local(dst), pointee, "derefPointer result")

        case .initMoveFlag(let flag, _):
            try expect(local(flag), .bool, "initMoveFlag register")

        case .markMoved(let flag), .markLive(let flag):
            try expect(local(flag), .bool, "move flag register")

        case .checkNotMoved(let flag, _):
            try expect(local(flag), .bool, "checkNotMoved flag register")

        case .dropValue(let src, let drop):
            try expect(local(src), drop.type, "dropValue record type")
            let expectedDrop = module.dropRecord(for: local(src))
            if drop.needsDrop != module.typeNeedsDrop(local(src)) {
                throw fail("dropValue needsDrop flag disagrees with module drop table for \(local(src).displayName)")
            }
            if drop.destructor != expectedDrop.destructor || drop.bufferLayout != expectedDrop.bufferLayout {
                throw fail("dropValue destructor/buffer metadata disagrees with module drop table for \(local(src).displayName)")
            }

        case .dropIfLive(let src, let flag, let drop):
            try expect(local(flag), .bool, "dropIfLive flag type")
            try expect(local(src), drop.type, "dropIfLive record type")
            let expectedDrop = module.dropRecord(for: local(src))
            if drop.needsDrop != module.typeNeedsDrop(local(src)) {
                throw fail("dropIfLive needsDrop flag disagrees with module drop table for \(local(src).displayName)")
            }
            if drop.destructor != expectedDrop.destructor || drop.bufferLayout != expectedDrop.bufferLayout {
                throw fail("dropIfLive destructor/buffer metadata disagrees with module drop table for \(local(src).displayName)")
            }

        case .pushRegion(let obj):
            if case .objectType(let oid) = local(obj),
               module.objects.indices.contains(oid),
               !module.objects[oid].isIsolated {
                throw fail("pushRegion requires isolated object, got '\(module.objects[oid].name)'")
            }

        case .pushConditionalDropGuard(_, let flag):
            try expect(local(flag), .bool, "pushConditionalDropGuard flag")

        case .pushDropGuard, .popDropGuard, .popRegion:
            break

        case .callDirect(let dst, let funcID, let args):
            let callee = module.functions[funcID]
            guard args.count == callee.params.count else {
                throw fail("callDirect to '\(callee.name)' passes \(args.count) args, expected \(callee.params.count)")
            }
            for (idx, reg) in args.enumerated() {
                try expect(local(reg), callee.params[idx].irType, "callDirect '\(callee.name)' arg '\(callee.params[idx].name)'")
            }
            try expect(local(dst), callee.returnIRType, "callDirect '\(callee.name)' result")

        case .callIndirect(let dst, let calleeReg, let args):
            guard let sig = callableSignatureForType(local(calleeReg)) else {
                throw fail("callIndirect callee must have function signature, got \(local(calleeReg).displayName)")
            }
            guard args.count == sig.params.count else {
                throw fail("callIndirect passes \(args.count) args, expected \(sig.params.count)")
            }
            for (idx, reg) in args.enumerated() {
                try expect(local(reg), sig.params[idx], "callIndirect arg #\(idx)")
            }
            try expect(local(dst), sig.returnType, "callIndirect result")

        case .lockMonitor(let syncObj), .unlockMonitor(let syncObj):
            guard case .syncObjectType = local(syncObj) else {
                throw fail("monitor operation requires synchronized object register, got \(local(syncObj).displayName)")
            }

        case .createInvocation(let dst, let funcID, let captures, let args):
            let callee = module.functions[funcID]
            guard captures.count == callee.captureCount else {
                throw fail("createInvocation captures \(captures.count) != callee '\(callee.name)' captureCount \(callee.captureCount)")
            }
            for reg in captures {
                guard case .captureCell = local(reg) else {
                    throw fail("createInvocation capture must be captureCell register, got \(local(reg).displayName)")
                }
            }
            guard args.count == callee.params.count else {
                throw fail("createInvocation '\(callee.name)' passes \(args.count) args, expected \(callee.params.count)")
            }
            for (idx, reg) in args.enumerated() {
                try expect(local(reg), callee.params[idx].irType, "createInvocation '\(callee.name)' arg '\(callee.params[idx].name)'")
            }
            let expectedSig = IRFunctionSignature(
                params: [],
                returnType: callee.signature.returnType,
                effects: callee.signature.effects,
                captures: []
            )
            let expected: IRType = .pointer(.single(isMutable: false), .invocation(expectedSig))
            try expect(local(dst), expected, "createInvocation result")

        case .intrinsic(let dst, let op, _, let args):
            if let sig = op.scalarSignature {
                let expectedArgs = sig.params.count
                guard args.count == expectedArgs else {
                    throw fail("intrinsic '\(op.rawValue)' expects \(expectedArgs) args, got \(args.count)")
                }
                for (idx, reg) in args.enumerated() {
                    let expected = try module.layouts.lowerType(sig.params[idx])
                    let actual = local(reg)
                    if case .pointer(.local, let pointee) = actual, typesCompatible(pointee, expected) {
                        continue
                    }
                    try expect(actual, expected, "intrinsic '\(op.rawValue)' arg #\(idx)")
                }
                let expectedRet = try module.layouts.lowerType(sig.returnType)
                try expect(local(dst), expectedRet, "intrinsic '\(op.rawValue)' result")
            } else if op == .trap {
                guard args.count == 1 else { throw fail("intrinsic trap expects 1 arg") }
            } else if op == .debugPrintln {
                guard args.count == 1 else { throw fail("intrinsic debugPrintln expects 1 arg") }
            } else if op == .debugNoOp {
                guard args.isEmpty else { throw fail("intrinsic debugNoOp expects 0 args") }
            }

        case .compileError(let msg):
            try expect(local(msg), .string, "compileError message")

        case .reflect(let dst, let method, let targetType, let args):
            let _ = dst
            let _ = method
            let _ = targetType
            let _ = args

        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            if let methodID {
                let targetType = local(target)
                if case .objectType(let oid) = targetType {
                    let obj = module.objects[oid]
                    guard let entry = obj.methodEntry(id: methodID) else {
                        throw fail("reflectMethod method id \(methodID) not found on object '\(obj.name)'")
                    }
                    guard args.count == entry.params.count else {
                        throw fail("reflectMethod '\(method)' expects \(entry.params.count) args, got \(args.count)")
                    }
                    for (idx, reg) in args.enumerated() {
                        try expect(local(reg), entry.params[idx].irType, "reflectMethod arg #\(idx)")
                    }
                    try expect(local(dst), entry.returnIRType, "reflectMethod result")
                }
            } else if case .reflectDescriptor = local(target) {
                // Comptime reflection descriptor method; result is checked by lowering metadata.
            } else {
                throw fail("reflectMethod without numeric methodID requires a reflect descriptor target, got \(local(target).displayName)")
            }
        }
    }

    private static func callableSignatureForType(_ type: IRType) -> IRFunctionSignature? {
        switch type {
        case .function(let sig), .erasedClosure(let sig), .invocation(let sig):
            return sig
        case .pointer(_, let inner), .ref(let inner), .captureCell(let inner):
            return callableSignatureForType(inner)
        default:
            return nil
        }
    }

    private static func verifyFunctionTypes(_ fn: IRFunction, in module: IRModule) throws {
        let builtVariants: [IRReg: (unionID: IRTypeID, variantIndex: Int)] = [:]
        for block in fn.blocks {
            // Drop variant tracking at block boundaries conservatively; per-block forward tracking.
            var localVariants = builtVariants
            for inst in block.instructions {
                try verifyInstructionTypes(inst, in: fn, blockID: block.id, module: module, constructedVariants: &localVariants)
            }
            if case .returnValue(let reg) = block.terminator, let reg, fn.returnIRType != .void {
                let actual = fn.locals[reg].type
                if !typesCompatible(actual, fn.returnIRType) {
                    throw IRVerificationError.invalidInstructionType(
                        funcID: fn.id,
                        name: fn.name,
                        blockID: block.id,
                        detail: "return value type \(actual.displayName) != function return type \(fn.returnIRType.displayName)"
                    )
                }
            }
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
        case .pushDropGuard, .pushConditionalDropGuard:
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
             .checkNotMoved(let src, _), .dropValue(let src, _), .pushDropGuard(let src),
             .pushRegion(let src),
             .lockMonitor(let src), .unlockMonitor(let src),
             .compileError(let src):
            return ([src], [])

        case .storeCell(let cell, let src, _), .storeRef(let cell, let src, _), .dropIfLive(let src, let cell, _),
             .pushConditionalDropGuard(let src, let cell):
            return ([cell, src], [])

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

        case .callIndirect(let dst, let first, let rest),
             .reflectMethod(let dst, let first, _, _, let rest):
            return ([first] + rest, [dst])

        case .createInvocation(let dst, _, let captures, let args):
            return (captures + args, [dst])
        }
    }
}
