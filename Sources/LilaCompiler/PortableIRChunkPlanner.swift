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
        "plan|v2|\(stdlibSnapshotID)|\(buildKey)|\(kind)|\(name)"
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
            let planCacheKey = name.map {
                statementPlanCacheKey(
                    name: $0,
                    kind: origin.kind,
                    stdlibSnapshotID: program.stdlibSnapshotID,
                    buildKey: program.buildKey
                )
            }
            if let planCacheKey, let cached = planCache.lookupIRChunkPlan(key: planCacheKey) {
                ownDigests[idx] = cached.digest
                statementRefs[idx] = Set(cached.references)
            } else {
                let fingerprint = LilaLoweredDeclarationFingerprint.encodeStatement(
                    stmt,
                    exprTypes: program.exprTypes
                )
                let digest = LilaStableHash.sha256Hex(fingerprint)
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
        case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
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

enum LilaLoweredDeclarationFingerprint {
    private static func field(_ name: String, _ value: String) -> String {
        "\(name)=\(value)"
    }

    private static func string(_ value: String) -> String {
        "s\(value.utf8.count):\(value)"
    }

    private static func list<T>(_ values: [T], encode: (T) -> String) -> String {
        "[\(values.map(encode).joined(separator: ","))]"
    }

    private static func map(_ values: [String: LilaType]) -> String {
        let parts = values.keys.sorted().map { key in
            let value = values[key]?.mangledName ?? ""
            return "\(string(key)):\(string(value))"
        }
        return "{\(parts.joined(separator: ","))}"
    }

    private static func encodeParam(_ param: LilaParam) -> String {
        [
            "p",
            string(param.name),
            string(param.type.mangledName),
            string(param.isMutable ? "m" : "i"),
            string(param.isTake ? "t" : "n"),
            string(param.isComptime ? "c" : "r"),
        ].joined(separator: "|")
    }

    private static func encodeMethod(_ method: LoweredObjectMethod) -> String {
        [
            "method",
            string(method.name),
            LilaStableFingerprint.encode(method.visibility),
            string(method.isMutating ? "mut" : "imm"),
            list(method.params, encode: encodeParam),
            string(method.returnType.mangledName),
            LilaStableFingerprint.encode(method.annotations),
            list(method.body, encode: { encodeStatement($0) }),
        ].joined(separator: "|")
    }

    static func encodeStatement(_ stmt: LoweredStmt, exprTypes: CheckedExprTypeTable? = nil) -> String {
        switch stmt {
        case .letDecl(let visibility, let name, let type, let value):
            return [
                "letDecl",
                LilaStableFingerprint.encode(visibility),
                string(name),
                string(type.mangledName),
                encodeExpr(value, exprTypes: exprTypes),
            ].joined(separator: "|")
        case .letDestructure(let visibility, let pattern, let type, let value, let bindingTypes):
            return [
                "letDestructure",
                LilaStableFingerprint.encode(visibility),
                LilaStableFingerprint.encode(pattern),
                string(type.mangledName),
                encodeExpr(value, exprTypes: exprTypes),
                map(bindingTypes),
            ].joined(separator: "|")
        case .varDecl(let name, let type, let value):
            return [
                "varDecl",
                string(name),
                string(type.mangledName),
                encodeExpr(value, exprTypes: exprTypes),
            ].joined(separator: "|")
        case .assignment(let name, let value):
            return ["assignment", string(name), encodeExpr(value, exprTypes: exprTypes)].joined(separator: "|")
        case .memberAssignment(let target, let member, let value):
            return [
                "memberAssignment",
                encodeExpr(target, exprTypes: exprTypes),
                string(member),
                encodeExpr(value, exprTypes: exprTypes),
            ].joined(separator: "|")
        case .ifElse(let cond, let thenBranch, let elseBranch):
            return [
                "ifElse",
                encodeExpr(cond, exprTypes: exprTypes),
                list(thenBranch, encode: { encodeStatement($0, exprTypes: exprTypes) }),
                elseBranch.map { list($0, encode: { encodeStatement($0, exprTypes: exprTypes) }) } ?? "nil",
            ].joined(separator: "|")
        case .whileLoop(let cond, let body):
            return [
                "whileLoop",
                encodeExpr(cond, exprTypes: exprTypes),
                list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
            ].joined(separator: "|")
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return [
                "forRangeLoop",
                string(varName),
                encodeExpr(start, exprTypes: exprTypes),
                encodeExpr(end, exprTypes: exprTypes),
                string(isInclusive ? "inc" : "exc"),
                list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
            ].joined(separator: "|")
        case .breakStmt:
            return "breakStmt"
        case .continueStmt:
            return "continueStmt"
        case .funcDecl(let visibility, let annotations, let isComptime, let name, let params, let returnType, let body):
            return [
                "funcDecl",
                LilaStableFingerprint.encode(visibility),
                LilaStableFingerprint.encode(annotations),
                string(isComptime ? "comptime" : "runtime"),
                string(name),
                list(params, encode: encodeParam),
                string(returnType.mangledName),
                list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
            ].joined(separator: "|")
        case .returnStmt(let expr):
            return "returnStmt|\(expr.map { encodeExpr($0, exprTypes: exprTypes) } ?? "nil")"
        case .block(let body):
            return "block|\(list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }))"
        case .structDecl(let visibility, let isLocal, let name, let fields, let deinitBody):
            return [
                "structDecl",
                LilaStableFingerprint.encode(visibility),
                string(isLocal ? "local" : "top"),
                string(name),
                list(fields, encode: { "\(string($0.name)):\(string($0.type.mangledName))" }),
                deinitBody.map { list($0, encode: { encodeStatement($0, exprTypes: exprTypes) }) } ?? "nil",
            ].joined(separator: "|")
        case .unionDecl(let visibility, let annotations, let name, let variants, let methods):
            return [
                "unionDecl",
                LilaStableFingerprint.encode(visibility),
                LilaStableFingerprint.encode(annotations),
                string(name),
                list(variants, encode: { variant in
                    "\(string(variant.name))(\(list(variant.fields, encode: { "\(string($0.name)):\(string($0.type.mangledName))" })))"
                }),
                list(methods, encode: encodeMethod),
            ].joined(separator: "|")
        case .matchStmt(let subject, let arms):
            return [
                "matchStmt",
                encodeExpr(subject, exprTypes: exprTypes),
                list(arms, encode: { arm in
                    let guardStr = arm.guardExpr.map { encodeExpr($0, exprTypes: exprTypes) } ?? "nil"
                    return [
                        "arm",
                        LilaStableFingerprint.encode(arm.pattern),
                        guardStr,
                        list(arm.body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
                        map(arm.borrowedBindings),
                    ].joined(separator: "|")
                }),
            ].joined(separator: "|")
        case .objectDecl(
            let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
            let name, let fields, let initializer, let deinitDecl, let methods
        ):
            let fieldsStr = list(fields, encode: { field in
                [
                    string(field.name),
                    LilaStableFingerprint.encode(field.visibility),
                    string(field.isMutable ? "mut" : "let"),
                    string(field.type.mangledName),
                    field.defaultValue.map { encodeExpr($0, exprTypes: exprTypes) } ?? "nil",
                ].joined(separator: "|")
            })
            let initStr: String
            if let initializer {
                initStr = [
                    "init",
                    LilaStableFingerprint.encode(initializer.visibility),
                    LilaStableFingerprint.encode(initializer.annotations),
                    list(initializer.params, encode: encodeParam),
                    list(initializer.body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
                ].joined(separator: "|")
            } else {
                initStr = "nil"
            }
            let deinitStr = deinitDecl.map {
                "deinit|\(LilaStableFingerprint.encode($0.annotations))|\(list($0.body, encode: { encodeStatement($0, exprTypes: exprTypes) }))"
            } ?? "nil"
            return [
                "objectDecl",
                LilaStableFingerprint.encode(visibility),
                LilaStableFingerprint.encode(annotations),
                string(isSynchronized ? "sync" : "plain"),
                string(isIsolated ? "iso" : "noniso"),
                string(isLocal ? "local" : "top"),
                string(name),
                fieldsStr,
                initStr,
                deinitStr,
                list(methods, encode: encodeMethod),
            ].joined(separator: "|")
        case .comptimeBlock(let body):
            return "comptimeBlock|\(list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }))"
        case .expr(let expr):
            return "expr|\(encodeExpr(expr, exprTypes: exprTypes))"
        }
    }

    static func encodeExpr(_ expr: LoweredExpr, exprTypes: CheckedExprTypeTable? = nil) -> String {
        let typeName = exprTypes?[expr.id]?.mangledName ?? "?"
        return "expr<\(string(typeName))>{\(encodeExprKind(expr.kind, exprTypes: exprTypes))}"
    }

    private static func encodeArgs(_ args: [LoweredCallArg], exprTypes: CheckedExprTypeTable?) -> String {
        list(args) { arg in
            [
                arg.label.map(string) ?? "nil",
                string(arg.marker.description),
                string(arg.isDefault ? "default" : "explicit"),
                encodeExpr(arg.expr, exprTypes: exprTypes),
            ].joined(separator: "|")
        }
    }

    private static func encodeExprKind(_ kind: LoweredExprKind, exprTypes: CheckedExprTypeTable?) -> String {
        switch kind {
        case .intLiteral(let value): return "intLiteral|\(string(value))"
        case .floatLiteral(let value): return "floatLiteral|\(string(value))"
        case .int8(let value): return "int8|\(value)"
        case .int16(let value): return "int16|\(value)"
        case .int32(let value): return "int32|\(value)"
        case .int64(let value): return "int64|\(value)"
        case .uint8(let value): return "uint8|\(value)"
        case .uint16(let value): return "uint16|\(value)"
        case .uint32(let value): return "uint32|\(value)"
        case .uint64(let value): return "uint64|\(value)"
        case .float32(let value): return "float32|\(value.bitPattern)"
        case .float64(let value): return "float64|\(value.bitPattern)"
        case .numericConvert(let target, let expr):
            return "numericConvert|\(string(target.mangledName))|\(encodeExpr(expr, exprTypes: exprTypes))"
        case .string(let value): return "string|\(string(value))"
        case .boolean(let value): return "boolean|\(value)"
        case .variable(let name): return "variable|\(string(name))"
        case .selfRef: return "selfRef"
        case .unary(let op, let expr): return "unary|\(op)|\(encodeExpr(expr, exprTypes: exprTypes))"
        case .binary(let op, let lhs, let rhs):
            return "binary|\(op)|\(encodeExpr(lhs, exprTypes: exprTypes))|\(encodeExpr(rhs, exprTypes: exprTypes))"
        case .call(let name, let args):
            return "call|\(string(name))|\(encodeArgs(args, exprTypes: exprTypes))"
        case .memberAccess(let target, let member):
            return "memberAccess|\(encodeExpr(target, exprTypes: exprTypes))|\(string(member))"
        case .methodCall(let target, let method, let args):
            return "methodCall|\(encodeExpr(target, exprTypes: exprTypes))|\(string(method))|\(encodeArgs(args, exprTypes: exprTypes))"
        case .callValue(let callee, let args):
            return "callValue|\(encodeExpr(callee, exprTypes: exprTypes))|\(encodeArgs(args, exprTypes: exprTypes))"
        case .functionRef(let name): return "functionRef|\(string(name))"
        case .constructUnion(let typeName, let variant, let args):
            return "constructUnion|\(string(typeName))|\(string(variant))|\(encodeArgs(args, exprTypes: exprTypes))"
        case .intrinsicCall(let name, let typeArgs, let args):
            return "intrinsicCall|\(string(name))|\(list(typeArgs, encode: { string($0.mangledName) }))|\(list(args, encode: { encodeExpr($0, exprTypes: exprTypes) }))"
        case .constructBuffer(let elements, let capacity):
            return "constructBuffer|\(list(elements, encode: { encodeExpr($0, exprTypes: exprTypes) }))|\(capacity)"
        case .constructObjectDirect(let typeName, let fields):
            return "constructObjectDirect|\(string(typeName))|\(list(fields, encode: { "\(string($0.name)):\(encodeExpr($0.expr, exprTypes: exprTypes))" }))"
        case .constructTuple(let type, let elements):
            return "constructTuple|\(string(type.mangledName))|\(list(elements, encode: { encodeExpr($0, exprTypes: exprTypes) }))"
        case .comptimeExpr(let inner):
            return "comptimeExpr|\(encodeExpr(inner, exprTypes: exprTypes))"
        case .compileError(let msg):
            return "compileError|\(encodeExpr(msg, exprTypes: exprTypes))"
        case .reflectCall(let method, let targetType, let args):
            return "reflectCall|\(string(method))|\(targetType.map { string($0.mangledName) } ?? "nil")|\(list(args, encode: { encodeExpr($0, exprTypes: exprTypes) }))"
        case .take(let inner):
            return "take|\(encodeExpr(inner, exprTypes: exprTypes))"
        case .mutBorrow(let inner):
            return "mutBorrow|\(encodeExpr(inner, exprTypes: exprTypes))"
        case .allocPointer(let kind, let value):
            return "allocPointer|\(LilaStableFingerprint.encode(kind))|\(encodeExpr(value, exprTypes: exprTypes))"
        case .convertPointer(let kind, let expr):
            return "convertPointer|\(LilaStableFingerprint.encode(kind))|\(encodeExpr(expr, exprTypes: exprTypes))"
        case .createInvocation(let functionName, let args, let movedVars, let defaultArgIndices):
            return [
                "createInvocation",
                string(functionName),
                list(args, encode: { encodeExpr($0, exprTypes: exprTypes) }),
                LilaStableFingerprint.encode(movedVars),
                list(defaultArgIndices, encode: { String($0) }),
            ].joined(separator: "|")
        case .tryExpr(let inner, let targetResultType):
            return "tryExpr|\(encodeExpr(inner, exprTypes: exprTypes))|\(targetResultType.map(string) ?? "nil")"
        case .loweredClosure(let name, let annotations, let captures, let params, let returnType, let body):
            return [
                "loweredClosure",
                string(name),
                LilaStableFingerprint.encode(annotations),
                list(captures) { cap in
                    [
                        string(cap.name),
                        string(cap.type.mangledName),
                        encodeExpr(cap.initExpr, exprTypes: exprTypes),
                        string(cap.isOwnedMove ? "move" : "borrow"),
                    ].joined(separator: "|")
                },
                list(params, encode: encodeParam),
                string(returnType.mangledName),
                list(body, encode: { encodeStatement($0, exprTypes: exprTypes) }),
            ].joined(separator: "|")
        case .optionalTake(let target, let unionType):
            return "optionalTake|\(encodeExpr(target, exprTypes: exprTypes))|\(string(unionType.mangledName))"
        }
    }
}

private extension LilaArgMarker {
    var description: String {
        switch self {
        case .none: return "none"
        case .take: return "take"
        case .mut: return "mut"
        }
    }
}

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
            case .variable(let name), .functionRef(let name):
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
        case .buffer(let elem), .channelHandle(let elem), .pointer(_, let elem), .localComposite(let elem):
            collectType(elem, into: &refs)
        case .associated(let base, _):
            collectType(base, into: &refs)
        case .function(let params, let returnType, _):
            for p in params { collectType(p, into: &refs) }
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
