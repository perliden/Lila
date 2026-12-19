// ModuleReachabilityAndSort.swift
//
// Qualified path walking, canonical reference collection for stdlib reachability
// pruning, and module-level constant topological sorting for `LilaModuleSystem`.

import Foundation

private enum ConstantVisitState {
    case visiting
    case visited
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
             .generic, .buffer, .pointer, .function, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred:
            return nil
        }
    }

    static func extractDottedExprChain(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .variable(let n):
            return [n]
        case .memberAccess(let target, let member):
            guard let prefix = extractDottedExprChain(target) else { return nil }
            return prefix + [member]
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
             .call, .genericCall, .methodCall, .callValue, .functionRef,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake:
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

    private static func collectCanonicalRefs(in type: LilaType, into refs: inout Set<String>) {
        switch type {
        case .custom(let n):
            refs.insert(n)
        case .generic(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .pointer(_, let p):
            collectCanonicalRefs(in: p, into: &refs)
        case .buffer(let e):
            collectCanonicalRefs(in: e, into: &refs)
        case .associated(let b, _):
            collectCanonicalRefs(in: b, into: &refs)
        case .function(let ps, let r, _, _):
            for p in ps { collectCanonicalRefs(in: p, into: &refs) }
            collectCanonicalRefs(in: r, into: &refs)
        case .invocation(let r, _, _), .threadHandle(let r):
            collectCanonicalRefs(in: r, into: &refs)
        case .localComposite(let inner):
            collectCanonicalRefs(in: inner, into: &refs)
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .constant, .reflectDescriptor, .inferred:
            break
        }
    }

    private static func collectCanonicalRefs(in ts: LilaTypespecExpr, into refs: inout Set<String>) {
        switch ts {
        case .named(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .behavioral(let members):
            for m in members {
                switch m {
                case .associatedType(_, let c):
                    if let c { collectCanonicalRefs(in: c, into: &refs) }
                case .field(_, _, let t):
                    collectCanonicalRefs(in: t, into: &refs)
                case .method(_, _, _, let ps, let r), .operatorReq(_, _, let ps, let r):
                    for p in ps { collectCanonicalRefs(in: p.type, into: &refs) }
                    collectCanonicalRefs(in: r, into: &refs)
                }
            }
        case .intersection(let l, let r), .union(let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        }
    }

    private static func collectCanonicalRefs(in pattern: LilaPattern, into refs: inout Set<String>) {
        switch pattern {
        case .variant(let tn, _, let subs):
            if let tn { refs.insert(tn) }
            for s in subs { collectCanonicalRefs(in: s, into: &refs) }
        case .wildcard, .identifier, .binding, .mutableBinding,
             .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private static func collectCanonicalRefs(in expr: LilaExpr, into refs: inout Set<String>) {
        switch expr {
        case .variable(let n), .functionRef(let n):
            refs.insert(n)
        case .call(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .genericCall(let n, let tArgs, let args):
            refs.insert(n)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .qualifiedVariant(let tn, let tArgs, _, let args):
            refs.insert(tn)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .variantCandidates(let us, _, let args):
            for u in us { refs.insert(u) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .constructUnion(let t, _, let args):
            refs.insert(t)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .constructObjectDirect(let t, let fields):
            refs.insert(t)
            for f in fields { collectCanonicalRefs(in: f.expr, into: &refs) }
        case .numericConvert(let t, let e):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .unary(_, let e), .comptimeExpr(let e), .compileError(let e),
             .take(let e), .mutBorrow(let e), .allocPointer(_, let e), .convertPointer(_, let e),
             .invocation(let e), .tryExpr(let e, _):
            collectCanonicalRefs(in: e, into: &refs)
        case .optionalTake(let target, let unionType):
            collectCanonicalRefs(in: target, into: &refs)
            collectCanonicalRefs(in: unionType, into: &refs)
        case .binary(_, let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        case .memberAccess(let t, _):
            collectCanonicalRefs(in: t, into: &refs)
        case .methodCall(let t, _, let args):
            collectCanonicalRefs(in: t, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectCanonicalRefs(in: c, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems):
            refs.insert(LilaStdlibNames.array)
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .constructBuffer(let elems, _):
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
        case .rangeExpr(let s, let e, let isInclusive):
            refs.insert(isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range)
            collectCanonicalRefs(in: s, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            refs.insert(LilaStdlibNames.slice)
            collectCanonicalRefs(in: t, into: &refs)
            if let s { collectCanonicalRefs(in: s, into: &refs) }
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .intrinsicCall(_, let tArgs, let args):
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .reflectCall(_, let targetType, let args):
            refs.insert(LilaStdlibNames.array)
            if let targetType { collectCanonicalRefs(in: targetType, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.insert(fnName)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .closureExpr(_, _, let params, let ret, _, let body):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .loweredClosure(_, _, let captures, let params, let ret, let body):
            for c in captures {
                collectCanonicalRefs(in: c.type, into: &refs)
                collectCanonicalRefs(in: c.initExpr, into: &refs)
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef:
            break
        }
    }

    private static func collectTypeParamRefs(_ typeParams: [LilaTypeParam], into refs: inout Set<String>) {
        for p in typeParams {
            if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
            if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
        }
    }

    private static func collectConformanceRefs(_ conformances: [LilaTypespecRef], into refs: inout Set<String>) {
        for c in conformances {
            refs.insert(c.name)
            for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
        }
    }

    private static func collectCallableRefs(
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        into refs: inout Set<String>
    ) {
        for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
        collectCanonicalRefs(in: returnType, into: &refs)
        for s in body { collectCanonicalRefs(in: s, into: &refs) }
        for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
    }

    private static func collectStructDeclRefs(
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?,
        into refs: inout Set<String>
    ) {
        collectTypeParamRefs(typeParams, into: &refs)
        collectConformanceRefs(conformances, into: &refs)
        for f in fields { collectCanonicalRefs(in: f.type, into: &refs) }
        if let deinitBody { for s in deinitBody { collectCanonicalRefs(in: s, into: &refs) } }
    }

    private static func collectUnionDeclRefs(
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        into refs: inout Set<String>
    ) {
        collectTypeParamRefs(typeParams, into: &refs)
        collectConformanceRefs(conformances, into: &refs)
        for v in variants {
            for f in v.fields { collectCanonicalRefs(in: f.type, into: &refs) }
        }
        for a in associatedTypes { collectCanonicalRefs(in: a.type, into: &refs) }
        for m in methods {
            collectCallableRefs(params: m.params, returnType: m.returnType, body: m.body, whereDecls: m.whereDecls, into: &refs)
        }
        for o in operators {
            collectCallableRefs(params: o.params, returnType: o.returnType, body: o.body, whereDecls: o.whereDecls, into: &refs)
        }
    }

    private static func collectObjectDeclRefs(
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt],
        into refs: inout Set<String>
    ) {
        for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        collectTypeParamRefs(typeParams, into: &refs)
        collectConformanceRefs(conformances, into: &refs)
        for a in associatedTypes { collectCanonicalRefs(in: a.type, into: &refs) }
        for f in fields {
            collectCanonicalRefs(in: f.type, into: &refs)
            if let d = f.defaultValue { collectCanonicalRefs(in: d, into: &refs) }
        }
        if let initializer {
            for p in initializer.params { collectCanonicalRefs(in: p.type, into: &refs) }
            for s in initializer.body { collectCanonicalRefs(in: s, into: &refs) }
            for s in initializer.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        }
        if let deinitDecl {
            for s in deinitDecl.body { collectCanonicalRefs(in: s, into: &refs) }
            for s in deinitDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        }
        for m in methods {
            collectCallableRefs(params: m.params, returnType: m.returnType, body: m.body, whereDecls: m.whereDecls, into: &refs)
        }
        for o in operators {
            collectCallableRefs(params: o.params, returnType: o.returnType, body: o.body, whereDecls: o.whereDecls, into: &refs)
        }
    }

    static func collectCanonicalRefs(in stmt: LilaStmt, into refs: inout Set<String>) {
        switch stmt {
        case .letDecl(_, _, let t, let v), .varDecl(_, let t, let v):
            if let t { collectCanonicalRefs(in: t, into: &refs) }
            collectCanonicalRefs(in: v, into: &refs)
        case .assignment(_, let v):
            collectCanonicalRefs(in: v, into: &refs)
        case .memberAssignment(let t, _, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .subscriptAssignment(let t, let i, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .ifElse(let c, let t, let e, _):
            collectCanonicalRefs(in: c, into: &refs)
            for s in t { collectCanonicalRefs(in: s, into: &refs) }
            if let e { for s in e { collectCanonicalRefs(in: s, into: &refs) } }
        case .whileLoop(let c, let b):
            collectCanonicalRefs(in: c, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forLoop(_, let st, let en, let b), .forRangeLoop(_, let st, let en, _, let b):
            collectCanonicalRefs(in: st, into: &refs)
            collectCanonicalRefs(in: en, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forEachLoop(_, _, let coll, let b):
            collectCanonicalRefs(in: coll, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .returnStmt(let e):
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .matchStmt(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.body { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .funcDecl(_, _, _, _, let tp, let params, let ret, _, let body, let whereDecls):
            collectTypeParamRefs(tp, into: &refs)
            collectCallableRefs(params: params, returnType: ret, body: body, whereDecls: whereDecls, into: &refs)
        case .structDecl(_, _, _, let tp, let conf, let fields, let deinitBody):
            collectStructDeclRefs(typeParams: tp, conformances: conf, fields: fields, deinitBody: deinitBody, into: &refs)
        case .unionDecl(_, _, _, let tp, let conf, let variants, let assoc, let methods, let ops):
            collectUnionDeclRefs(typeParams: tp, conformances: conf, variants: variants, associatedTypes: assoc, methods: methods, operators: ops, into: &refs)
        case .objectDecl(_, _, _, _, _, _, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            collectObjectDeclRefs(typeParams: tp, conformances: conf, associatedTypes: assoc, fields: fields, initializer: initDecl, deinitDecl: deinitDecl, methods: methods, operators: ops, whereDecls: whereDecls, into: &refs)
        case .newtypeDecl(_, _, let u, let conf):
            collectCanonicalRefs(in: u, into: &refs)
            collectConformanceRefs(conf, into: &refs)
        case .aliasDecl(_, _, let target):
            refs.insert(target)
        case .aliasTypeDecl(_, _, let targetType):
            collectCanonicalRefs(in: targetType, into: &refs)
        case .genericAliasDecl(_, _, let tp, let targetType):
            collectTypeParamRefs(tp, into: &refs)
            collectCanonicalRefs(in: targetType, into: &refs)
        case .typespecDecl(_, _, _, let tp, let permitted, let body):
            collectTypeParamRefs(tp, into: &refs)
            if let permitted { for p in permitted { refs.insert(p) } }
            if let body { collectCanonicalRefs(in: body, into: &refs) }
        case .comptimeBlock(let body), .block(let body):
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .closureDecl(_, _, _, let params, let ret, _, let body, let whereDecls):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .stmtWithWhere(let innerStmt, let whereDecls):
            collectCanonicalRefs(in: innerStmt, into: &refs)
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .documented(_, let innerStmt):
            collectCanonicalRefs(in: innerStmt, into: &refs)
        case .moduleDecl(_, _, let body, _):
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .expr(let e):
            collectCanonicalRefs(in: e, into: &refs)
        case .strictnessDirective, .moduleHeader, .openDecl, .breakStmt, .continueStmt:
            break
        }
    }

    // MARK: - Module Constant Dependency Graph & Topological Sort

    static func collectExprReferences(
        in stmts: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        var nominalDecls: [(name: String, refs: (vars: Set<String>, calls: Set<String>))] = []
        for stmt in stmts {
            if let nominal = collectNominalDeclarationReferences(in: stmt) {
                nominalDecls.append(nominal)
            } else {
                collectExprReference(in: stmt, into: &refs)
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
                where refs.vars.contains(nominal.name) || refs.calls.contains(nominal.name)
            {
                let beforeVars = refs.vars.count
                let beforeCalls = refs.calls.count
                refs.vars.formUnion(nominal.refs.vars)
                refs.calls.formUnion(nominal.refs.calls)
                if refs.vars.count != beforeVars || refs.calls.count != beforeCalls {
                    changed = true
                }
            }
        }
    }

    private static func collectCallableBodyReferences(
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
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
        switch stmt.unwrappingDoc.stmt {
        case .structDecl(_, _, let declName, _, _, _, let deinitBody):
            name = declName
            if let deinitBody {
                collectExprReferences(in: deinitBody, into: &refs)
            }
        case .unionDecl(_, _, let declName, _, _, _, _, let methods, let operators):
            name = declName
            for m in methods {
                collectCallableBodyReferences(body: m.body, whereDecls: m.whereDecls, into: &refs)
            }
            for op in operators {
                collectCallableBodyReferences(body: op.body, whereDecls: op.whereDecls, into: &refs)
            }
        case .objectDecl(_, _, _, _, _, let declName, _, _, _, let fields,
                         let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            name = declName
            for f in fields {
                if let defaultValue = f.defaultValue {
                    collectExprReferences(defaultValue, into: &refs)
                }
            }
            if let initializer {
                collectCallableBodyReferences(body: initializer.body, whereDecls: initializer.whereDecls, into: &refs)
            }
            if let deinitDecl {
                collectCallableBodyReferences(body: deinitDecl.body, whereDecls: deinitDecl.whereDecls, into: &refs)
            }
            for m in methods {
                collectCallableBodyReferences(body: m.body, whereDecls: m.whereDecls, into: &refs)
            }
            for op in operators {
                collectCallableBodyReferences(body: op.body, whereDecls: op.whereDecls, into: &refs)
            }
            collectExprReferences(in: whereDecls, into: &refs)
        case .letDecl, .varDecl, .assignment, .memberAssignment, .subscriptAssignment,
             .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop, .returnStmt,
             .matchStmt, .funcDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl,
             .genericAliasDecl, .typespecDecl, .comptimeBlock, .block, .closureDecl,
             .stmtWithWhere, .moduleDecl, .expr, .strictnessDirective, .moduleHeader,
             .openDecl, .breakStmt, .continueStmt, .documented:
            return nil
        }
        return (name, refs)
    }

    private static func collectExprReference(
        in stmt: LilaStmt,
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        switch stmt {
        case .letDecl(_, _, _, let val), .varDecl(_, _, let val), .assignment(_, let val):
            collectExprReferences(val, into: &refs)
        case .memberAssignment(let t, _, let v):
            collectExprReferences(t, into: &refs)
            collectExprReferences(v, into: &refs)
        case .subscriptAssignment(let t, let i, let v):
            collectExprReferences(t, into: &refs)
            collectExprReferences(i, into: &refs)
            collectExprReferences(v, into: &refs)
        case .ifElse(let cond, let thenB, let elseB, _):
            collectExprReferences(cond, into: &refs)
            collectExprReferences(in: thenB, into: &refs)
            if let elseB { collectExprReferences(in: elseB, into: &refs) }
        case .whileLoop(let cond, let body):
            collectExprReferences(cond, into: &refs)
            collectExprReferences(in: body, into: &refs)
        case .forLoop(_, let s, let e, let body), .forRangeLoop(_, let s, let e, _, let body):
            collectExprReferences(s, into: &refs)
            collectExprReferences(e, into: &refs)
            collectExprReferences(in: body, into: &refs)
        case .forEachLoop(_, _, let c, let body):
            collectExprReferences(c, into: &refs)
            collectExprReferences(in: body, into: &refs)
        case .returnStmt(let expr):
            if let expr { collectExprReferences(expr, into: &refs) }
        case .matchStmt(let sub, let arms):
            collectExprReferences(sub, into: &refs)
            for arm in arms {
                if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                collectExprReferences(in: arm.body, into: &refs)
            }
        case .funcDecl(_, _, _, _, _, _, _, _, let body, let whereDecls):
            collectExprReferences(in: body, into: &refs)
            collectExprReferences(in: whereDecls, into: &refs)
        case .comptimeBlock(let body), .block(let body):
            collectExprReferences(in: body, into: &refs)
        case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
            collectExprReferences(in: body, into: &refs)
            collectExprReferences(in: whereDecls, into: &refs)
        case .stmtWithWhere(let innerStmt, let whereDecls):
            collectExprReference(in: innerStmt, into: &refs)
            collectExprReferences(in: whereDecls, into: &refs)
        case .documented(_, let innerStmt):
            collectExprReference(in: innerStmt, into: &refs)
        case .moduleDecl(_, _, let body, _):
            collectExprReferences(in: body, into: &refs)
        case .expr(let e):
            collectExprReferences(e, into: &refs)
        case .strictnessDirective, .moduleHeader, .openDecl, .breakStmt, .continueStmt,
             .structDecl, .unionDecl, .objectDecl, .newtypeDecl,
             .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            // Nested nominal declarations are handled by
            // `collectNominalDeclarationReferences` so their member bodies are
            // attributed to the nominal itself rather than unconditionally to
            // the enclosing function.
            break
        }
    }

    private static func collectExprReferences(
        _ expr: LilaExpr,
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        switch expr {
        case .variable(let name):
            refs.vars.insert(name)
        case .functionRef(let name):
            refs.calls.insert(name)
        case .call(let name, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .genericCall(let name, _, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .numericConvert(_, let e), .unary(_, let e), .comptimeExpr(let e),
             .compileError(let e), .take(let e), .mutBorrow(let e), .allocPointer(_, let e),
             .convertPointer(_, let e), .invocation(let e), .tryExpr(let e, _),
             .optionalTake(let e, _):
            collectExprReferences(e, into: &refs)
        case .binary(_, let l, let r):
            collectExprReferences(l, into: &refs)
            collectExprReferences(r, into: &refs)
        case .memberAccess(let t, _):
            collectExprReferences(t, into: &refs)
        case .methodCall(let t, _, let args):
            collectExprReferences(t, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectExprReferences(c, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .qualifiedVariant(let typeName, _, _, let args):
            refs.vars.insert(typeName)
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .variantCandidates(let unionNames, _, let args):
            for unionName in unionNames { refs.vars.insert(unionName) }
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .constructUnion(let typeName, _, let args):
            refs.vars.insert(typeName)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems), .constructBuffer(let elems, _):
            for e in elems { collectExprReferences(e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectExprReferences(t, into: &refs)
            collectExprReferences(i, into: &refs)
        case .rangeExpr(let s, let e, _):
            collectExprReferences(s, into: &refs)
            collectExprReferences(e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            collectExprReferences(t, into: &refs)
            if let s { collectExprReferences(s, into: &refs) }
            if let e { collectExprReferences(e, into: &refs) }
        case .intrinsicCall(_, _, let args), .reflectCall(_, _, let args):
            for a in args { collectExprReferences(a, into: &refs) }
        case .constructObjectDirect(let typeName, let fields):
            refs.vars.insert(typeName)
            for f in fields { collectExprReferences(f.expr, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.calls.insert(fnName)
            for a in args { collectExprReferences(a, into: &refs) }
        case .closureExpr(_, _, _, _, _, let body):
            collectExprReferences(in: body, into: &refs)
        case .loweredClosure(_, _, let captures, _, _, let body):
            for c in captures { collectExprReferences(c.initExpr, into: &refs) }
            collectExprReferences(in: body, into: &refs)
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef:
            break
        }
    }

    static func sortModuleConstants(
        _ consts: [(canonicalName: String, stmt: LilaStmt)],
        funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)],
        nominalReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)] = [:]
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
            collectExprReferences(val, into: &refs)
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
