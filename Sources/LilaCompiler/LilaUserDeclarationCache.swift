// LilaUserDeclarationCache.swift
//
// Content and transitive-dependency fingerprints for user top-level
// declarations, extending the declaration-level checker cache tier beyond the
// frozen stdlib declarations. A cached user declaration stores its lowered
// statement plus the journaled check delta; replay is keyworded by the
// declaration's own content hash and the transitive content hashes of every
// referenced user top-level declaration.

import Foundation

/// Detects compile-time constructs whose evaluation can observe host state or
/// produce diagnostics that must run on every compilation.
private struct LilaUserDeclComptimeScanner: LilaASTVisitor {
    var found = false

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        if found { return false }
        switch stmt {
        case .comptimeBlock, .comptimeIf, .comptimeMatch:
            found = true
            return false
        case .funcDecl(_, _, let isComptime, _, _, _, _, _, _, _):
            if isComptime {
                found = true
                return false
            }
            return true
        default:
            return true
        }
    }

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        if found { return false }
        if case .comptimeExpr = expr {
            found = true
            return false
        }
        return true
    }

    static func contains(_ stmt: LilaStmt) -> Bool {
        var scanner = LilaUserDeclComptimeScanner()
        // Invariant: the visitor hooks never throw.
        try! scanner.walk(stmt)
        return scanner.found
    }
}

extension LilaCacheKeys {
    private static func declarationBindingNames(in stmt: LilaStmt) -> [String] {
        switch stmt {
        case .documented(_, let inner):
            return declarationBindingNames(in: inner)
        case .allowWarnings(let payload):
            return declarationBindingNames(in: payload.stmt)
        case .letDestructure(_, let pattern, _, _):
            var names: [String] = []
            func visit(_ pattern: LilaPattern) {
                switch pattern {
                case .identifier(let name), .binding(let name), .mutableBinding(let name):
                    names.append(name)
                case .tuple(let subs), .variant(_, _, let subs):
                    for sub in subs { visit(sub) }
                case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                    break
                }
            }
            visit(pattern)
            return names
        case .letDecl(_, let name, _, _),
             .varDecl(let name, _, _),
             .funcDecl(_, _, _, let name, _, _, _, _, _, _),
             .structDecl(_, _, let name, _, _, _, _),
             .unionDecl(_, _, let name, _, _, _, _, _, _),
             .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
             .newtypeDecl(_, let name, _, _),
             .aliasDecl(_, let name, _),
             .aliasTypeDecl(_, let name, _),
             .genericAliasDecl(_, let name, _, _),
             .typespecDecl(_, let name, _, _, _, _),
             .closureDecl(_, let name, _, _, _, _, _, _):
            return [name]
        case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
             .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
             .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
             .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
             .comptimeIf, .comptimeMatch, .stmtWithWhere, .expr:
            return []
        }
    }

    private static func isStdlibTopLevelDeclaration(
        _ name: String,
        tree: LilaModuleTree?,
        stdlibCanonicalNames: Set<String>
    ) -> Bool {
        if stdlibCanonicalNames.contains(name) { return true }
        guard let tree,
              let info = tree.declVisibilityMap[name],
              tree.nodes.indices.contains(info.ownerModule) else {
            return false
        }
        return tree.nodes[info.ownerModule].isStdlib
    }

    static func buildUserDeclarationFingerprints(
        statements: [LilaStmt],
        tree: LilaModuleTree?,
        stdlibCanonicalNames: Set<String>
    ) -> [String: String] {
        struct Record {
            let stmt: LilaStmt
            let names: [String]
            let baseHash: String
        }
        var records: [Record] = []
        records.reserveCapacity(statements.count)
        for stmt in statements {
            let names = declarationBindingNames(in: stmt)
            guard !names.isEmpty else { continue }
            guard !LilaUserDeclComptimeScanner.contains(stmt) else { continue }
            if names.allSatisfy({
                isStdlibTopLevelDeclaration($0, tree: tree, stdlibCanonicalNames: stdlibCanonicalNames)
            }) {
                continue
            }
            records.append(Record(
                stmt: stmt,
                names: names,
                baseHash: LilaStableFingerprint.hash(stmt)
            ))
        }
        guard !records.isEmpty else { return [:] }

        var indicesByName: [String: [Int]] = [:]
        for (idx, record) in records.enumerated() {
            for name in record.names {
                indicesByName[name, default: []].append(idx)
            }
        }
        let uniqueIndexByName: [String: Int] = indicesByName.compactMapValues { indices in
            indices.count == 1 ? indices.first : nil
        }

        var directDeps: [Int: Set<Int>] = [:]
        for (idx, record) in records.enumerated() {
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: record.stmt, into: &refs)
            var deps = Set<Int>()
            for ref in refs {
                if let depIdx = uniqueIndexByName[ref], depIdx != idx {
                    deps.insert(depIdx)
                }
            }
            directDeps[idx] = deps
        }

        var fingerprintsByName: [String: String] = [:]
        for (idx, record) in records.enumerated() {
            var visited = Set<Int>()
            var stack = Array(directDeps[idx] ?? [])
            while let current = stack.popLast() {
                guard visited.insert(current).inserted else { continue }
                stack.append(contentsOf: directDeps[current] ?? [])
            }
            var dependencyParts: [String] = []
            for depIdx in visited.sorted() {
                let dep = records[depIdx]
                for name in dep.names {
                    dependencyParts.append("\(name)=\(dep.baseHash)")
                }
            }
            dependencyParts.sort()
            var hasher = LilaSHA256Hasher()
            hasher.update("user-decl-v1\0")
            hasher.update(record.baseHash)
            hasher.update("\0")
            for part in dependencyParts {
                hasher.update(part)
                hasher.update("\0")
            }
            let fingerprint = hasher.finalizeHex()
            for name in record.names {
                fingerprintsByName[name] = fingerprint
            }
        }
        return fingerprintsByName
    }

    static func userDeclKey(
        name: String,
        stmt: LilaStmt,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled,
              !ctx.program.stdlibSnapshotID.isEmpty,
              !ctx.program.deferFunctionConstants,
              let fingerprint = ctx.program.userDeclarationFingerprints[name] else {
            return nil
        }
        var moduleContext = ""
        if let tree = ctx.program.env.moduleTree,
           let info = tree.declVisibilityMap[name],
           tree.nodes.indices.contains(info.ownerModule) {
            let node = tree.nodes[info.ownerModule]
            moduleContext = [
                node.canonicalPrefix,
                info.visibility.displayName,
                info.fileID.map(String.init) ?? "-",
            ].joined(separator: ":")
        }
        let spanContext: String = {
            guard let span = ctx.currentRegionSpan else { return "nospan" }
            return [
                span.file ?? "",
                String(span.utf8Offset),
                String(span.length),
                String(span.line),
                String(span.column),
            ].joined(separator: ":")
        }()
        return [
            "userDecl",
            "v2",
            ctx.program.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: ctx.program.buildMode),
            ctx.program.entryStrictness.rawValue,
            ctx.callable.strictness.rawValue,
            ctx.program.runtimeHost == nil ? "hostless" : "host",
            moduleContext,
            spanContext,
            name,
            fingerprint,
        ].joined(separator: "|")
    }
}
