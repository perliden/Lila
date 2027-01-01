// CaptureAnalysis.swift
//
// Option 4A closure capture analysis (`CaptureKey`, `CaptureDescriptor`,
// `CaptureAnalyzer`) determining free variables captured by nested functions.

import Foundation

// MARK: - Capture Analysis (Option 4A)

struct CaptureKey: Hashable {
    /// Function lowering instantiation that owns the lexical scope, so incoming
    /// capture keys from an enclosing function cannot alias locals of this function.
    let scopeNamespace: IRFuncID
    let scopeID: Int
    let scopeDepth: Int
    let name: String
}

struct CaptureDescriptor {
    let key: CaptureKey
    let lilaType: LilaType
}

enum CaptureAnalyzer {
    private struct VarEntry {
        let depth: Int
        let type: LilaType
        /// True when the binding belongs to the function passed to `CaptureAnalyzer.analyze`.
        /// Locals inside a nested function can share the same numeric depth as an outer local
        /// but must never be recorded in the root `capturedKeys` set.
        let isRootOwned: Bool
    }

    private struct CaptureVisitor: LoweredASTVisitor {
        var capturedKeys = Set<CaptureKey>()
        var capturesByNestedFuncIndex: [Int: [CaptureDescriptor]] = [:]
        var nextNestedIndex = 0
        var scopes: [[String: VarEntry]]
        /// Parallel to `scopes`; root scopes use positive IDs from `nextRootScopeID`,
        /// nested-function walk scopes use negative synthetic IDs and are never emitted.
        var scopeIDs: [Int]
        var nextRootScopeID = 2
        var nextNestedScopeID = -1
        var freeVars = Set<CaptureKey>()
        let scopeNamespace: IRFuncID
        var enclosingFuncDepth: Int
        var selfFuncName: String? = nil
        /// Nesting level of the function body currently being walked; `0` is the analyzed function.
        /// Only direct child `funcDecl`s consume root indices and record descriptors.
        var nestingLevel = 0

        init(params: [LilaParam], scopeNamespace: IRFuncID) {
            var initialScope: [String: VarEntry] = [:]
            let paramDepth = 1
            for p in params {
                initialScope[p.name] = VarEntry(depth: paramDepth, type: p.type, isRootOwned: true)
            }
            // Dummy bottom frame makes `scopes.count - 1` match `FunctionLowerer.scopeStack.count`
            // (1-based depth) so `CaptureKey.scopeDepth` aligns across both passes.
            self.scopes = [[:], initialScope]
            self.scopeIDs = [0, 1]
            self.scopeNamespace = scopeNamespace
            self.enclosingFuncDepth = paramDepth
        }

        private func lookupVar(_ name: String) -> (entry: VarEntry, scopeID: Int)? {
            var idx = scopes.count - 1
            while idx >= 0 {
                if let entry = scopes[idx][name] {
                    return (entry, scopeIDs[idx])
                }
                idx -= 1
            }
            return nil
        }

        private mutating func recordIdent(_ name: String) {
            if name == selfFuncName { return }
            if let found = lookupVar(name), found.entry.depth < enclosingFuncDepth {
                let key = CaptureKey(
                    scopeNamespace: scopeNamespace,
                    scopeID: found.scopeID,
                    scopeDepth: found.entry.depth,
                    name: name
                )
                freeVars.insert(key)
                if found.entry.isRootOwned {
                    capturedKeys.insert(key)
                }
            }
        }

        private func collectPatternNames(_ pat: LilaPattern, depth: Int, into scope: inout [String: VarEntry]) {
            switch pat {
            case .binding(let n), .mutableBinding(let n), .identifier(let n):
                scope[n] = VarEntry(depth: depth, type: .void, isRootOwned: nestingLevel == 0)
            case .variant(_, _, let subs), .tuple(let subs):
                for sub in subs { collectPatternNames(sub, depth: depth, into: &scope) }
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            }
        }

        private func collectLoweredPatternNames(_ pat: LilaPattern, into names: inout [String]) {
            switch pat {
            case .binding(let n), .mutableBinding(let n), .identifier(let n):
                names.append(n)
            case .variant(_, _, let subs), .tuple(let subs):
                for sub in subs { collectLoweredPatternNames(sub, into: &names) }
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
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64,
                 .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
                 .memberAccess, .methodCall, .callValue, .functionRef, .methodReference,
                 .constructUnion, .intrinsicCall, .constructBuffer,
                 .constructObjectDirect, .constructTuple, .comptimeExpr, .compileError,
                 .reflectCall, .take, .mutBorrow, .allocPointer,
                 .convertPointer, .createInvocation, .tryExpr, .optionalTake:
                // Standard LoweredASTVisitor recursion for remaining expression forms.
                return true
            }
        }

        /// Protocol entry point kept for `LoweredExpr.walkChildren`; statement-list traversal uses
        /// `walkStatements` directly so it can track block termination.
        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            _ = try walkStatement(stmt)
            return false
        }

        /// Walks statements in order and returns `true` if the block ended with an explicit
        /// terminator, mirroring `FunctionLowerer.lowerStatements` stopping on terminated blocks.
        /// Trailing unreachable statements are skipped so nested-function visit indices stay aligned
        /// with `nextNestedFuncIndex`.
        fileprivate mutating func walkStatements(_ stmts: [LoweredStmt]) throws -> Bool {
            for stmt in stmts {
                if try walkStatement(stmt) { return true }
            }
            return false
        }

        private mutating func allocateScopeID() -> Int {
            if nestingLevel == 0 {
                let id = nextRootScopeID
                nextRootScopeID += 1
                return id
            }
            let id = nextNestedScopeID
            nextNestedScopeID -= 1
            return id
        }

        /// Pushes a scope frame for the duration of `body` (including on thrown errors).
        private mutating func withScope<T>(
            _ initial: [String: VarEntry] = [:],
            _ body: (inout CaptureVisitor) throws -> T
        ) rethrows -> T {
            let id = allocateScopeID()
            scopes.append(initial)
            scopeIDs.append(id)
            defer {
                scopes.removeLast()
                scopeIDs.removeLast()
            }
            return try body(&self)
        }

        private mutating func walkStatement(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, let name, let type, let value),
                 .varDecl(let name, let type, let value):
                try walk(value)
                let depth = scopes.count - 1
                scopes[depth][name] = VarEntry(depth: depth, type: type, isRootOwned: nestingLevel == 0)
                return false
            case .letDestructure(_, let pattern, _, let value, let bindingTypes):
                try walk(value)
                let depth = scopes.count - 1
                var names: [String] = []
                collectLoweredPatternNames(pattern, into: &names)
                for name in names {
                    scopes[depth][name] = VarEntry(
                        depth: depth,
                        type: bindingTypes[name] ?? .void,
                        isRootOwned: nestingLevel == 0
                    )
                }
                return false
            case .assignment(let name, let value):
                recordIdent(name)
                try walk(value)
                return false
            case .memberAssignment(let target, _, let value):
                try walk(target)
                try walk(value)
                return false
            case .ifElse(let cond, let thenBranch, let elseBranch):
                try walk(cond)
                let thenTerminated = try withScope { visitor in
                    try visitor.walkStatements(thenBranch)
                }
                var elseTerminated = false
                if let elseBranch {
                    elseTerminated = try withScope { visitor in
                        try visitor.walkStatements(elseBranch)
                    }
                }
                return thenTerminated && elseBranch != nil && elseTerminated
            case .whileLoop(let cond, let body):
                try walk(cond)
                try withScope { _ = try $0.walkStatements(body) }
                return false
            case .forRangeLoop(let varName, let start, let end, _, let body):
                try walk(start)
                try walk(end)
                let depth = scopes.count
                let seed = [varName: VarEntry(depth: depth, type: .int64, isRootOwned: nestingLevel == 0)]
                try withScope(seed) { _ = try $0.walkStatements(body) }
                return false
            case .breakStmt, .continueStmt:
                return true
            case .funcDecl(_, _, _, let fnName, let fnParams, let fnRet, let fnBody):
                try visitNestedFuncDecl(name: fnName, params: fnParams, returnType: fnRet, body: fnBody)
                return false
            case .returnStmt(let expr):
                if let expr {
                    try walk(expr)
                }
                return true
            case .block(let body), .comptimeBlock(let body):
                return try withScope { visitor in
                    try visitor.walkStatements(body)
                }
            case .matchStmt(let subject, let arms):
                try walk(subject)
                var allArmsTerminated = true
                for arm in arms {
                    let depth = scopes.count
                    var armScope: [String: VarEntry] = [:]
                    collectPatternNames(arm.pattern, depth: depth, into: &armScope)
                    let armTerminated = try withScope(armScope) { visitor in
                        if let g = arm.guardExpr {
                            try visitor.walk(g)
                        }
                        return try visitor.walkStatements(arm.body)
                    }
                    if !armTerminated {
                        allArmsTerminated = false
                    }
                }
                return allArmsTerminated
            case .structDecl, .unionDecl, .objectDecl:
                return false
            case .expr(let expr):
                try walk(expr)
                return false
            }
        }

        private mutating func visitNestedFuncDecl(
            name: String,
            params: [LilaParam],
            returnType: LilaType,
            body: [LoweredStmt]
        ) throws {
            let directIndex: Int?
            if nestingLevel == 0 {
                directIndex = nextNestedIndex
                nextNestedIndex += 1
            } else {
                directIndex = nil
            }
            let functionDepth = scopes.count
            let innerFree = try walkNestedFunctionBody(
                name: name,
                params: params,
                body: body,
                functionDepth: functionDepth
            )
            if let directIndex {
                capturesByNestedFuncIndex[directIndex] = try captureDescriptors(for: innerFree)
            }
            // Propagate only captures that escape the enclosing function; captures of the
            // enclosing function's own bindings were already recorded here as root captures.
            for key in innerFree where key.scopeDepth < enclosingFuncDepth {
                freeVars.insert(key)
            }
            let outerDepth = scopes.count - 1
            scopes[outerDepth][name] = VarEntry(
                depth: outerDepth,
                type: .function(
                    params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: returnType
                ),
                isRootOwned: nestingLevel == 0
            )
        }

        /// Walks a nested function body in an isolated free-variable context and returns the
        /// outer-scope variables it references. Nested `funcDecl`s inside it do not consume the
        /// caller's `nextNestedIndex` slots because their own `FunctionLowerer` analyzes them.
        private mutating func walkNestedFunctionBody(
            name: String,
            params: [LilaParam],
            body: [LoweredStmt],
            functionDepth: Int
        ) throws -> Set<CaptureKey> {
            var paramScope: [String: VarEntry] = [:]
            paramScope.reserveCapacity(params.count)
            for p in params {
                paramScope[p.name] = VarEntry(depth: functionDepth, type: p.type, isRootOwned: false)
            }
            let savedFreeVars = freeVars
            let savedEnclosingDepth = enclosingFuncDepth
            let savedSelfFuncName = selfFuncName
            freeVars = []
            enclosingFuncDepth = functionDepth
            selfFuncName = name
            nestingLevel += 1
            scopes.append(paramScope)
            scopeIDs.append(allocateScopeID())
            defer {
                scopes.removeLast()
                scopeIDs.removeLast()
                nestingLevel -= 1
                freeVars = savedFreeVars
                enclosingFuncDepth = savedEnclosingDepth
                selfFuncName = savedSelfFuncName
            }
            _ = try walkStatements(body)
            return freeVars
        }

        private func captureDescriptors(for keys: Set<CaptureKey>) throws -> [CaptureDescriptor] {
            let sortedKeys = keys.sorted { lhs, rhs in
                if lhs.scopeDepth != rhs.scopeDepth { return lhs.scopeDepth < rhs.scopeDepth }
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                if lhs.scopeID != rhs.scopeID { return lhs.scopeID < rhs.scopeID }
                return lhs.scopeNamespace < rhs.scopeNamespace
            }
            return try sortedKeys.map { key in
                guard key.scopeNamespace == scopeNamespace,
                      key.scopeDepth >= 0, key.scopeDepth < scopes.count,
                      scopeIDs[key.scopeDepth] == key.scopeID,
                      let info = scopes[key.scopeDepth][key.name] else {
                    throw LilaIRLowererError.unsupportedConstruct(
                        "missing capture metadata for '\(key.name)' at scope depth \(key.scopeDepth) (scope \(key.scopeID))"
                    )
                }
                return CaptureDescriptor(key: key, lilaType: info.type)
            }
        }
    }

    /// Analyzes `body` (with `params` at depth 1) and returns:
    /// 1. `capturedKeys`: variables declared in outer scopes (or this function's params/locals) that are captured by nested functions.
    /// 2. `capturesByNestedFuncIndex`: for each nested `funcDecl` (keyed by pre-order visit index).
    static func analyze(
        params: [LilaParam],
        scopeNamespace: IRFuncID,
        body: [LoweredStmt]
    ) throws -> (capturedKeys: Set<CaptureKey>, capturesByNestedFuncIndex: [Int: [CaptureDescriptor]]) {
        var visitor = CaptureVisitor(params: params, scopeNamespace: scopeNamespace)
        _ = try visitor.walkStatements(body)
        return (visitor.capturedKeys, visitor.capturesByNestedFuncIndex)
    }
}
