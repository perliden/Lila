// PortableIRChunkPlanner.swift
//
// Deterministic structural fingerprints and provenance planning for
// declaration-level relocatable IR chunks. Fingerprints cover a top-level
// lowered declaration plus the checked expression types reachable from it and
// the transitive fingerprints of referenced top-level declaration units.
// Expression IDs are deliberately excluded so the same declaration produces the
// same key in different compilations.

import Foundation

struct LilaPlannedIRChunkUnit {
    let statementIndex: Int
    let name: String?
    let kind: String
    let origin: LilaLoweredStatementOrigin?
    let key: String?
    let isChunkable: Bool
}

enum LilaIRChunkPlanner {
    static func statementPlanCacheKey(
        name: String,
        kind: String,
        stdlibSnapshotID: String,
        buildKey: String
    ) -> String {
        "plan|v5|\(stdlibSnapshotID)|\(buildKey)|\(kind)|\(name)"
    }

    static func mergePlan(
        program: LoweredProgram,
        origins: [LilaLoweredStatementOrigin]? = nil
    ) -> [LilaPlannedIRChunkUnit] {
        let resolvedOrigins: [LilaLoweredStatementOrigin]
        if let origins, origins.count == program.statements.count {
            resolvedOrigins = origins
        } else if program.declarationOrigins.count == program.statements.count {
            resolvedOrigins = program.declarationOrigins
        } else {
            resolvedOrigins = []
        }
        let statements = program.statements
        guard !program.stdlibSnapshotID.isEmpty, !program.buildKey.isEmpty else {
            return statements.enumerated().map { idx, stmt in
                let origin = resolvedOrigins.indices.contains(idx) ? resolvedOrigins[idx] : nil
                return LilaPlannedIRChunkUnit(
                    statementIndex: idx,
                    name: origin?.name ?? statementName(stmt),
                    kind: origin?.kind ?? statementKind(stmt),
                    origin: origin,
                    key: nil,
                    isChunkable: false
                )
            }
        }

        var ownDigests: [Int: String] = [:]
        var statementRefs: [Int: Set<String>] = [:]
        var indicesByName: [String: [Int]] = [:]
        let planCache = LilaCompilationCache.shared
        for (idx, stmt) in statements.enumerated() {
            // Only stdlib declarations can produce relocatable chunks, and
            // stdlib declarations cannot depend on user declarations. Skip
            // fingerprinting/reference collection for all user statements.
            let origin = resolvedOrigins.indices.contains(idx) ? resolvedOrigins[idx] : nil
            guard let origin, origin.isStdlib else { continue }
            let name = origin.name ?? statementName(stmt)
            // Monomorphized/specialized stdlib declarations can reuse the same
            // canonical mangled name across compilations while differing in
            // body (e.g. a generic method specialized for closures with
            // different capture shapes), so their plan digest must be computed
            // from the current statement rather than cached by name.
            let isDynamicName = name.map {
                $0.contains("__mono<") || $0.contains("#") || $0.contains("__closure")
            } ?? false
            let planCacheKey = name.flatMap { n -> String? in
                guard !isDynamicName else { return nil }
                return statementPlanCacheKey(
                    name: n,
                    kind: origin.kind,
                    stdlibSnapshotID: program.stdlibSnapshotID,
                    buildKey: program.buildKey
                )
            }
            if let planCacheKey, let cached = planCache.lookupIRChunkPlan(key: planCacheKey) {
                ownDigests[idx] = cached.digest
                statementRefs[idx] = Set(cached.references)
            } else {
                let digest = LilaLoweredDeclarationFingerprint.hashStatement(
                    stmt,
                    exprTypes: program.exprTypes
                )
                ownDigests[idx] = digest
                var refs = Set<String>()
                LilaDeclarationReferenceCollector.collect(stmt: stmt, exprTypes: program.exprTypes, into: &refs)
                statementRefs[idx] = refs
                if let planCacheKey {
                    planCache.storeIRChunkPlan(
                        key: planCacheKey,
                        entry: LilaCachedIRChunkPlanEntry(
                            digest: digest,
                            references: refs.sorted()
                        )
                    )
                }
            }
            if let name {
                indicesByName[name, default: []].append(idx)
            }
        }

        return statements.enumerated().map { idx, stmt in
            let origin = resolvedOrigins.indices.contains(idx) ? resolvedOrigins[idx] : nil
            let name = origin?.name ?? statementName(stmt)
            let kind = origin?.kind ?? statementKind(stmt)
            guard let origin,
                  origin.isStdlib,
                  let name,
                  chunkableKind(kind),
                  let ownDigest = ownDigests[idx]
            else {
                return LilaPlannedIRChunkUnit(
                    statementIndex: idx,
                    name: name,
                    kind: kind,
                    origin: origin,
                    key: nil,
                    isChunkable: false
                )
            }
            var dependencyParts: [String] = []
            var visited = Set<String>()
            var queued = Set<String>()
            var queue = Array(statementRefs[idx] ?? []).sorted()
            queued.formUnion(queue)
            var queueIndex = 0
            while queueIndex < queue.count {
                let depName = queue[queueIndex]
                queueIndex += 1
                if depName == name { continue }
                guard let candidates = indicesByName[depName],
                      candidates.count == 1,
                      let depIndex = candidates.first,
                      let depDigest = ownDigests[depIndex]
                else {
                    continue
                }
                if visited.insert(depName).inserted {
                    dependencyParts.append("\(depName)=\(depDigest)")
                    for next in (statementRefs[depIndex] ?? []).sorted() where queued.insert(next).inserted {
                        queue.append(next)
                    }
                }
            }
            dependencyParts.sort()
            let depsFingerprint = LilaStableHash.sha256Hex(dependencyParts.joined(separator: "\n"))
            let fullFingerprint = LilaStableHash.sha256Hex(
                "\(kind)|\(name)|\(ownDigest)|\(depsFingerprint)"
            )
            let key = [
                "irchunk",
                "v1",
                program.stdlibSnapshotID,
                program.buildKey,
                kind,
                name,
                fullFingerprint,
            ].joined(separator: "|")
            return LilaPlannedIRChunkUnit(
                statementIndex: idx,
                name: name,
                kind: kind,
                origin: origin,
                key: key,
                isChunkable: true
            )
        }
    }

    private static func chunkableKind(_ kind: String) -> Bool {
        switch kind {
        case "func", "struct", "union", "object", "let", "var":
            return true
        default:
            return false
        }
    }

    static func statementName(_ stmt: LoweredStmt) -> String? {
        switch stmt {
        case .letDecl(_, let name, _, _),
             .varDecl(let name, _, _),
             .funcDecl(_, _, _, let name, _, _, _),
             .structDecl(_, _, let name, _, _),
             .unionDecl(_, _, let name, _, _),
             .objectDecl(_, _, _, _, _, let name, _, _, _, _):
            return name
        case .letDestructure(_, let pattern, _, _, _):
            return firstPatternBindingName(pattern)
        case .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
             .breakStmt, .continueStmt, .returnStmt, .block, .matchStmt,
             .comptimeBlock, .expr:
            return nil
        }
    }

    static func statementKind(_ stmt: LoweredStmt) -> String {
        switch stmt {
        case .letDecl: return "let"
        case .letDestructure: return "letDestructure"
        case .varDecl: return "var"
        case .assignment: return "assignment"
        case .memberAssignment: return "memberAssignment"
        case .ifElse: return "if"
        case .whileLoop: return "while"
        case .forRangeLoop: return "forRange"
        case .breakStmt: return "break"
        case .continueStmt: return "continue"
        case .funcDecl: return "func"
        case .returnStmt: return "return"
        case .block: return "block"
        case .structDecl: return "struct"
        case .unionDecl: return "union"
        case .matchStmt: return "match"
        case .objectDecl: return "object"
        case .comptimeBlock: return "comptimeBlock"
        case .expr: return "expr"
        }
    }

    private static func firstPatternBindingName(_ pattern: LilaPattern) -> String? {
        switch pattern {
        case .wildcard, .variant, .intLiteral, .boolLiteral, .stringLiteral:
            return nil
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            return name
        case .tuple(let subs):
            for sub in subs {
                if let found = firstPatternBindingName(sub) { return found }
            }
            return nil
        }
    }
}

// MARK: - Provenance from Module Tree

extension LilaTypeChecker {
    static func computeLoweredStatementOrigins(
        statements: [LilaStmt],
        resolved: ResolvedProgram
    ) -> [LilaLoweredStatementOrigin] {
        let tree = resolved.moduleTree
        let stdlibPrefixSet: Set<String> = Set(tree.nodes.compactMap { node in
            guard node.isStdlib, !node.canonicalPrefix.isEmpty else { return nil }
            return node.canonicalPrefix
        })
        func matchesStdlibPrefix(_ name: String) -> Bool {
            if stdlibPrefixSet.contains(name) { return true }
            var componentEnd = name.startIndex
            while let dot = name[componentEnd...].firstIndex(of: ".") {
                if dot > name.startIndex {
                    let prefix = String(name[..<dot])
                    if stdlibPrefixSet.contains(prefix) { return true }
                }
                componentEnd = name.index(after: dot)
            }
            return false
        }
        func isStdlibName(_ rawName: String) -> (stdlib: Bool, specialization: Bool) {
            var name = rawName
            var isSpecialization = false
            if let whereRange = name.range(of: ".where.") {
                name = String(name[..<whereRange.lowerBound])
            }
            if let monoRange = name.range(of: "__mono<") {
                isSpecialization = true
                name = String(name[..<monoRange.lowerBound])
            }
            if resolved.stdlibCanonicalNames.contains(name)
                || resolved.stdlibCanonicalNames.contains(rawName) {
                return (true, isSpecialization)
            }
            if let info = tree.declVisibilityMap[name],
               tree.nodes.indices.contains(info.ownerModule),
               tree.nodes[info.ownerModule].isStdlib {
                return (true, isSpecialization)
            }
            if matchesStdlibPrefix(name) {
                return (true, isSpecialization)
            }
            return (false, isSpecialization)
        }

        return statements.map { stmt in
            let name = emittedDeclarationName(stmt)
            let kind = LilaIRChunkPlanner.statementKindForSurfaceStmt(stmt)
            let flatName = name ?? LilaIRChunkPlanner.surfaceStatementName(stmt)
            if let flatName {
                let std = isStdlibName(flatName)
                return LilaLoweredStatementOrigin(
                    name: flatName,
                    kind: kind,
                    isStdlib: std.stdlib,
                    isStdlibSpecialization: std.specialization
                )
            }
            return LilaLoweredStatementOrigin(name: nil, kind: kind, isStdlib: false)
        }
    }
}

extension LilaIRChunkPlanner {
    static func surfaceStatementName(_ stmt: LilaStmt) -> String? {
        switch stmt {
        case .letDecl(_, let name, _, _),
             .varDecl(let name, _, _),
             .funcDecl(_, _, _, let name, _, _, _, _, _, _),
             .structDecl(_, _, let name, _, _, _, _),
             .unionDecl(_, _, let name, _, _, _, _, _, _),
             .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
            return name
        case .letDestructure(_, let pattern, _, _):
            switch pattern {
            case .identifier(let name), .binding(let name), .mutableBinding(let name):
                return name
            default:
                return nil
            }
        default:
            return nil
        }
    }

    static func statementKindForSurfaceStmt(_ stmt: LilaStmt) -> String {
        switch stmt {
        case .letDecl: return "let"
        case .letDestructure: return "letDestructure"
        case .varDecl: return "var"
        case .funcDecl: return "func"
        case .structDecl: return "struct"
        case .unionDecl: return "union"
        case .objectDecl: return "object"
        case .comptimeBlock: return "comptimeBlock"
        case .expr: return "expr"
        case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
             .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
             .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
             .continueStmt, .returnStmt, .block, .matchStmt, .newtypeDecl, .aliasDecl,
             .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .comptimeIf, .comptimeMatch,
             .closureDecl, .stmtWithWhere:
            return "other"
        }
    }
}

// MARK: - Deterministic Declaration Fingerprint

enum LilaLoweredDeclarationFingerprint {}

// MARK: - Reference Collector

private enum LilaDeclarationReferenceCollector {
    struct Visitor: LoweredASTVisitor {
        let exprTypes: CheckedExprTypeTable
        var refs: Set<String>

        mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
            switch stmt {
            case .letDecl(_, _, let type, _), .varDecl(_, let type, _):
                collectType(type, into: &refs)
            case .letDestructure(_, _, let type, _, let bindingTypes):
                collectType(type, into: &refs)
                for t in bindingTypes.values { collectType(t, into: &refs) }
            case .funcDecl(_, _, _, _, let params, let returnType, _):
                for p in params { collectType(p.type, into: &refs) }
                collectType(returnType, into: &refs)
            case .structDecl(_, _, _, let fields, _):
                for field in fields { collectType(field.type, into: &refs) }
            case .unionDecl(_, _, _, let variants, let methods):
                for variant in variants {
                    for field in variant.fields { collectType(field.type, into: &refs) }
                }
                for method in methods {
                    for p in method.params { collectType(p.type, into: &refs) }
                    collectType(method.returnType, into: &refs)
                }
            case .objectDecl(_, _, _, _, _, _, let fields, let initializer, _, let methods):
                for field in fields { collectType(field.type, into: &refs) }
                if let initializer {
                    for p in initializer.params { collectType(p.type, into: &refs) }
                }
                for method in methods {
                    for p in method.params { collectType(p.type, into: &refs) }
                    collectType(method.returnType, into: &refs)
                }
            case .assignment, .memberAssignment, .ifElse, .whileLoop, .forRangeLoop,
                 .breakStmt, .continueStmt, .returnStmt, .block, .matchStmt,
                 .comptimeBlock, .expr:
                break
            }
            return true
        }

        mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool {
            if let type = exprTypes[expr.id] {
                collectType(type, into: &refs)
            }
            switch expr.kind {
            case .variable(let name), .functionRef(let name), .methodReference(let name):
                refs.insert(name)
            case .call(let name, _):
                refs.insert(name)
            case .methodCall(_, let method, _):
                refs.insert(method)
            case .constructUnion(let typeName, _, _):
                refs.insert(typeName)
            case .constructObjectDirect(let typeName, _):
                refs.insert(typeName)
            case .createInvocation(let functionName, _, _, _):
                refs.insert(functionName)
            case .reflectCall(_, let targetType, _):
                if let targetType { collectType(targetType, into: &refs) }
            case .tryExpr(_, let targetResultType):
                if let targetResultType { refs.insert(targetResultType) }
            case .numericConvert(let target, _):
                collectType(target, into: &refs)
            case .intrinsicCall(_, let typeArgs, _):
                for t in typeArgs { collectType(t, into: &refs) }
            case .constructTuple(let type, _):
                collectType(type, into: &refs)
            case .optionalTake(_, let unionType):
                collectType(unionType, into: &refs)
            case .loweredClosure(_, _, let captures, let params, let returnType, _):
                for cap in captures { collectType(cap.type, into: &refs) }
                for p in params { collectType(p.type, into: &refs) }
                collectType(returnType, into: &refs)
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64,
                 .string, .boolean, .selfRef, .unary, .binary, .memberAccess,
                 .callValue, .constructBuffer, .comptimeExpr, .compileError,
                 .take, .mutBorrow, .allocPointer, .convertPointer:
                break
            }
            return true
        }
    }

    static func collect(stmt: LoweredStmt, exprTypes: CheckedExprTypeTable, into refs: inout Set<String>) {
        // Invariant: visitor hooks never throw.
        var visitor = Visitor(exprTypes: exprTypes, refs: refs)
        try! visitor.walk(stmt)
        refs = visitor.refs
    }

    private static func collectType(_ type: LilaType, into refs: inout Set<String>) {
        switch type {
        case .custom(let name):
            refs.insert(name)
        case .generic(let name, let args):
            refs.insert(name)
            for arg in args { collectType(arg, into: &refs) }
        case .tuple(let elements):
            for element in elements { collectType(element, into: &refs) }
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .pointer(_, let elem), .localComposite(let elem):
            collectType(elem, into: &refs)
        case .associated(let base, _):
            collectType(base, into: &refs)
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            for p in params { collectType(p.type, into: &refs) }
            collectType(returnType, into: &refs)
        case .invocation(let returnType, _), .threadHandle(let returnType):
            collectType(returnType, into: &refs)
        case .constant(let value):
            if case .function(let name) = value { refs.insert(name) }
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .pipeControlHandle, .pendingHandle, .reflectDescriptor, .inferred:
            break
        }
    }
}
