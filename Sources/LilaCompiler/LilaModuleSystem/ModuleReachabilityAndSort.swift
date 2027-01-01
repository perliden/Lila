// ModuleReachabilityAndSort.swift
//
// Qualified path walking, canonical reference collection for stdlib reachability
// pruning, and module-level constant topological sorting for `LilaModuleSystem`.

import Foundation

private enum ConstantVisitState {
    case visiting
    case visited
}

/// Dictionary-like reference table that overlays per-compile user entries on
/// top of a shared frozen stdlib reference map without copying it.
struct LilaReferenceTable: Sendable {
    private let base: [String: LilaCachedReferenceSets]?
    private var delta: [String: LilaCachedReferenceSets] = [:]

    init(base: [String: LilaCachedReferenceSets]? = nil) {
        self.base = base
    }

    var materialized: [String: LilaCachedReferenceSets] {
        var result = base ?? [:]
        for (key, value) in delta {
            result[key] = value
        }
        return result
    }

    subscript(key: String) -> (vars: Set<String>, calls: Set<String>)? {
        get {
            if let refs = delta[key] { return (refs.vars, refs.calls) }
            if let refs = base?[key] { return (refs.vars, refs.calls) }
            return nil
        }
        set {
            if let newValue {
                delta[key] = LilaCachedReferenceSets(vars: newValue.vars, calls: newValue.calls)
            } else {
                delta.removeValue(forKey: key)
            }
        }
    }
}

/// Collects every canonical name referenced by a statement (and its descendants)
/// via the shared `LilaASTVisitor` traversal. Node-local types, typespecs,
/// patterns, and synthetic stdlib references are handled in the hooks;
/// statement/expression children are walked by `walkChildren`.
private struct CanonicalRefVisitor: LilaASTVisitor {
    private(set) var refs = Set<String>()

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        switch stmt {
        case .strictnessDirective, .moduleHeader, .openDecl, .documented, .allowWarnings, .moduleDecl,
             .assignment, .memberAssignment, .subscriptAssignment,
             .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop,
             .returnStmt, .block, .comptimeBlock, .stmtWithWhere, .expr,
             .breakStmt, .continueStmt:
            break
        case .letDecl(_, _, let type, _), .varDecl(_, let type, _):
            if let type { collectType(type) }
        case .letDestructure(_, let pattern, let type, _):
            collectPattern(pattern)
            if let type { collectType(type) }
        case .forEachPatternLoop(let pattern, _, _, _):
            collectPattern(pattern)
        case .funcDecl(_, _, _, _, let typeParams, let params, let returnType, _, _, _):
            collectTypeParams(typeParams)
            collectParams(params)
            collectType(returnType)
        case .matchStmt(_, let arms):
            for arm in arms { collectPattern(arm.pattern) }
        case .comptimeIf, .comptimeMatch:
            return false
        case .structDecl(_, _, _, let typeParams, let conformances, let fields, _):
            collectTypeParams(typeParams)
            collectConformances(conformances)
            for field in fields { collectType(field.type) }
        case .unionDecl(_, _, _, let typeParams, let conformances, let variants,
                        let associatedTypes, let methods, let operators):
            collectTypeParams(typeParams)
            collectConformances(conformances)
            for variant in variants {
                for field in variant.fields { collectType(field.type) }
            }
            for associatedType in associatedTypes { collectType(associatedType.type) }
            for method in methods {
                collectParams(method.params)
                collectType(method.returnType)
            }
            for operatorDecl in operators {
                collectParams(operatorDecl.params)
                collectType(operatorDecl.returnType)
            }
        case .objectDecl(_, _, _, _, _, _, let typeParams, let conformances,
                         let associatedTypes, let fields, let initializer, _,
                         let methods, let operators, _):
            collectTypeParams(typeParams)
            collectConformances(conformances)
            for associatedType in associatedTypes { collectType(associatedType.type) }
            for field in fields { collectType(field.type) }
            if let initializer { collectParams(initializer.params) }
            for method in methods {
                collectParams(method.params)
                collectType(method.returnType)
            }
            for operatorDecl in operators {
                collectParams(operatorDecl.params)
                collectType(operatorDecl.returnType)
            }
        case .newtypeDecl(_, _, let underlyingType, let conformances):
            collectType(underlyingType)
            collectConformances(conformances)
        case .aliasDecl(_, _, let target):
            refs.insert(target)
        case .aliasTypeDecl(_, _, let targetType):
            collectType(targetType)
        case .genericAliasDecl(_, _, let typeParams, let targetType):
            collectTypeParams(typeParams)
            collectType(targetType)
        case .typespecDecl(_, _, _, let typeParams, let permittedTypes, let body):
            collectTypeParams(typeParams)
            if let permittedTypes {
                for permittedType in permittedTypes { refs.insert(permittedType) }
            }
            if let body { collectTypespec(body) }
        case .closureDecl(_, _, _, let params, let returnType, _, _, _):
            collectParams(params)
            if let returnType { collectType(returnType) }
        }
        return true
    }

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        switch expr {
        case .variable(let name), .functionRef(let name):
            refs.insert(name)
        case .methodReference:
            break
        case .call(let name, _):
            refs.insert(name)
        case .genericCall(let name, let typeArgs, _):
            refs.insert(name)
            for typeArg in typeArgs { collectType(typeArg) }
        case .qualifiedVariant(let typeName, let typeArgs, _, _):
            refs.insert(typeName)
            for typeArg in typeArgs { collectType(typeArg) }
        case .qualifiedGenericCall(let typeName, let typeArgs, _, let methodTypeArgs, _):
            refs.insert(typeName)
            for typeArg in typeArgs { collectType(typeArg) }
            for typeArg in methodTypeArgs { collectType(typeArg) }
        case .genericMethodCall(_, _, let typeArgs, _):
            for typeArg in typeArgs { collectType(typeArg) }
        case .variantCandidates(let unionNames, _, _):
            for unionName in unionNames { refs.insert(unionName) }
        case .constructUnion(let typeName, _, _):
            refs.insert(typeName)
        case .constructObjectDirect(let typeName, _):
            refs.insert(typeName)
        case .numericConvert(let target, _):
            collectType(target)
        case .optionalTake(_, let unionType):
            collectType(unionType)
        case .arrayLiteral, .unopenedArrayLiteral:
            refs.insert(LilaStdlibNames.array)
        case .rangeExpr(_, _, let isInclusive):
            refs.insert(isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range)
        case .rangeSlice:
            refs.insert(LilaStdlibNames.slice)
        case .intrinsicCall(_, let typeArgs, _):
            for typeArg in typeArgs { collectType(typeArg) }
        case .reflectCall(_, let targetType, _):
            refs.insert(LilaStdlibNames.array)
            if let targetType { collectType(targetType) }
        case .createInvocation(let functionName, _, _, _):
            refs.insert(functionName)
        case .closureExpr(_, _, let params, let returnType, _, _):
            collectParams(params)
            if let returnType { collectType(returnType) }
        case .loweredClosure(_, _, let captures, let params, let returnType, _):
            for capture in captures { collectType(capture.type) }
            collectParams(params)
            collectType(returnType)
        case .methodCall(_, let method, _):
            switch method {
            case "unwrapOrElse":
                refs.insert("std.optional.unwrapOrElse")
                refs.insert("std.result.unwrapOrElse")
            case "orElse":
                refs.insert("std.optional.orElse")
            case "filter":
                refs.insert("std.optional.filter")
            default:
                break
            }
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef, .unary, .binary, .memberAccess,
             .callValue, .constructBuffer, .subscriptAccess,
             .comptimeExpr, .compileError, .take, .mutBorrow, .allocPointer,
             .convertPointer, .invocation, .tryExpr, .tupleLiteral, .interpolatedString:
            break
        }
        return true
    }

    private mutating func collectType(_ type: LilaType) {
        switch type {
        case .custom(let name):
            refs.insert(name)
        case .generic(let name, let args):
            refs.insert(name)
            for arg in args { collectType(arg) }
        case .pointer(_, let pointee):
            collectType(pointee)
        case .tuple(let elements):
            for element in elements { collectType(element) }
        case .buffer(let element), .moveRoot(let element):
            collectType(element)
        case .channelHandle(let element):
            collectType(element)
        case .pipeControlHandle, .pendingHandle:
            break
        case .associated(let base, _):
            collectType(base)
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            for param in params { collectType(param.type) }
            collectType(returnType)
        case .invocation(let result, _), .threadHandle(let result):
            collectType(result)
        case .localComposite(let inner):
            collectType(inner)
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .constant, .reflectDescriptor, .inferred:
            break
        }
    }

    private mutating func collectTypespec(_ typespec: LilaTypespecExpr) {
        switch typespec {
        case .named(let name, let args):
            refs.insert(name)
            for arg in args { collectType(arg) }
        case .behavioral(let members):
            for member in members {
                switch member {
                case .associatedType(_, let constraint):
                    if let constraint { collectTypespec(constraint) }
                case .field(_, _, let type):
                    collectType(type)
                case .method(_, _, _, _, let typeParams, let params, let returnType, _),
                     .staticMethod(_, _, let typeParams, let params, let returnType, _):
                    collectTypeParams(typeParams)
                    for param in params { collectType(param.type) }
                    collectType(returnType)
                case .operatorReq(_, _, let params, let returnType, _):
                    for param in params { collectType(param.type) }
                    collectType(returnType)
                case .staticConstant(_, let type):
                    collectType(type)
                }
            }
        case .callable(_, _, let params, let returnType):
            for param in params { collectType(param.type) }
            collectType(returnType)
        case .intersection(let lhs, let rhs), .union(let lhs, let rhs):
            collectTypespec(lhs)
            collectTypespec(rhs)
        }
    }

    private mutating func collectPattern(_ pattern: LilaPattern) {
        switch pattern {
        case .variant(let typeName, _, let subpatterns):
            if let typeName { refs.insert(typeName) }
            for subpattern in subpatterns { collectPattern(subpattern) }
        case .tuple(let subpatterns):
            for subpattern in subpatterns { collectPattern(subpattern) }
        case .wildcard, .identifier, .binding, .mutableBinding,
             .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private mutating func collectTypeParams(_ typeParams: [LilaTypeParam]) {
        for param in typeParams {
            if let constraint = param.constraint { collectTypespec(constraint) }
            if let comptimeType = param.comptimeType { collectType(comptimeType) }
        }
    }

    private mutating func collectConformances(_ conformances: [LilaTypespecRef]) {
        for conformance in conformances {
            refs.insert(conformance.name)
            for typeArg in conformance.typeArgs { collectType(typeArg) }
        }
    }

    private mutating func collectParams(_ params: [LilaParam]) {
        for param in params { collectType(param.type) }
    }
}

/// Collects expression references from a statement list, separating `vars` and
/// `calls`. Nominal declaration member bodies are represented as deferred
/// entries handled by the enclosing list's fixed-point propagation; shared
/// `walkChildren` traversal handles ordinary expression and simple statement
/// children, while statement-list boundaries are explicit so nominal
/// attribution keeps its original list-scoped semantics.
private struct ExprReferenceVisitor: LilaASTVisitor {
    private(set) var vars: Set<String>
    private(set) var calls: Set<String>

    init(vars: Set<String> = [], calls: Set<String> = []) {
        self.vars = vars
        self.calls = calls
    }

    mutating func collectStatements(_ stmts: [LilaStmt]) {
        var nominalDecls: [(name: String, refs: (vars: Set<String>, calls: Set<String>))] = []
        for stmt in stmts {
            if let nominal = LilaModuleSystem.collectNominalDeclarationReferences(in: stmt) {
                nominalDecls.append(nominal)
            } else {
                walkStatement(stmt)
            }
        }
        guard !nominalDecls.isEmpty else { return }
        // A nominal declaration only contributes its member dependencies when
        // the enclosing body actually references that nominal; walk to a fixed
        // point so references between sibling nominals propagate.
        var changed = true
        while changed {
            changed = false
            for nominal in nominalDecls
                where vars.contains(nominal.name) || calls.contains(nominal.name)
            {
                let beforeVars = vars.count
                let beforeCalls = calls.count
                vars.formUnion(nominal.refs.vars)
                calls.formUnion(nominal.refs.calls)
                if vars.count != beforeVars || calls.count != beforeCalls {
                    changed = true
                }
            }
        }
    }

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        switch stmt {
        case .strictnessDirective, .moduleHeader, .openDecl, .breakStmt, .continueStmt,
             .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
             .subscriptAssignment, .returnStmt, .documented, .allowWarnings, .expr:
            return true

        case .ifElse(let condition, let thenBranch, let elseBranch, _):
            walkExpression(condition)
            collectStatements(thenBranch)
            if let elseBranch { collectStatements(elseBranch) }
            return false

        case .whileLoop(let condition, let body):
            walkExpression(condition)
            collectStatements(body)
            return false

        case .forLoop(_, let start, let end, let body),
             .forRangeLoop(_, let start, let end, _, let body):
            walkExpression(start)
            walkExpression(end)
            collectStatements(body)
            return false

        case .forEachLoop(_, _, let collection, let body),
             .forEachPatternLoop(_, _, let collection, let body):
            walkExpression(collection)
            collectStatements(body)
            return false

        case .funcDecl(_, _, _, _, _, let params, _, _, let body, let whereDecls):
            for param in params {
                if let defaultValue = param.defaultValue {
                    walkExpression(defaultValue)
                }
            }
            collectStatements(body)
            collectStatements(whereDecls)
            return false

        case .block(let body), .comptimeBlock(let body):
            collectStatements(body)
            return false

        case .matchStmt(let subject, let arms):
            walkExpression(subject)
            for arm in arms {
                if let guardExpr = arm.guardExpr { walkExpression(guardExpr) }
                collectStatements(arm.body)
            }
            return false
        case .comptimeIf, .comptimeMatch:
            return false

        case .closureDecl(_, _, let captures, _, _, _, let body, let whereDecls):
            for cap in captures {
                if case .aliasExpr(_, let initExpr, _) = cap {
                    walkExpression(initExpr)
                }
            }
            collectStatements(body)
            collectStatements(whereDecls)
            return false

        case .stmtWithWhere(let innerStmt, let whereDecls):
            walkStatement(innerStmt)
            collectStatements(whereDecls)
            return false

        case .moduleDecl(_, _, let body, _):
            collectStatements(body)
            return false

        case .structDecl, .unionDecl, .objectDecl, .newtypeDecl,
             .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            // Nested nominal declarations are handled by
            // `collectNominalDeclarationReferences` so their member bodies are
            // attributed to the nominal itself rather than unconditionally to
            // the enclosing function.
            return false
        }
    }

    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
        switch expr {
        case .variable(let name):
            vars.insert(name)
        case .functionRef(let name):
            calls.insert(name)
        case .methodReference:
            break
        case .call(let name, _), .genericCall(let name, _, _):
            calls.insert(name)
        case .createInvocation(let functionName, _, _, _):
            calls.insert(functionName)
        case .qualifiedVariant(let typeName, _, _, _),
             .qualifiedGenericCall(let typeName, _, _, _, _):
            vars.insert(typeName)
        case .variantCandidates(let unionNames, _, _):
            for unionName in unionNames { vars.insert(unionName) }
        case .constructUnion(let typeName, _, _):
            vars.insert(typeName)
        case .constructObjectDirect(let typeName, _):
            vars.insert(typeName)
        case .closureExpr(_, let captures, _, _, _, let body):
            for cap in captures {
                if case .aliasExpr(_, let initExpr, _) = cap {
                    walkExpression(initExpr)
                }
            }
            collectStatements(body)
            return false
        case .loweredClosure(_, _, let captures, _, _, let body):
            for capture in captures {
                walkExpression(capture.initExpr)
            }
            collectStatements(body)
            return false
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
             .memberAccess, .methodCall, .genericMethodCall, .callValue, .arrayLiteral,
             .unopenedArrayLiteral, .subscriptAccess, .rangeExpr, .rangeSlice,
             .intrinsicCall, .constructBuffer, .comptimeExpr, .compileError,
             .reflectCall, .take, .mutBorrow, .allocPointer, .convertPointer,
             .invocation, .tryExpr, .optionalTake, .tupleLiteral, .interpolatedString:
            break
        }
        return true
    }

    private mutating func walkStatement(_ stmt: LilaStmt) {
        // Invariant: `ExprReferenceVisitor` hooks never throw, so `try!` cannot fail.
        try! walk(stmt)
    }

    private mutating func walkExpression(_ expr: LilaExpr) {
        // Invariant: `ExprReferenceVisitor` hooks never throw, so `try!` cannot fail.
        try! walk(expr)
    }
}

extension LilaModuleSystem {
    // MARK: - Qualified Path Helpers

    static func extractDottedCustomChain(_ type: LilaType) -> [String]? {
        switch type {
        case .custom(let n):
            return [n]
        case .associated(let base, let member):
            guard let prefix = extractDottedCustomChain(base) else { return nil }
            return prefix + [member]
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .generic, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
            return nil
        }
    }

    static func extractDottedExprChain(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .variable(let n):
            return [n]
        case .genericMethodCall, .qualifiedGenericCall:
            return nil
        case .memberAccess(let target, let member):
            guard let prefix = extractDottedExprChain(target) else { return nil }
            return prefix + [member]
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
             .call, .genericCall, .methodCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .tupleLiteral,
             .interpolatedString:
            return nil
        }
    }

    private static func modulePathError(_ fullPath: String, asType: Bool) -> LilaCompileError {
        asType ? .moduleUsedAsType(fullPath) : .moduleUsedAsValue(fullPath)
    }

    private static func undefinedPathError(
        _ fullPath: String,
        segment: String,
        node: LilaModuleNode,
        asType: Bool
    ) -> LilaCompileError {
        asType ? .undefinedType(fullPath) : .undefinedMember(type: node.canonicalPrefix, member: segment)
    }

    private static func unresolvedDeclNameError(_ fullPath: String, asType: Bool) -> LilaCompileError {
        asType ? .undefinedType(fullPath) : .undefinedFunction(fullPath)
    }

    static func walkModulePathToDecl(
        _ segments: [String],
        startModule: ModuleID,
        fullPath: String,
        viewerModule: ModuleID,
        viewerFileID: FileID? = nil,
        asType: Bool,
        tree: LilaModuleTree
    ) throws -> (decl: ModuleDeclEntry, remaining: [String]) {
        var curMod = startModule
        for (idx, seg) in segments.enumerated() {
            let node = tree.nodes[curMod]
            if let childID = node.lookupChildModule(seg, viewerFileID: viewerFileID) {
                guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule("\(node.canonicalPrefix).\(seg)")
                }
                if idx == segments.count - 1 {
                    throw modulePathError(fullPath, asType: asType)
                }
                curMod = childID
            } else if let decl = node.lookupDecl(seg, viewerFileID: viewerFileID) {
                guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                }
                return (decl, Array(segments.dropFirst(idx + 1)))
            } else {
                throw undefinedPathError(fullPath, segment: seg, node: node, asType: asType)
            }
        }
        throw modulePathError(fullPath, asType: asType)
    }

    static func resolveDottedDeclName(
        _ parts: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        asType: Bool,
        ignoreValueLocals: Bool,
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker? = nil
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        let fullPath = parts.joined(separator: ".")
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: ignoreValueLocals, tree: tree, openTracker: openTracker) else {
            throw unresolvedDeclNameError(fullPath, asType: asType)
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: fullPath,
            viewerModule: moduleID,
            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
            asType: asType,
            tree: tree
        )
        guard remaining.isEmpty else {
            throw unresolvedDeclNameError(fullPath, asType: asType)
        }
        return decl.canonicalName
    }

    // MARK: - Reachability Pruning Helpers

    static func collectCanonicalRefs(in stmt: LilaStmt, into refs: inout Set<String>) {
        var visitor = CanonicalRefVisitor()
        // Invariant: `CanonicalRefVisitor` hooks never throw, so `try!` cannot fail.
        try! visitor.walk(stmt)
        refs.formUnion(visitor.refs)
    }

    // MARK: - Module Constant Dependency Graph & Topological Sort

    static func collectExprReferences(
        in stmts: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        var visitor = ExprReferenceVisitor(vars: refs.vars, calls: refs.calls)
        visitor.collectStatements(stmts)
        refs.vars = visitor.vars
        refs.calls = visitor.calls
    }

    private static func collectExpressionReferences(
        _ expr: LilaExpr,
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        var visitor = ExprReferenceVisitor(vars: refs.vars, calls: refs.calls)
        // Invariant: `ExprReferenceVisitor` hooks never throw, so `try!` cannot fail.
        try! visitor.walk(expr)
        refs.vars = visitor.vars
        refs.calls = visitor.calls
    }

    private static func collectParamDefaultReferences(
        _ params: [LilaParam],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        for param in params {
            if let defaultValue = param.defaultValue {
                collectExpressionReferences(defaultValue, into: &refs)
            }
        }
    }

    private static func collectCallableBodyReferences(
        params: [LilaParam] = [],
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        collectParamDefaultReferences(params, into: &refs)
        collectExprReferences(in: body, into: &refs)
        collectExprReferences(in: whereDecls, into: &refs)
    }

    /// Collects the expressions owned by a nested nominal declaration's members
    /// (field defaults, initializers, deinit, methods, operators, and where blocks).
    static func collectNominalDeclarationReferences(
        in stmt: LilaStmt
    ) -> (name: String, refs: (vars: Set<String>, calls: Set<String>))? {
        var refs = (vars: Set<String>(), calls: Set<String>())
        let name: String
        switch stmt.unwrappingDocAndAllow.stmt {
        case .structDecl(_, _, let declName, _, _, _, let deinitBody):
            name = declName
            if let deinitBody {
                collectExprReferences(in: deinitBody, into: &refs)
            }
        case .unionDecl(_, _, let declName, _, _, _, _, let methods, let operators):
            name = declName
            for m in methods {
                collectCallableBodyReferences(params: m.params, body: m.body, whereDecls: m.whereDecls, into: &refs)
            }
            for op in operators {
                collectCallableBodyReferences(body: op.body, whereDecls: op.whereDecls, into: &refs)
            }
        case .objectDecl(_, _, _, _, _, let declName, _, _, _, let fields,
                         let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            name = declName
            for f in fields {
                if let defaultValue = f.defaultValue {
                    collectExpressionReferences(defaultValue, into: &refs)
                }
            }
            if let initializer {
                collectCallableBodyReferences(params: initializer.params, body: initializer.body, whereDecls: initializer.whereDecls, into: &refs)
            }
            if let deinitDecl {
                collectCallableBodyReferences(body: deinitDecl.body, whereDecls: deinitDecl.whereDecls, into: &refs)
            }
            for m in methods {
                collectCallableBodyReferences(params: m.params, body: m.body, whereDecls: m.whereDecls, into: &refs)
            }
            for op in operators {
                collectCallableBodyReferences(body: op.body, whereDecls: op.whereDecls, into: &refs)
            }
            collectExprReferences(in: whereDecls, into: &refs)
        case .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment, .subscriptAssignment,
             .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .returnStmt,
             .matchStmt, .funcDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl,
             .genericAliasDecl, .typespecDecl, .comptimeBlock, .comptimeIf, .comptimeMatch, .block, .closureDecl,
             .stmtWithWhere, .moduleDecl, .expr, .strictnessDirective, .moduleHeader,
             .openDecl, .breakStmt, .continueStmt, .documented, .allowWarnings:
            return nil
        }
        return (name, refs)
    }

    static func sortModuleConstants(
        _ consts: [(canonicalName: String, stmt: LilaStmt)],
        funcReferencesByCanonical: LilaReferenceTable,
        nominalReferencesByCanonical: LilaReferenceTable = LilaReferenceTable()
    ) throws -> [LilaStmt] {
        guard !consts.isEmpty else { return [] }
        let constSet = Set(consts.map(\.canonicalName))
        let stmtByName = Dictionary(uniqueKeysWithValues: consts.map { ($0.canonicalName, $0.stmt) })

        // Cache transitive constant deps per callable. The iterative worklist
        // keeps cyclic call graphs complete (a recursive DFS could cache a
        // partial result for a function whose callee was still on the stack).
        var funcCache: [String: Set<String>] = [:]
        func transitiveConstDeps(ofFunc fnName: String) -> Set<String> {
            if let cached = funcCache[fnName] { return cached }
            var deps = Set<String>()
            var visited = Set<String>()
            var worklist = [fnName]
            while let current = worklist.popLast() {
                guard visited.insert(current).inserted else { continue }
                if let cached = funcCache[current] {
                    deps.formUnion(cached)
                    continue
                }
                guard funcReferencesByCanonical[current] != nil || nominalReferencesByCanonical[current] != nil else {
                    continue
                }
                func includeReferences(_ refs: (vars: Set<String>, calls: Set<String>)) {
                    deps.formUnion(refs.vars.intersection(constSet))
                    for callee in refs.calls where !visited.contains(callee) {
                        worklist.append(callee)
                    }
                    for varName in refs.vars
                        where nominalReferencesByCanonical[varName] != nil && !visited.contains(varName)
                    {
                        worklist.append(varName)
                    }
                }
                if let refs = funcReferencesByCanonical[current] {
                    includeReferences(refs)
                }
                if let refs = nominalReferencesByCanonical[current] {
                    includeReferences(refs)
                }
            }
            funcCache[fnName] = deps
            return deps
        }

        var directDeps: [String: [String]] = [:]
        for (name, stmt) in consts {
            guard case .letDecl(_, _, _, let val) = stmt else { continue }
            var refs = (vars: Set<String>(), calls: Set<String>())
            collectExpressionReferences(val, into: &refs)
            var deps = refs.vars.intersection(constSet)
            var followNames = refs.calls
            for varName in refs.vars where nominalReferencesByCanonical[varName] != nil {
                followNames.insert(varName)
            }
            for fnName in followNames {
                if constSet.contains(fnName) {
                    deps.insert(fnName)
                }
                deps.formUnion(transitiveConstDeps(ofFunc: fnName))
            }
            directDeps[name] = deps.sorted()
        }

        var state: [String: ConstantVisitState] = [:]
        var stack: [String] = []
        var sorted: [LilaStmt] = []

        func dfs(_ name: String) throws {
            switch state[name] {
            case .some(.visited):
                return
            case .some(.visiting):
                if let idx = stack.firstIndex(of: name) {
                    throw LilaCompileError.circularConstant(Array(stack[idx...]) + [name])
                }
                throw LilaCompileError.circularConstant([name, name])
            case .none:
                state[name] = .visiting
                stack.append(name)
                for dep in directDeps[name] ?? [] {
                    try dfs(dep)
                }
                stack.removeLast()
                state[name] = .visited
                if let stmt = stmtByName[name] {
                    sorted.append(stmt)
                }
            }
        }

        for (name, _) in consts {
            try dfs(name)
        }
        return sorted
    }
}
