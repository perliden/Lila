// LoweredProgramCacheIdentity.swift
//
// Deterministic content identity for strictly lowered programs. Whole-module IR,
// bytecode, and C artifact caches include this fingerprint so two different
// lowered programs (for example from host-sensitive comptime evaluation) can
// never collide even when they share a source/config cache key.

import Foundation

enum LilaLoweredProgramIdentity {
    /// Covers every lowered-program input consumed by `LilaIRLowerer`.
    static func compute(_ program: LoweredProgram) -> String {
        LilaPerformanceProfiler.shared.measure(.loweredIdentity) {
            var hasher = LilaSHA256Hasher()
            hasher.update("lowered-v6\n")
            hasher.update("main=")
            hasher.update(program.mainName ?? "<none>")
            hasher.update("\nreturn=")
            hasher.update(program.mainReturnType.mangledName)
            hasher.update("\ncallableTargets=")
            let sortedTargets = program.callableStructTargets.sorted { $0.key < $1.key }
            hasher.update(String(sortedTargets.count))
            hasher.update("\n")
            for (name, target) in sortedTargets {
                hasher.update(name)
                hasher.update("->")
                hasher.update(target.funcName)
                hasher.update(target.takesSelf ? ":self:" : ":noself:")
                hasher.update(target.tier.rawValue)
                hasher.update("\n")
            }
            hasher.update("statements=")
            hasher.update(String(program.statements.count))
            hasher.update("\n")
            let planCache = LilaCompilationCache.shared
            let cacheableOrigins = program.declarationOrigins.count == program.statements.count
                && !program.stdlibSnapshotID.isEmpty
                && !program.buildKey.isEmpty
            for (idx, stmt) in program.statements.enumerated() {
                let digest: String
                if cacheableOrigins,
                   let origin = program.declarationOrigins.indices.contains(idx)
                    ? program.declarationOrigins[idx] : nil,
                   origin.isStdlib,
                   origin.name != nil,
                   let key = origin.name.map({
                       LilaIRChunkPlanner.statementPlanCacheKey(
                           name: $0,
                           kind: origin.kind,
                           stdlibSnapshotID: program.stdlibSnapshotID,
                           buildKey: program.buildKey
                       )
                   }),
                   let cached = planCache.lookupIRChunkPlan(key: key) {
                    digest = cached.digest
                } else {
                    digest = LilaLoweredDeclarationFingerprint.hashStatement(
                        stmt,
                        exprTypes: program.exprTypes
                    )
                }
                hasher.update(digest)
                hasher.update("\n")
            }
            let typeIDs = program.exprTypes.types.keys.sorted { $0.rawValue < $1.rawValue }
            hasher.update("types=")
            hasher.update(String(typeIDs.count))
            hasher.update("\n")
            for id in typeIDs {
                hasher.update(String(id.rawValue))
                hasher.update(":")
                hasher.update(program.exprTypes.types[id]?.mangledName ?? "")
                hasher.update("\n")
            }
            let spanIDs = program.exprSpans.spans.keys.sorted { $0.rawValue < $1.rawValue }
            hasher.update("spans=")
            hasher.update(String(spanIDs.count))
            hasher.update("\n")
            for id in spanIDs {
                guard let span = program.exprSpans.spans[id] else { continue }
                hasher.update(String(id.rawValue))
                hasher.update(":")
                hasher.update(span.file ?? "")
                hasher.update(":")
                hasher.update(String(span.utf8Offset))
                hasher.update(":")
                hasher.update(String(span.length))
                hasher.update(":")
                hasher.update(String(span.line))
                hasher.update(":")
                hasher.update(String(span.column))
                hasher.update(":")
                hasher.update(String(span.endLine))
                hasher.update(":")
                hasher.update(String(span.endColumn))
                hasher.update("\n")
            }
            return hasher.finalizeHex()
        }
    }

    /// Materializes the content-derived cache key on a lowered program copy when
    /// a backend cache (IR, bytecode, or C) is about to be used. Check-only and
    /// cache-disabled paths leave `cacheIdentity` nil and never pay this cost.
    @discardableResult
    static func materializeCacheKeys(_ program: inout LoweredProgram) -> String? {
        guard let baseKey = program.cacheKey, !baseKey.isEmpty else { return nil }
        if let identity = program.cacheIdentity {
            return identity
        }
        let identity = compute(program)
        program.cacheIdentity = identity
        program.cacheKey = "\(baseKey)|lowered=\(identity)"
        return identity
    }
}
