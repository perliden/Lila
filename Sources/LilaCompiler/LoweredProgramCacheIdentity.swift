// LoweredProgramCacheIdentity.swift
//
// Deterministic content identity for strictly lowered programs. Whole-module IR,
// bytecode, and C artifact caches include this fingerprint so two different
// lowered programs (for example from host-sensitive comptime evaluation) can
// never collide even when they share a source/config cache key.

import Foundation

private struct LoweredProgramIdentityPayload {
    let statements: [LoweredStmt]
    let exprTypes: CheckedExprTypeTable
    let exprSpans: CheckedExprSpanTable
    let mainName: String?
    let mainReturnType: LilaType
}

enum LilaLoweredProgramIdentity {
    /// Covers every lowered-program input consumed by `LilaIRLowerer`.
    static func compute(_ program: LoweredProgram) -> String {
        LilaPerformanceProfiler.shared.measure(.loweredIdentity) {
            LilaStableFingerprint.hash(
                LoweredProgramIdentityPayload(
                    statements: program.statements,
                    exprTypes: program.exprTypes,
                    exprSpans: program.exprSpans,
                    mainName: program.mainName,
                    mainReturnType: program.mainReturnType
                )
            )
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
