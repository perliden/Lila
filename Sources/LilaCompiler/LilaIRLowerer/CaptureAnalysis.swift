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
}

enum CaptureAnalyzer {
    private struct VarEntry {
        let depth: Int
        let type: LilaType
        let irType: IRType
    }

    private struct CaptureVisitor: LoweredASTVisitor {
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
                initialScope[p.name] = VarEntry(depth: paramDepth, type: p.type, irType: .any)
            }
            // Dummy bottom frame makes `scopes.count - 1` match `FunctionLowerer.scopeStack.count`
            // (1-based depth) so `CaptureKey.scopeDepth` aligns across both passes.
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
            case .binding(let n), .mutableBinding(let n), .identifier(let n):
                scope[n] = VarEntry(depth: depth, type: .void, irType: .any)
            case .variant(_, _, let subs):
                for sub in subs { collectPatternNames(sub, depth: depth, into: &scope) }
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            }
        }

        mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool {
            switch expr.kind {
            case .variable(let name):
                recordIdent(name)
                return false
            case .call(let name, _):
                recordIdent(name)
                return true
            case .loweredClosure(_, _, let captures, _, _, _):
                // Only walk `cap.initExpr`; the closure body has already captured its environment explicitly.
                for cap in captures {
                    try walk(cap.initExpr)
                }
                return false
            default:
                // Standard LoweredASTVisitor recursion for remaining expression forms.
                return true
            }
        }

        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, let name, let type, let value):
                try walk(value)
                let depth = scopes.count - 1
                scopes[depth][name] = VarEntry(depth: depth, type: type, irType: .any)
                return false
            case .varDecl(let name, let type, let value):
                try walk(value)
                let depth = scopes.count - 1
                scopes[depth][name] = VarEntry(depth: depth, type: type, irType: .any)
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
            case .forRangeLoop(let varName, let start, let end, _, let body):
                try walk(start)
                try walk(end)
                let depth = scopes.count
                scopes.append([varName: VarEntry(depth: depth, type: .int64, irType: .any)])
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
            case .funcDecl(_, _, _, let fnName, let fnParams, let fnRet, let fnBody):
                try visitNestedFuncDecl(name: fnName, params: fnParams, returnType: fnRet, body: fnBody)
                return false
            case .structDecl, .unionDecl, .objectDecl:
                return false
            default:
                // Standard LoweredASTVisitor recursion for remaining statement forms.
                return true
            }
        }

        private mutating func visitNestedFuncDecl(
            name: String,
            params: [LilaParam],
            returnType: LilaType,
            body: [LoweredStmt]
        ) throws {
            let myIdx = nextNestedIndex
            nextNestedIndex += 1
            let fnDepth = scopes.count
            var pScope: [String: VarEntry] = [:]
            for p in params {
                pScope[p.name] = VarEntry(depth: fnDepth, type: p.type, irType: .any)
            }
            let savedFreeVars = freeVars
            let savedEnclosingDepth = enclosingFuncDepth
            let savedSelfFuncName = selfFuncName
            freeVars = []
            enclosingFuncDepth = fnDepth
            selfFuncName = name

            scopes.append(pScope)
            try walk(body)
            scopes.removeLast()

            let innerFree = freeVars
            freeVars = savedFreeVars
            enclosingFuncDepth = savedEnclosingDepth
            selfFuncName = savedSelfFuncName

            let sortedFree = innerFree.sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
            capturesByNestedFuncIndex[myIdx] = try sortedFree.map { key in
                let info = (key.scopeDepth < scopes.count ? scopes[key.scopeDepth][key.name] : nil) ?? lookupVar(key.name)
                guard let info else {
                    throw LilaIRLowererError.unsupportedConstruct("missing capture metadata for '\(key.name)' at scope depth \(key.scopeDepth)")
                }
                return CaptureDescriptor(key: key, irType: info.irType, lilaType: info.type)
            }
            for k in innerFree where k.scopeDepth < enclosingFuncDepth {
                freeVars.insert(k)
                capturedKeys.insert(k)
            }
            let outerDepth = scopes.count - 1
            scopes[outerDepth][name] = VarEntry(
                depth: outerDepth,
                type: .function(params: params.map(\.type), returnType: returnType),
                irType: .function
            )
        }
    }

    /// Analyzes `body` (with `params` at depth 1) and returns:
    /// 1. `capturedKeys`: variables declared in outer scopes (or this function's params/locals) that are captured by nested functions.
    /// 2. `capturesByNestedFuncIndex`: for each nested `funcDecl` (keyed by pre-order visit index).
    static func analyze(
        params: [LilaParam],
        body: [LoweredStmt]
    ) throws -> (capturedKeys: Set<CaptureKey>, capturesByNestedFuncIndex: [Int: [CaptureDescriptor]]) {
        var visitor = CaptureVisitor(params: params)
        try visitor.walk(body)
        return (visitor.capturedKeys, visitor.capturesByNestedFuncIndex)
    }
}

