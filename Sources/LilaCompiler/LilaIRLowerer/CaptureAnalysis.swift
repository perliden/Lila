// CaptureAnalysis.swift
//
// Option 4A closure capture analysis (`CaptureKey`, `CaptureDescriptor`,
// `CaptureAnalyzer`) determining free variables captured by nested functions.

import Foundation

// MARK: - Capture Analysis (Option 4A)

struct CaptureKey: Hashable {
    let scopeDepth: Int
    let name: String
}

struct CaptureDescriptor {
    let key: CaptureKey
    let irType: IRType
    let lilaType: LilaType
    let isMutable: Bool
}

enum CaptureAnalyzer {
    /// Analyzes `stmts` (at `baseScopeDepth`) and returns:
    /// 1. `capturedInBody`: variables declared in outer scopes (or this function's params/locals) that are captured by nested functions.
    /// 2. `nestedCaptures`: for each nested `funcDecl` (keyed by AST statement path or name+index? Wait: use identity? No, structs are value types! Key by pre-order visit index!).
    static func analyze(
        params: [LilaParam],
        body: [LilaStmt]
    ) -> (capturedKeys: Set<CaptureKey>, capturesByNestedFuncIndex: [Int: [CaptureDescriptor]]) {
        var capturedKeys = Set<CaptureKey>()
        var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
        var nextNestedIndex = 0

        var scopeStack: [[String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]] = [[:]]
        var initialScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
        let paramDepth = scopeStack.count
        for p in params {
            initialScope[p.name] = (paramDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
        }
        scopeStack.append(initialScope)

        @discardableResult
        func walkStmts(
            _ stmts: [LilaStmt],
            scopes: inout [[String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]],
            enclosingFuncDepth: Int,
            selfFuncName: String? = nil
        ) -> Set<CaptureKey> {
            var freeVars = Set<CaptureKey>()

            func lookupVar(_ name: String) -> (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)? {
                for s in scopes.reversed() {
                    if let entry = s[name] { return entry }
                }
                return nil
            }

            func recordIdent(_ name: String) {
                if name == selfFuncName { return }
                if let entry = lookupVar(name), entry.depth < enclosingFuncDepth {
                    let k = CaptureKey(scopeDepth: entry.depth, name: name)
                    freeVars.insert(k)
                    capturedKeys.insert(k)
                }
            }

            func collectPatternNames(_ pat: LilaPattern, depth: Int, into scope: inout [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)]) {
                switch pat {
                case .binding(let n), .identifier(let n):
                    scope[n] = (depth, .void, .any, false)
                case .variant(_, _, let subs):
                    for sub in subs { collectPatternNames(sub, depth: depth, into: &scope) }
                case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                    break
                }
            }

            func walkExpr(_ expr: LilaExpr) {
                switch expr {
                case .variable(let name):
                    recordIdent(name)
                case .take(let inner), .mutBorrow(let inner):
                    walkExpr(inner)
                case .numericConvert(_, let inner), .unary(_, let inner),
                     .allocPointer(_, let inner), .convertPointer(_, let inner),
                     .comptimeExpr(let inner), .compileError(let inner),
                     .invocation(let inner), .tryExpr(let inner, _),
                     .optionalTake(let inner, _):
                    walkExpr(inner)
                case .binary(_, let lhs, let rhs), .subscriptAccess(let lhs, let rhs), .rangeExpr(let lhs, let rhs, _):
                    walkExpr(lhs)
                    walkExpr(rhs)
                case .rangeSlice(let target, let start, let end, _):
                    walkExpr(target)
                    if let start { walkExpr(start) }
                    if let end { walkExpr(end) }
                case .call(let name, let args):
                    recordIdent(name)
                    for arg in args { walkExpr(arg.expr) }
                case .genericCall(_, _, let args):
                    for arg in args { walkExpr(arg.expr) }
                case .callValue(let callee, let args):
                    walkExpr(callee)
                    for arg in args { walkExpr(arg.expr) }
                case .memberAccess(let target, _):
                    walkExpr(target)
                case .methodCall(let target, _, let args):
                    walkExpr(target)
                    for arg in args { walkExpr(arg.expr) }
                case .constructUnion(_, _, let args):
                    for arg in args { walkExpr(arg.expr) }
                case .qualifiedVariant(_, _, _, let args):
                    if let args { for arg in args { walkExpr(arg.expr) } }
                case .arrayLiteral(let es), .unopenedArrayLiteral(let es),
                     .constructBuffer(let es, _), .intrinsicCall(_, _, let es),
                     .reflectCall(_, _, let es), .createInvocation(_, let es, _):
                    for e in es { walkExpr(e) }
                case .constructObjectDirect(_, let fields):
                    for f in fields { walkExpr(f.expr) }
                case .loweredClosure(_, _, let captures, _, _, _):
                    for cap in captures { walkExpr(cap.initExpr) }
                case .matchExpr(let subject, let arms):
                    walkExpr(subject)
                    for arm in arms {
                        let depth = scopes.count
                        var armScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                        collectPatternNames(arm.pattern, depth: depth, into: &armScope)
                        scopes.append(armScope)
                        if let g = arm.guardExpr { walkExpr(g) }
                        freeVars.formUnion(walkStmts(arm.statements, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        if let v = arm.valueExpr { walkExpr(v) }
                        scopes.removeLast()
                    }
                default:
                    break
                }
            }

            for stmt in stmts {
                switch stmt {
                case .letDecl(_, let name, let type, let value):
                    walkExpr(value)
                    let depth = scopes.count - 1
                    scopes[depth][name] = (depth, type ?? .void, .any, false)
                case .varDecl(let name, let type, let value):
                    walkExpr(value)
                    let depth = scopes.count - 1
                    scopes[depth][name] = (depth, type ?? .void, .any, true)
                case .assignment(let name, let value):
                    recordIdent(name)
                    walkExpr(value)
                case .memberAssignment(let target, _, let value):
                    walkExpr(target)
                    walkExpr(value)
                case .expr(let e):
                    walkExpr(e)
                case .returnStmt(let e):
                    if let e { walkExpr(e) }
                case .ifElse(let cond, let thenB, let elseB):
                    walkExpr(cond)
                    scopes.append([:])
                    freeVars.formUnion(walkStmts(thenB, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                    if let elseB {
                        scopes.append([:])
                        freeVars.formUnion(walkStmts(elseB, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        scopes.removeLast()
                    }
                case .whileLoop(let cond, let body):
                    walkExpr(cond)
                    scopes.append([:])
                    freeVars.formUnion(walkStmts(body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                case .forLoop(let varName, let start, let end, let body),
                     .forRangeLoop(let varName, let start, let end, _, let body):
                    walkExpr(start)
                    walkExpr(end)
                    let depth = scopes.count
                    scopes.append([varName: (depth, .int64, .any, false)])
                    freeVars.formUnion(walkStmts(body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                case .matchStmt(let subject, let arms):
                    walkExpr(subject)
                    for arm in arms {
                        let depth = scopes.count
                        var armScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                        collectPatternNames(arm.pattern, depth: depth, into: &armScope)
                        scopes.append(armScope)
                        if let g = arm.guardExpr { walkExpr(g) }
                        freeVars.formUnion(walkStmts(arm.body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                        scopes.removeLast()
                    }
                case .block(let body), .comptimeBlock(let body):
                    scopes.append([:])
                    freeVars.formUnion(walkStmts(body, scopes: &scopes, enclosingFuncDepth: enclosingFuncDepth))
                    scopes.removeLast()
                case .funcDecl(_, _, _, let fnName, _, let fnParams, let fnRet, let fnBody, _):
                    let myIdx = nextNestedIndex
                    nextNestedIndex += 1
                    let fnDepth = scopes.count
                    var pScope: [String: (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)] = [:]
                    for p in fnParams {
                        pScope[p.name] = (fnDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
                    }
                    scopes.append(pScope)
                    let innerFree = walkStmts(fnBody, scopes: &scopes, enclosingFuncDepth: fnDepth, selfFuncName: fnName)
                    scopes.removeLast()
                    let sortedFree = innerFree.sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
                    capturesByNestedFuncIndex[myIdx] = sortedFree.compactMap { key in
                        guard let info = lookupVar(key.name) else { return nil }
                        return CaptureDescriptor(key: key, irType: info.irType, lilaType: info.type, isMutable: info.isMutable)
                    }
                    for k in innerFree where k.scopeDepth < enclosingFuncDepth {
                        freeVars.insert(k)
                        capturedKeys.insert(k)
                    }
                    let outerDepth = scopes.count - 1
                    scopes[outerDepth][fnName] = (outerDepth, .function(params: fnParams.map(\.type), returnType: fnRet), .function, false)
                default:
                    break
                }
            }
            return freeVars
        }

        _ = walkStmts(body, scopes: &scopeStack, enclosingFuncDepth: paramDepth)
        return (capturedKeys, capturesByNestedFuncIndex)
    }
}

