// LoweredProgramCacheIdentity.swift
//
// Deterministic content identity for strictly lowered programs. Whole-module IR
// and C artifact caches include this fingerprint so two different lowered
// programs (for example from host-sensitive comptime evaluation) can never
// collide even when they share a source/config cache key.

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
        return LilaStableFingerprint.hash(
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
