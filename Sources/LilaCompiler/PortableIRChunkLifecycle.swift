// PortableIRChunkLifecycle.swift
//
// Lowerer lifecycle hooks for declaration-level IR chunk caching: plan/lookup
// per top-level declaration unit, validate cached chunks after the skeleton
// registration phase, and capture/store symbolic chunks for units that were
// lowered normally.

import Foundation

extension LilaIRLowerer {
    func configureChunkUnits(for program: LoweredProgram) {
        let cache = LilaCompilationCache.shared
        guard cache.isEnabled else {
            chunkingActive = false
            return
        }
        let plans = LilaIRChunkPlanner.mergePlan(program: program)
        guard plans.count == program.statements.count else {
            chunkingActive = false
            return
        }
        let hasChunkable = plans.contains { $0.isChunkable && $0.key != nil }
        guard hasChunkable else {
            chunkingActive = false
            return
        }
        var runtimes: [ChunkUnitRuntime] = []
        runtimes.reserveCapacity(plans.count)
        for plan in plans {
            var runtime = ChunkUnitRuntime(plan: plan)
            if plan.isChunkable, let key = plan.key {
                if let chunk = cache.lookupIRChunk(key: key) {
                    runtime.hitChunk = chunk
                    runtime.hitAttempted = true
                }
            } else if plan.origin?.isStdlib == true,
                      let origin = plan.origin,
                      ["func", "struct", "union", "object", "let", "var"].contains(origin.kind) {
                cache.recordIRChunkSkipped()
            }
            runtimes.append(runtime)
        }
        chunkUnits = runtimes
        chunkUnitIndexByStatementIndex = Dictionary(
            uniqueKeysWithValues: runtimes.enumerated().map { ($0.element.plan.statementIndex, $0.offset) }
        )
        chunkingActive = true
    }

    func prepareChunkUnitsAfterSkeleton() {
        guard chunkingActive else { return }
        let cache = LilaCompilationCache.shared
        let candidates = PortableIRChunkLinker.functionNameCandidates(module)
        for idx in chunkUnits.indices {
            guard let chunk = chunkUnits[idx].hitChunk else { continue }
            do {
                try PortableIRChunkLinker.validate(
                    chunk: chunk,
                    against: module,
                    functionCandidates: candidates
                )
                chunkUnits[idx].hitIsUsable = true
            } catch {
                chunkUnits[idx].hitIsUsable = false
                chunkUnits[idx].hitChunk = nil
                if let key = chunkUnits[idx].plan.key {
                    cache.removeIRChunk(key: key)
                }
                cache.recordIRChunkFallback()
            }
        }
    }

    func storeChunkCacheResults() {
        guard chunkingActive else { return }
        let cache = LilaCompilationCache.shared
        guard cache.isEnabled else { return }
        for runtime in chunkUnits {
            guard runtime.plan.isChunkable,
                  let key = runtime.plan.key,
                  !runtime.hitAttempted else {
                continue
            }
            let unitID = runtime.plan.statementIndex
            do {
                let chunk = try captureChunk(unitID: unitID, plan: runtime.plan, key: key)
                try PortableIRChunkLinker.validate(chunk: chunk, against: module)
                cache.storeIRChunk(key: key, chunk: chunk)
            } catch {
                cache.recordIRChunkSkipped()
            }
        }
    }

    private func captureChunk(
        unitID: Int,
        plan: LilaPlannedIRChunkUnit,
        key: String
    ) throws -> PortableIRChunk {
        let structNames = module.structs.compactMap { layout in
            typeOwnerUnitIDByName[layout.name] == unitID ? layout.name : nil
        }
        let unionNames = module.unions.compactMap { layout in
            typeOwnerUnitIDByName[layout.name] == unitID ? layout.name : nil
        }
        let objectNames = module.objects.compactMap { layout in
            typeOwnerUnitIDByName[layout.name] == unitID ? layout.name : nil
        }
        let globalNames = module.globals.compactMap { global in
            globalOwnerUnitIDByID[global.id] == unitID ? global.name : nil
        }
        var globalInitOrderNames: [String] = []
        globalInitOrderNames.reserveCapacity(globalNames.count)
        for gid in module.globalInitOrder where globalOwnerUnitIDByID[gid] == unitID {
            guard module.globals.indices.contains(gid) else {
                throw PortableIRChunkError.missingGlobal("global#\(gid)")
            }
            globalInitOrderNames.append(module.globals[gid].name)
        }
        var functionNames: [String] = []
        for (idx, fn) in module.functions.enumerated() where funcOwnerUnitIDByID[idx] == unitID {
            functionNames.append(fn.name)
        }
        var bodyGroups: [PortableIRBodyGroup] = []
        for record in bodyGroupRecordsByUnit[unitID] ?? [] {
            var names: [String] = []
            names.reserveCapacity(record.functionIDs.count)
            for fid in record.functionIDs {
                guard module.functions.indices.contains(fid) else {
                    throw PortableIRChunkError.missingFunction("function#\(fid)")
                }
                names.append(module.functions[fid].name)
            }
            if !names.isEmpty {
                bodyGroups.append(PortableIRBodyGroup(kind: record.kind, functionNames: names))
            }
        }
        return try PortableIRChunk.capture(
            key: key,
            declarationName: plan.name ?? "",
            declarationKind: plan.kind,
            module: module,
            structNames: structNames,
            unionNames: unionNames,
            objectNames: objectNames,
            globalNames: globalNames,
            globalInitOrderNames: globalInitOrderNames,
            functionNames: functionNames,
            bodyGroups: bodyGroups
        )
    }
}
