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
    private typealias VarEntry = (depth: Int, type: LilaType, irType: IRType, isMutable: Bool)

    private struct CaptureVisitor: LilaASTVisitor {
        var capturedKeys = Set<CaptureKey>()
        var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
        var nextNestedIndex = 0
        var scopes: [[String: VarEntry]]
        var freeVars = Set<CaptureKey>()
        var enclosingFuncDepth: Int
        var selfFuncName: String? = nil

        init(params: [LilaParam]) {
            var initialScope: [String: VarEntry] = [:]
            let paramDepth = 1
            for p in params {
                initialScope[p.name] = (paramDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
            }
            self.scopes = [[:], initialScope]
            self.enclosingFuncDepth = paramDepth
        }

        private func lookupVar(_ name: String) -> VarEntry? {
            for s in scopes.reversed() {
                if let entry = s[name] { return entry }
            }
            return nil
        }

        private mutating func recordIdent(_ name: String) {
            if name == selfFuncName { return }
            if let entry = lookupVar(name), entry.depth < enclosingFuncDepth {
                let k = CaptureKey(scopeDepth: entry.depth, name: name)
                freeVars.insert(k)
                capturedKeys.insert(k)
            }
        }

        private func collectPatternNames(_ pat: LilaPattern, depth: Int, into scope: inout [String: VarEntry]) {
            switch pat {
            case .binding(let n), .identifier(let n):
                scope[n] = (depth, .void, .any, false)
            case .variant(_, _, let subs):
                for sub in subs { collectPatternNames(sub, depth: depth, into: &scope) }
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            }
        }

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            switch expr {
            case .variable(let name):
                recordIdent(name)
                return false
            case .call(let name, _):
                recordIdent(name)
                return true
            case .loweredClosure(_, _, let captures, _, _, _):
                for cap in captures {
                    try walk(cap.initExpr)
                }
                return false
            case .matchExpr(let subject, let arms):
                try walk(subject)
                for arm in arms {
                    let depth = scopes.count
                    var armScope: [String: VarEntry] = [:]
                    collectPatternNames(arm.pattern, depth: depth, into: &armScope)
                    scopes.append(armScope)
                    if let g = arm.guardExpr { try walk(g) }
                    try walk(arm.statements)
                    if let v = arm.valueExpr { try walk(v) }
                    scopes.removeLast()
                }
                return false
            default:
                return true
            }
        }

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, let name, let type, let value):
                try walk(value)
                let depth = scopes.count - 1
                scopes[depth][name] = (depth, type ?? .void, .any, false)
                return false
            case .varDecl(let name, let type, let value):
                try walk(value)
                let depth = scopes.count - 1
                scopes[depth][name] = (depth, type ?? .void, .any, true)
                return false
            case .assignment(let name, let value):
                recordIdent(name)
                try walk(value)
                return false
            case .ifElse(let cond, let thenB, let elseB):
                try walk(cond)
                scopes.append([:])
                try walk(thenB)
                scopes.removeLast()
                if let elseB {
                    scopes.append([:])
                    try walk(elseB)
                    scopes.removeLast()
                }
                return false
            case .whileLoop(let cond, let body):
                try walk(cond)
                scopes.append([:])
                try walk(body)
                scopes.removeLast()
                return false
            case .forLoop(let varName, let start, let end, let body),
                 .forRangeLoop(let varName, let start, let end, _, let body):
                try walk(start)
                try walk(end)
                let depth = scopes.count
                scopes.append([varName: (depth, .int64, .any, false)])
                try walk(body)
                scopes.removeLast()
                return false
            case .matchStmt(let subject, let arms):
                try walk(subject)
                for arm in arms {
                    let depth = scopes.count
                    var armScope: [String: VarEntry] = [:]
                    collectPatternNames(arm.pattern, depth: depth, into: &armScope)
                    scopes.append(armScope)
                    if let g = arm.guardExpr { try walk(g) }
                    try walk(arm.body)
                    scopes.removeLast()
                }
                return false
            case .block(let body), .comptimeBlock(let body):
                scopes.append([:])
                try walk(body)
                scopes.removeLast()
                return false
            case .funcDecl(_, _, _, let fnName, _, let fnParams, let fnRet, let fnBody, _):
                let myIdx = nextNestedIndex
                nextNestedIndex += 1
                let fnDepth = scopes.count
                var pScope: [String: VarEntry] = [:]
                for p in fnParams {
                    pScope[p.name] = (fnDepth, p.type, .any, !(p.type.pointerKind?.isLocal ?? false))
                }
                let savedFreeVars = freeVars
                let savedEnclosingDepth = enclosingFuncDepth
                let savedSelfFuncName = selfFuncName
                freeVars = []
                enclosingFuncDepth = fnDepth
                selfFuncName = fnName

                scopes.append(pScope)
                try walk(fnBody)
                scopes.removeLast()

                let innerFree = freeVars
                freeVars = savedFreeVars
                enclosingFuncDepth = savedEnclosingDepth
                selfFuncName = savedSelfFuncName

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
                return false
            case .structDecl, .unionDecl, .objectDecl, .closureDecl, .moduleDecl:
                return false
            default:
                return true
            }
        }
    }

    /// Analyzes `stmts` (at `baseScopeDepth`) and returns:
    /// 1. `capturedInBody`: variables declared in outer scopes (or this function's params/locals) that are captured by nested functions.
    /// 2. `nestedCaptures`: for each nested `funcDecl` (keyed by pre-order visit index).
    static func analyze(
        params: [LilaParam],
        body: [LilaStmt]
    ) -> (capturedKeys: Set<CaptureKey>, capturesByNestedFuncIndex: [Int: [CaptureDescriptor]]) {
        var visitor = CaptureVisitor(params: params)
        try! visitor.walk(body)
        return (visitor.capturedKeys, visitor.capturesByNestedFuncIndex)
    }
}

