// PortableIRChunkBridge.swift
//
// Integration helpers between declaration-level chunks and the incremental
// lowering pipeline: validation against an already-registered skeleton,
// body-group attachment for pending functions, and global initializer group
// linking. All mutations are planned and validated before touching the module.

import Foundation

extension PortableIRChunkLinker {
    static func validate(
        chunk: PortableIRChunk,
        against module: IRModule,
        functionCandidates: [String: [IRFuncID]]? = nil
    ) throws {
        let chunkMap = try chunk.functionMap()
        let candidates = functionCandidates ?? functionNameCandidates(module)

        switch chunk.declarationKind {
        case "func":
            guard let fn = chunkMap[chunk.declarationName], fn.origin == .registration else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "function declaration '\(chunk.declarationName)' is missing from chunk body"
                )
            }
        case "struct":
            guard chunk.structs.contains(where: { $0.name == chunk.declarationName }) else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "struct declaration '\(chunk.declarationName)' is missing from chunk"
                )
            }
        case "union":
            guard chunk.unions.contains(where: { $0.name == chunk.declarationName }) else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "union declaration '\(chunk.declarationName)' is missing from chunk"
                )
            }
        case "object":
            guard chunk.objects.contains(where: { $0.name == chunk.declarationName }) else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "object declaration '\(chunk.declarationName)' is missing from chunk"
                )
            }
        case "let", "var":
            guard chunk.globals.contains(where: { $0.name == chunk.declarationName }) else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "global declaration '\(chunk.declarationName)' is missing from chunk"
                )
            }
        default:
            break
        }

        for fn in chunk.functions where fn.origin == .registration {
            guard let ids = candidates[fn.name], let id = ids.first else {
                throw PortableIRChunkError.missingFunction(fn.name)
            }
            guard ids.count == 1 else {
                throw PortableIRChunkError.ambiguousSymbol(fn.name)
            }
            guard let target = module.functions.indices.contains(id) ? module.functions[id] : nil else {
                throw PortableIRChunkError.missingFunction(fn.name)
            }
            guard target.name == fn.name,
                  target.params.count == fn.params.count,
                  target.returnType == fn.returnType,
                  target.effects == fn.effects,
                  target.captureCount == fn.captureCount else {
                throw PortableIRChunkError.incompatibleSkeleton(
                    "function '\(fn.name)' does not match registered skeleton"
                )
            }
        }

        for st in chunk.structs {
            guard let id = module.structIDByName[st.name], module.structs.indices.contains(id) else {
                throw PortableIRChunkError.missingType(st.name)
            }
            let target = module.structs[id]
            guard target.fields.count == st.fields.count,
                  target.isTuple == st.isTuple else {
                throw PortableIRChunkError.incompatibleSkeleton("struct '\(st.name)' shape mismatch")
            }
        }
        for un in chunk.unions {
            guard let id = module.unionIDByName[un.name], module.unions.indices.contains(id) else {
                throw PortableIRChunkError.missingType(un.name)
            }
            let target = module.unions[id]
            guard target.variants.count == un.variants.count,
                  target.methods.count == un.methods.count else {
                throw PortableIRChunkError.incompatibleSkeleton("union '\(un.name)' shape mismatch")
            }
        }
        for obj in chunk.objects {
            guard let id = module.objectIDByName[obj.name], module.objects.indices.contains(id) else {
                throw PortableIRChunkError.missingType(obj.name)
            }
            let target = module.objects[id]
            guard target.fields.count == obj.fields.count,
                  target.methods.count == obj.methods.count else {
                throw PortableIRChunkError.incompatibleSkeleton("object '\(obj.name)' shape mismatch")
            }
        }
        for global in chunk.globals {
            guard module.globalIDByName[global.name] != nil else {
                throw PortableIRChunkError.missingGlobal(global.name)
            }
        }
        for group in chunk.bodyGroups {
            for name in group.functionNames where chunkMap[name] == nil {
                throw PortableIRChunkError.missingFunction(name)
            }
        }
    }

    /// Fills an already-registered skeleton function's body from `chunk`,
    /// appending any nested helper functions recorded for `groupKind` in the
    /// same stable order as fresh lowering. Returns newly appended function IDs.
    @discardableResult
    static func linkFunctionBody(
        named functionName: String,
        groupKind: PortableIRBodyGroupKind?,
        chunk: PortableIRChunk,
        into module: inout IRModule,
        functionCandidates: [String: [IRFuncID]]? = nil
    ) throws -> [IRFuncID] {
        let chunkMap = try chunk.functionMap()
        guard let chunkFn = chunkMap[functionName], chunkFn.hasBody else {
            throw PortableIRChunkError.missingBody(functionName)
        }
        let candidates = functionCandidates ?? functionNameCandidates(module)
        guard let targetIDs = candidates[functionName], let targetID = targetIDs.first else {
            throw PortableIRChunkError.missingFunction(functionName)
        }
        guard targetIDs.count == 1 else {
            throw PortableIRChunkError.ambiguousSymbol(functionName)
        }

        let helperNames: [String]
        if let groupKind, let group = chunk.bodyGroup(groupKind) {
            helperNames = group.functionNames
        } else {
            helperNames = []
        }
        for name in helperNames {
            guard let fn = chunkMap[name] else {
                throw PortableIRChunkError.missingFunction(name)
            }
            guard fn.origin == .nestedHelper else {
                throw PortableIRChunkError.invalidState("helper '\(name)' is not a nested helper")
            }
            if candidates[name] != nil {
                throw PortableIRChunkError.duplicateSymbol(name)
            }
        }

        // Build planned ID map and resolve every function body before mutation.
        var plannedMap: [String: IRFuncID] = [:]
        plannedMap.reserveCapacity(candidates.count + helperNames.count)
        var duplicateName: String? = nil
        for (name, ids) in candidates {
            if ids.count == 1, let id = ids.first {
                plannedMap[name] = id
            } else if duplicateName == nil || name < duplicateName! {
                duplicateName = name
            }
        }
        if let duplicateName {
            throw PortableIRChunkError.duplicateSymbol("function '\(duplicateName)' in target module")
        }
        var nextID = module.functions.count
        var helperIDs: [IRFuncID] = []
        for name in helperNames {
            plannedMap[name] = nextID
            helperIDs.append(nextID)
            nextID += 1
        }

        let ctx = PortableIRResolutionContext(module: module, functionIDs: plannedMap)
        let existingStub = module.functions[targetID]
        let targetBody = try ctx.resolveBody(chunkFn, stub: existingStub)

        var resolvedHelpers: [IRFunction] = []
        var resolvedHelperSpans: [(IRFuncID, IRFunctionSourceSpans?)] = []
        for (idx, name) in helperNames.enumerated() {
            guard let fn = chunkMap[name] else {
                throw PortableIRChunkError.missingFunction(name)
            }
            let id = helperIDs[idx]
            let stub = try ctx.resolveStub(fn, id: id)
            let body = try ctx.resolveBody(fn, stub: stub)
            resolvedHelpers.append(body)
            resolvedHelperSpans.append((id, fn.sourceSpans))
        }

        // Mutate only after all symbolic references resolved cleanly.
        module.functions[targetID] = targetBody
        if let spans = chunkFn.sourceSpans {
            module.functionSourceSpans[targetID] = spans
        } else {
            module.functionSourceSpans.removeValue(forKey: targetID)
        }
        for (idx, helper) in resolvedHelpers.enumerated() {
            module.functions.append(helper)
            let id = helperIDs[idx]
            if let spans = resolvedHelperSpans[idx].1 {
                module.functionSourceSpans[id] = spans
            }
        }
        return helperIDs
    }

    /// Links a top-level global initializer group from `chunk`, allocating the
    /// initializer stub (and any nested helpers) at the same point in
    /// `module.functions` as fresh lowering. Returns all newly appended IDs with
    /// the initializer stub first.
    @discardableResult
    static func linkGlobalInit(
        globalName: String,
        chunk: PortableIRChunk,
        globalID: IRGlobalID,
        into module: inout IRModule,
        functionCandidates: [String: [IRFuncID]]? = nil
    ) throws -> [IRFuncID] {
        let chunkMap = try chunk.functionMap()
        guard let group = chunk.bodyGroup(.globalInit(globalName)),
              !group.functionNames.isEmpty else {
            throw PortableIRChunkError.missingBodyGroup("globalInit(\(globalName))")
        }
        let expectedInitName = "__global_init_\(globalName)"
        guard group.functionNames[0] == expectedInitName else {
            throw PortableIRChunkError.incompatibleSkeleton(
                "global init function '\(group.functionNames[0])' does not match '\(expectedInitName)'"
            )
        }
        guard let initFn = chunkMap[expectedInitName], initFn.origin == .globalInit else {
            throw PortableIRChunkError.missingFunction(expectedInitName)
        }
        let existing = functionCandidates ?? functionNameCandidates(module)
        for name in group.functionNames {
            guard let fn = chunkMap[name] else {
                throw PortableIRChunkError.missingFunction(name)
            }
            guard fn.origin == .globalInit || fn.origin == .nestedHelper else {
                throw PortableIRChunkError.invalidState("global init helper '\(name)' has invalid origin")
            }
            if existing[name] != nil {
                throw PortableIRChunkError.duplicateSymbol(name)
            }
        }

        var plannedMap: [String: IRFuncID] = [:]
        plannedMap.reserveCapacity(existing.count + group.functionNames.count)
        var duplicateName: String? = nil
        for (name, ids) in existing {
            if ids.count == 1, let id = ids.first {
                plannedMap[name] = id
            } else if duplicateName == nil || name < duplicateName! {
                duplicateName = name
            }
        }
        if let duplicateName {
            throw PortableIRChunkError.duplicateSymbol("function '\(duplicateName)' in target module")
        }
        var nextID = module.functions.count
        var ids: [IRFuncID] = []
        for name in group.functionNames {
            plannedMap[name] = nextID
            ids.append(nextID)
            nextID += 1
        }
        let ctx = PortableIRResolutionContext(module: module, functionIDs: plannedMap)
        var resolved: [IRFunction] = []
        var resolvedSpans: [(IRFuncID, IRFunctionSourceSpans?)] = []
        for (idx, name) in group.functionNames.enumerated() {
            guard let fn = chunkMap[name] else {
                throw PortableIRChunkError.missingFunction(name)
            }
            let id = ids[idx]
            let stub = try ctx.resolveStub(fn, id: id)
            let body = fn.hasBody ? try ctx.resolveBody(fn, stub: stub) : stub
            resolved.append(body)
            resolvedSpans.append((id, fn.sourceSpans))
        }

        for (idx, fn) in resolved.enumerated() {
            module.functions.append(fn)
            let id = ids[idx]
            if let spans = resolvedSpans[idx].1 {
                module.functionSourceSpans[id] = spans
            }
        }
        module.globals[globalID].initFunc = ids[0]
        if let globalRecord = chunk.globals.first(where: { $0.name == globalName }),
           let groupName = globalRecord.initGroupGlobalName,
           let groupGID = module.globalIDByName[groupName] {
            module.globals[globalID].initGroupID = groupGID
        } else {
            module.globals[globalID].initGroupID = nil
        }
        return ids
    }
}
