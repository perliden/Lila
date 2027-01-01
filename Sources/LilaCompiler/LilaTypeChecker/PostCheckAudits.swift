// PostCheckAudits.swift
//
// Post-check structural audits separated from type-checking traversal:
// - `DefiniteReturnAudit`: definite return & divergence checking on checked AST
// - `PostCheckAudits`: strictness finalization, public signature visibility, and deadlock verification

import Foundation

extension LilaTypeChecker {
    enum ControlFlowExitMode {
        /// Function-level return/divergence: `break`/`continue` do not count and
        /// `while true` without break diverges.
        case functionReturn
        /// Local branch exit: `break`/`continue` also always exit the branch.
        case branchExit
    }

    static func statementsAlwaysExit(_ stmts: [LilaStmt], mode: ControlFlowExitMode) -> Bool {
        stmts.contains { stmtAlwaysExits($0, mode: mode) }
    }

    static func stmtAlwaysExits(_ stmt: LilaStmt, mode: ControlFlowExitMode) -> Bool {
        switch stmt {
        case .returnStmt:
            return true
        case .breakStmt, .continueStmt:
            return mode == .branchExit
        case .ifElse(_, let thenBranch, let elseBranch, _):
            guard let elseBranch else { return false }
            return statementsAlwaysExit(thenBranch, mode: mode)
                && statementsAlwaysExit(elseBranch, mode: mode)
        case .matchStmt(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { statementsAlwaysExit($0.body, mode: mode) }
        case .whileLoop(let cond, let body):
            guard mode == .functionReturn else { return false }
            return cond == .boolean(true) && !DefiniteReturnAudit.containsTopLevelLoopBreak(body)
        case .block(let body), .comptimeBlock(let body):
            return statementsAlwaysExit(body, mode: mode)
        case .stmtWithWhere(let inner, _):
            return stmtAlwaysExits(inner, mode: mode)
        case .allowWarnings(let payload):
            return stmtAlwaysExits(payload.stmt, mode: mode)
        case .expr(let expr):
            return exprAlwaysDiverges(expr)
        case .strictnessDirective, .documented, .moduleHeader, .moduleDecl,
             .openDecl, .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
             .subscriptAssignment, .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
             .funcDecl, .structDecl, .unionDecl, .objectDecl, .newtypeDecl,
             .aliasDecl, .aliasTypeDecl, .genericAliasDecl,
             .typespecDecl, .closureDecl, .comptimeIf, .comptimeMatch:
            return false
        }
    }

    static func exprAlwaysDiverges(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .compileError:
            return true
        case .intrinsicCall(let name, _, _) where name == "__trap" || name == "__parallelRethrow":
            return true
        case .call(let name, _) where name == LilaStdlibNames.assertPanic:
            return true
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .variable, .selfRef,
             .unary, .binary, .call, .genericCall, .memberAccess,
             .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference, .qualifiedVariant,
             .variantCandidates, .constructUnion, .arrayLiteral,
             .unopenedArrayLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer,
             .constructObjectDirect, .comptimeExpr, .reflectCall,
             .take, .mutBorrow, .allocPointer, .convertPointer,
             .invocation, .createInvocation, .tryExpr, .closureExpr,
             .loweredClosure, .optionalTake, .tupleLiteral, .interpolatedString:
            return false
        }
    }

    enum DefiniteReturnAudit {
        static func definitelyReturns(_ stmts: [LilaStmt]) -> Bool {
            statementsAlwaysExit(stmts, mode: .functionReturn)
        }

        static func stmtDefinitelyReturns(_ stmt: LilaStmt) -> Bool {
            stmtAlwaysExits(stmt, mode: .functionReturn)
        }

        static func exprDefinitelyDiverges(_ expr: LilaExpr) -> Bool {
            exprAlwaysDiverges(expr)
        }

        static func containsTopLevelLoopBreak(_ stmts: [LilaStmt]) -> Bool {
            stmts.contains { stmtContainsTopLevelLoopBreak($0) }
        }

        private static func stmtContainsTopLevelLoopBreak(_ stmt: LilaStmt) -> Bool {
            switch stmt {
            case .breakStmt:
                return true
            case .ifElse(_, let thenB, let elseB, _):
                if containsTopLevelLoopBreak(thenB) { return true }
                if let elseB, containsTopLevelLoopBreak(elseB) { return true }
                return false
            case .matchStmt(_, let arms):
                return arms.contains { containsTopLevelLoopBreak($0.body) }
            case .block(let body), .comptimeBlock(let body):
                return containsTopLevelLoopBreak(body)
            case .stmtWithWhere(let inner, _):
                return stmtContainsTopLevelLoopBreak(inner)
            case .allowWarnings(let payload):
                return stmtContainsTopLevelLoopBreak(payload.stmt)
            case .strictnessDirective, .documented, .moduleHeader, .moduleDecl,
                 .openDecl, .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .continueStmt, .funcDecl, .returnStmt,
                 .structDecl, .unionDecl, .objectDecl, .newtypeDecl,
                 .aliasDecl, .aliasTypeDecl, .genericAliasDecl,
                 .typespecDecl, .closureDecl, .comptimeIf, .comptimeMatch, .expr:
                // Do not descend into nested loops, declarations, or closures.
                return false
            }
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
            strictness: inout LilaStrictnessTracker,
            program: ProgramCheckState? = nil
        ) throws {
            strictness.finalizeScopes(atOrAbove: 0, suppress: false)
            if let program {
                LilaTypeChecker.finalizeTemplateStrictnessAggregates(program: program, strictness: &strictness)
                if let tracker = program.deferredOpenTracker {
                    for entry in tracker.entries where !entry.isUsed {
                        switch entry.strictness {
                        case .easy:
                            break
                        case .moderate:
                            if !entry.allowedWarnings.contains(.unusedOpen) {
                                strictness.recordWarning(LilaCompileWarning(message: "[unusedOpen] unused '\(entry.description)'"))
                            }
                        case .laborious:
                            throw LilaCompileError.strictnessUnusedOpen(description: entry.description)
                        }
                    }
                }
            }
            try verifyPublicSignatures(
                tree: tree,
                env: env,
                canonicalAliasTargets: canonicalAliasTargets
            )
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
                if let strictErr = strictness.errors.first {
                    throw strictErr
                }
            }
        }
    }
}
