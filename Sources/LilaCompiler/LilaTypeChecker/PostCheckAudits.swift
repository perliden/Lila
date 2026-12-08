// PostCheckAudits.swift
//
// Post-check structural audits separated from type-checking traversal:
// - `DefiniteReturnAudit`: definite return & divergence checking on checked AST
// - `PostCheckAudits`: strictness finalization, public signature visibility, and deadlock verification

import Foundation

extension LilaTypeChecker {
    enum DefiniteReturnAudit {
        static func definitelyReturns(_ stmts: [LilaStmt]) -> Bool {
            stmts.contains { stmtDefinitelyReturns($0) }
        }

        static func stmtDefinitelyReturns(_ stmt: LilaStmt) -> Bool {
            switch stmt {
            case .returnStmt:
                return true
            case .ifElse(_, let thenBranch, let elseBranch):
                guard let elseBranch else { return false }
                return definitelyReturns(thenBranch) && definitelyReturns(elseBranch)
            case .matchStmt(_, let arms):
                return !arms.isEmpty && arms.allSatisfy { definitelyReturns($0.body) }
            case .whileLoop(let cond, let body):
                return cond == .boolean(true) && !containsTopLevelLoopBreak(body)
            case .comptimeBlock(let body):
                return definitelyReturns(body)
            case .stmtWithWhere(let inner, _):
                return stmtDefinitelyReturns(inner)
            case .expr(let expr):
                return exprDefinitelyDiverges(expr)
            default:
                return false
            }
        }

        static func exprDefinitelyDiverges(_ expr: LilaExpr) -> Bool {
            switch expr {
            case .compileError:
                return true
            case .intrinsicCall(let name, _, _) where name == "__trap":
                return true
            case .call(let name, _) where name == LilaStdlibNames.assertPanic:
                return true
            case .matchExpr(_, let arms):
                return !arms.isEmpty && arms.allSatisfy { arm in
                    definitelyReturns(arm.statements) || (arm.valueExpr.map { exprDefinitelyDiverges($0) } ?? false)
                }
            default:
                return false
            }
        }

        static func containsTopLevelLoopBreak(_ stmts: [LilaStmt]) -> Bool {
            for stmt in stmts {
                switch stmt {
                case .breakStmt:
                    return true
                case .ifElse(_, let thenB, let elseB):
                    if containsTopLevelLoopBreak(thenB) { return true }
                    if let elseB, containsTopLevelLoopBreak(elseB) { return true }
                case .matchStmt(_, let arms):
                    if arms.contains(where: { containsTopLevelLoopBreak($0.body) }) { return true }
                case .comptimeBlock(let body):
                    if containsTopLevelLoopBreak(body) { return true }
                case .stmtWithWhere(let inner, _):
                    if containsTopLevelLoopBreak([inner]) { return true }
                default:
                    // Do not descend into nested loops or nested declarations.
                    break
                }
            }
            return false
        }

        static func enforceDefiniteReturn(
            body: [LilaStmt],
            returnType: LilaType,
            callableName: String
        ) throws {
            guard returnType != .void else { return }
            if !definitelyReturns(body) {
                throw LilaCompileError.missingReturn(
                    function: callableName,
                    expectedReturnType: returnType.descriptionName
                )
            }
        }
    }

    enum PostCheckAudits {
        static func runProgramAudits(
            tree: LilaModuleTree,
            env: LilaTypeEnv,
            canonicalAliasTargets: [String: String],
            strictness: inout LilaStrictnessTracker
        ) throws {
            strictness.finalizeScopes(atOrAbove: 0, suppress: false)
            try verifyPublicSignatures(
                tree: tree,
                env: env,
                canonicalAliasTargets: canonicalAliasTargets
            )
            try verifySynchronizedDeadlockFreedom(env: env)
            if let strictErr = strictness.errors.first {
                throw strictErr
            }
        }

        static func runInteractiveAudits(
            tree: LilaModuleTree,
            env: LilaTypeEnv,
            canonicalAliasTargets: [String: String],
            strictness: LilaStrictnessTracker,
            checkDeadlocksAndStrictness: Bool
        ) throws {
            try verifyPublicSignatures(
                tree: tree,
                env: env,
                canonicalAliasTargets: canonicalAliasTargets
            )
            if checkDeadlocksAndStrictness {
                try verifySynchronizedDeadlockFreedom(env: env)
                if let strictErr = strictness.errors.first {
                    throw strictErr
                }
            }
        }
    }
}
