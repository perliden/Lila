// ModuleReachabilityAndSort.swift
//
// Qualified path walking, canonical reference collection for stdlib reachability
// pruning, and module-level constant topological sorting for `LilaModuleSystem`.

import Foundation

extension LilaModuleSystem {
    // MARK: - Qualified Path Helpers

    static func extractDottedCustomChain(_ type: LilaType) -> [String]? {
        switch type {
        case .custom(let n):
            return [n]
        case .associated(let base, let member):
            guard let prefix = extractDottedCustomChain(base) else { return nil }
            return prefix + [member]
        default:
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
        default:
            return nil
        }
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
        for idx in 0..<segments.count {
            let seg = segments[idx]
            let node = tree.nodes[curMod]
            if let childID = node.lookupChildModule(seg, viewerFileID: viewerFileID) {
                guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule("\(node.canonicalPrefix).\(seg)")
                }
                if idx == segments.count - 1 {
                    if asType {
                        throw LilaCompileError.moduleUsedAsType(fullPath)
                    } else {
                        throw LilaCompileError.moduleUsedAsValue(fullPath)
                    }
                }
                curMod = childID
            } else if let decl = node.lookupDecl(seg, viewerFileID: viewerFileID) {
                guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                }
                return (decl, Array(segments[(idx + 1)...]))
            } else {
                if asType {
                    throw LilaCompileError.undefinedType(fullPath)
                } else {
                    throw LilaCompileError.undefinedMember(type: node.canonicalPrefix, member: seg)
                }
            }
        }
        if asType {
            throw LilaCompileError.moduleUsedAsType(fullPath)
        } else {
            throw LilaCompileError.moduleUsedAsValue(fullPath)
        }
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
        let makeUndefined: () -> LilaCompileError = {
            asType ? .undefinedType(fullPath) : .undefinedFunction(fullPath)
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: ignoreValueLocals, tree: tree, openTracker: openTracker) else {
            throw makeUndefined()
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
            throw makeUndefined()
        }
        return decl.canonicalName
    }

    // MARK: - Reachability Pruning Helpers

    static func collectCanonicalRefs(in type: LilaType, into refs: inout Set<String>) {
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
        default:
            break
        }
    }

    static func collectCanonicalRefs(in ts: LilaTypespecExpr, into refs: inout Set<String>) {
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

    static func collectCanonicalRefs(in pattern: LilaPattern, into refs: inout Set<String>) {
        switch pattern {
        case .variant(let tn, _, let subs):
            if let tn { refs.insert(tn) }
            for s in subs { collectCanonicalRefs(in: s, into: &refs) }
        default:
            break
        }
    }

    static func collectCanonicalRefs(in expr: LilaExpr, into refs: inout Set<String>) {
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
        case .matchExpr(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.statements { collectCanonicalRefs(in: s, into: &refs) }
                if let v = arm.valueExpr { collectCanonicalRefs(in: v, into: &refs) }
            }
        default:
            break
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
        case .ifElse(let c, let t, let e):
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
        case .funcDecl(_, _, _, _, let tp, let params, let ret, let body, let whereDecls):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .structDecl(_, _, _, let tp, let conf, let fields, let deinitBody):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for f in fields { collectCanonicalRefs(in: f.type, into: &refs) }
            if let deinitBody { for s in deinitBody { collectCanonicalRefs(in: s, into: &refs) } }
        case .unionDecl(_, _, _, let tp, let conf, let variants, let assoc, let methods, let ops):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for v in variants {
                for f in v.fields { collectCanonicalRefs(in: f.type, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .objectDecl(_, _, _, _, _, _, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for f in fields {
                collectCanonicalRefs(in: f.type, into: &refs)
                if let d = f.defaultValue { collectCanonicalRefs(in: d, into: &refs) }
            }
            if let initDecl {
                for p in initDecl.params { collectCanonicalRefs(in: p.type, into: &refs) }
                for s in initDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in initDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            if let deinitDecl {
                for s in deinitDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in deinitDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .newtypeDecl(_, _, let u, let conf):
            collectCanonicalRefs(in: u, into: &refs)
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
        case .aliasDecl(_, _, let target):
            refs.insert(target)
        case .aliasTypeDecl(_, _, let targetType):
            collectCanonicalRefs(in: targetType, into: &refs)
        case .genericAliasDecl(_, _, let tp, let targetType):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            collectCanonicalRefs(in: targetType, into: &refs)
        case .typespecDecl(_, _, _, let tp, let permitted, let body):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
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
        case .expr(let e):
            collectCanonicalRefs(in: e, into: &refs)
        default:
            break
        }
    }

    // MARK: - Module Constant Dependency Graph & Topological Sort

    static func collectExprReferences(
        in stmts: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        for stmt in stmts {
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
            case .ifElse(let cond, let thenB, let elseB):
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
            case .funcDecl(_, _, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .comptimeBlock(let body), .block(let body):
                collectExprReferences(in: body, into: &refs)
            case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .stmtWithWhere(let innerStmt, let whereDecls):
                collectExprReferences(in: [innerStmt], into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .expr(let e):
                collectExprReferences(e, into: &refs)
            default:
                break
            }
        }
    }

    static func collectExprReferences(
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
        case .qualifiedVariant(_, _, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .variantCandidates(_, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .constructUnion(_, _, let args):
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
        case .constructObjectDirect(_, let fields):
            for f in fields { collectExprReferences(f.expr, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.calls.insert(fnName)
            for a in args { collectExprReferences(a, into: &refs) }
        case .closureExpr(_, _, _, _, _, let body):
            collectExprReferences(in: body, into: &refs)
        case .loweredClosure(_, _, let captures, _, _, let body):
            for c in captures { collectExprReferences(c.initExpr, into: &refs) }
            collectExprReferences(in: body, into: &refs)
        case .matchExpr(let sub, let arms):
            collectExprReferences(sub, into: &refs)
            for arm in arms {
                if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                collectExprReferences(in: arm.statements, into: &refs)
                if let v = arm.valueExpr { collectExprReferences(v, into: &refs) }
            }
        default:
            break
        }
    }

    static func sortModuleConstants(
        _ consts: [(canonicalName: String, stmt: LilaStmt)],
        funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)]
    ) throws -> [LilaStmt] {
        guard !consts.isEmpty else { return [] }
        let constSet = Set(consts.map(\.canonicalName))
        let stmtByName = Dictionary(uniqueKeysWithValues: consts.map { ($0.canonicalName, $0.stmt) })

        var funcCache: [String: Set<String>] = [:]
        func transitiveConstDeps(ofFunc fnName: String, visitedFuncs: inout Set<String>) -> Set<String> {
            if let cached = funcCache[fnName] { return cached }
            guard !visitedFuncs.contains(fnName), let refs = funcReferencesByCanonical[fnName] else { return [] }
            visitedFuncs.insert(fnName)
            var deps = refs.vars.intersection(constSet)
            for callee in refs.calls {
                deps.formUnion(transitiveConstDeps(ofFunc: callee, visitedFuncs: &visitedFuncs))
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
            for fnName in refs.calls {
                if constSet.contains(fnName) {
                    deps.insert(fnName)
                }
                var vf = Set<String>()
                deps.formUnion(transitiveConstDeps(ofFunc: fnName, visitedFuncs: &vf))
            }
            directDeps[name] = deps.sorted()
        }

        var state: [String: Int] = [:] // 0 = unvisited, 1 = visiting, 2 = visited
        var stack: [String] = []
        var sorted: [LilaStmt] = []

        func dfs(_ name: String) throws {
            switch state[name] {
            case 2:
                return
            case 1:
                if let idx = stack.firstIndex(of: name) {
                    throw LilaCompileError.circularConstant(Array(stack[idx...]) + [name])
                }
                throw LilaCompileError.circularConstant([name, name])
            default:
                state[name] = 1
                stack.append(name)
                for dep in directDeps[name] ?? [] {
                    try dfs(dep)
                }
                stack.removeLast()
                state[name] = 2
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
