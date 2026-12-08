// WherePrefixRewriting.swift
//
// Generic specialization prefix rewriting (`rewriteWherePrefix`) for
// canonical `where`-scoped identifiers and types in statements and expressions.

import Foundation

extension LilaTypeChecker {
    // MARK: - Generic Specialization Prefix Rewriting

    /// Rewrites canonical `where`-scoped identifiers/types from `oldPrefix.*` to `newPrefix.*`
    /// when specializing generic functions or generic objects.
    static func rewriteWherePrefix(
        in stmts: [LilaStmt],
        from oldPrefix: String,
        to newPrefix: String
    ) -> [LilaStmt] {
        guard !stmts.isEmpty, oldPrefix != newPrefix else { return stmts }
        return stmts.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
    }

    static func rewriteWherePrefix(
        in initDecl: LilaObjectInit,
        from oldPrefix: String,
        to newPrefix: String
    ) -> LilaObjectInit {
        LilaObjectInit(
            annotations: initDecl.annotations,
            visibility: initDecl.visibility,
            params: initDecl.params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
            body: rewriteWherePrefix(in: initDecl.body, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: initDecl.whereDecls, from: oldPrefix, to: newPrefix)
        )
    }

    static func rewriteWherePrefix(
        in deinitDecl: LilaObjectDeinit,
        from oldPrefix: String,
        to newPrefix: String
    ) -> LilaObjectDeinit {
        LilaObjectDeinit(
            annotations: deinitDecl.annotations,
            body: rewriteWherePrefix(in: deinitDecl.body, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: deinitDecl.whereDecls, from: oldPrefix, to: newPrefix)
        )
    }

    static func rewriteWherePrefix(
        in method: LilaObjectMethod,
        from oldPrefix: String,
        to newPrefix: String
    ) -> LilaObjectMethod {
        LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            isMutating: method.isMutating,
            name: method.name,
            params: method.params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
            returnType: rewriteWherePrefix(in: method.returnType, from: oldPrefix, to: newPrefix),
            body: rewriteWherePrefix(in: method.body, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: method.whereDecls, from: oldPrefix, to: newPrefix)
        )
    }

    static func rewriteWherePrefix(
        in opDecl: LilaOperatorDecl,
        from oldPrefix: String,
        to newPrefix: String
    ) -> LilaOperatorDecl {
        LilaOperatorDecl(
            annotations: opDecl.annotations,
            visibility: opDecl.visibility,
            op: opDecl.op,
            params: opDecl.params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
            returnType: rewriteWherePrefix(in: opDecl.returnType, from: oldPrefix, to: newPrefix),
            body: rewriteWherePrefix(in: opDecl.body, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: opDecl.whereDecls, from: oldPrefix, to: newPrefix)
        )
    }

    static func rewriteWhereName(_ name: String, from oldPrefix: String, to newPrefix: String) -> String {
        let dotOld = oldPrefix + "."
        if name.hasPrefix(dotOld) {
            return newPrefix + "." + name.dropFirst(dotOld.count)
        }
        return name
    }

    static func rewriteWherePrefix(in param: LilaParam, from oldPrefix: String, to newPrefix: String) -> LilaParam {
        LilaParam(
            name: param.name,
            type: rewriteWherePrefix(in: param.type, from: oldPrefix, to: newPrefix),
            isTake: param.isTake,
            isComptime: param.isComptime,
            isMutable: param.isMutable
        )
    }

    static func rewriteWherePrefix(in type: LilaType, from oldPrefix: String, to newPrefix: String) -> LilaType {
        switch type {
        case .custom(let n):
            return .custom(rewriteWhereName(n, from: oldPrefix, to: newPrefix))
        case .generic(let n, let args):
            return .generic(
                name: rewriteWhereName(n, from: oldPrefix, to: newPrefix),
                args: args.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .buffer(let elem):
            return .buffer(rewriteWherePrefix(in: elem, from: oldPrefix, to: newPrefix))
        case .pointer(let kind, let pointee):
            return .pointer(kind, rewriteWherePrefix(in: pointee, from: oldPrefix, to: newPrefix))
        case .associated(let base, let member):
            return .associated(base: rewriteWherePrefix(in: base, from: oldPrefix, to: newPrefix), member: member)
        case .function(let params, let ret, let effects, let isPure):
            return .function(
                params: params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                returnType: rewriteWherePrefix(in: ret, from: oldPrefix, to: newPrefix),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let ret, let effects, let isPure):
            return .invocation(returnType: rewriteWherePrefix(in: ret, from: oldPrefix, to: newPrefix), effects: effects, isPure: isPure)
        case .threadHandle(let ret):
            return .threadHandle(returnType: rewriteWherePrefix(in: ret, from: oldPrefix, to: newPrefix))
        case .localComposite(let inner):
            return .localComposite(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .constant(.function(let fn)):
            return .constant(.function(rewriteWhereName(fn, from: oldPrefix, to: newPrefix)))
        default:
            return type
        }
    }

    static func rewriteWherePrefix(in ref: LilaTypespecRef, from oldPrefix: String, to newPrefix: String) -> LilaTypespecRef {
        LilaTypespecRef(
            name: rewriteWhereName(ref.name, from: oldPrefix, to: newPrefix),
            typeArgs: ref.typeArgs.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
        )
    }

    static func rewriteWherePrefix(in expr: LilaTypespecExpr, from oldPrefix: String, to newPrefix: String) -> LilaTypespecExpr {
        switch expr {
        case .named(let n, let args):
            return .named(
                name: rewriteWhereName(n, from: oldPrefix, to: newPrefix),
                typeArgs: args.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .behavioral(let members):
            return .behavioral(members: members.map { m in
                switch m {
                case .method(let ann, let mut, let n, let ps, let r):
                    return .method(annotations: ann, isMutating: mut, name: n, params: ps.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }, returnType: rewriteWherePrefix(in: r, from: oldPrefix, to: newPrefix))
                case .field(let mut, let n, let t):
                    return .field(isMutable: mut, name: n, type: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix))
                case .operatorReq(let ann, let op, let ps, let r):
                    return .operatorReq(annotations: ann, op: op, params: ps.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }, returnType: rewriteWherePrefix(in: r, from: oldPrefix, to: newPrefix))
                case .associatedType(let n, let c):
                    return .associatedType(name: n, constraint: c.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) })
                }
            })
        case .intersection(let l, let r):
            return .intersection(rewriteWherePrefix(in: l, from: oldPrefix, to: newPrefix), rewriteWherePrefix(in: r, from: oldPrefix, to: newPrefix))
        case .union(let l, let r):
            return .union(rewriteWherePrefix(in: l, from: oldPrefix, to: newPrefix), rewriteWherePrefix(in: r, from: oldPrefix, to: newPrefix))
        }
    }

    static func rewriteWherePrefix(in pat: LilaPattern, from oldPrefix: String, to newPrefix: String) -> LilaPattern {
        switch pat {
        case .wildcard, .identifier, .binding, .intLiteral, .boolLiteral, .stringLiteral:
            return pat
        case .variant(let tn, let name, let subs):
            return .variant(
                typeName: tn.map { rewriteWhereName($0, from: oldPrefix, to: newPrefix) },
                name: name,
                subpatterns: subs.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        }
    }

    static func rewriteWherePrefix(in stmt: LilaStmt, from oldPrefix: String, to newPrefix: String) -> LilaStmt {
        switch stmt {
        case .moduleHeader, .moduleDecl, .openDecl, .breakStmt, .continueStmt,
             .strictnessDirective, .documented:
            return stmt
        case .letDecl(let vis, let name, let t, let v):
            return .letDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                type: t.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix)
            )
        case .varDecl(let name, let t, let v):
            return .varDecl(
                name: name,
                type: t.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix)
            )
        case .assignment(let name, let v):
            return .assignment(name: name, value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix))
        case .memberAssignment(let t, let m, let v):
            return .memberAssignment(target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix), member: m, value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix))
        case .subscriptAssignment(let t, let i, let v):
            return .subscriptAssignment(target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix), index: rewriteWherePrefix(in: i, from: oldPrefix, to: newPrefix), value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix))
        case .ifElse(let c, let t, let e):
            return .ifElse(
                cond: rewriteWherePrefix(in: c, from: oldPrefix, to: newPrefix),
                thenBranch: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix),
                elseBranch: e.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .whileLoop(let c, let b):
            return .whileLoop(cond: rewriteWherePrefix(in: c, from: oldPrefix, to: newPrefix), body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix))
        case .forLoop(let v, let s, let e, let b):
            return .forLoop(varName: v, start: rewriteWherePrefix(in: s, from: oldPrefix, to: newPrefix), end: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix), body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix))
        case .forRangeLoop(let v, let s, let e, let isInc, let b):
            return .forRangeLoop(varName: v, start: rewriteWherePrefix(in: s, from: oldPrefix, to: newPrefix), end: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix), isInclusive: isInc, body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix))
        case .forEachLoop(let v, let mode, let c, let b):
            return .forEachLoop(varName: v, mode: mode, collection: rewriteWherePrefix(in: c, from: oldPrefix, to: newPrefix), body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix))
        case .returnStmt(let e):
            return .returnStmt(e.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) })
        case .matchStmt(let s, let arms):
            return .matchStmt(
                subject: rewriteWherePrefix(in: s, from: oldPrefix, to: newPrefix),
                arms: arms.map {
                    LilaMatchArm(
                        pattern: rewriteWherePrefix(in: $0.pattern, from: oldPrefix, to: newPrefix),
                        guardExpr: $0.guardExpr.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                        body: rewriteWherePrefix(in: $0.body, from: oldPrefix, to: newPrefix),
                        visibleModuleNames: $0.visibleModuleNames,
                        borrowedBindings: $0.borrowedBindings
                    )
                }
            )
        case .funcDecl(let vis, let ann, let isCt, let name, let tp, let ps, let ret, let body, let w):
            return .funcDecl(
                visibility: vis,
                annotations: ann,
                isComptime: isCt,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeParams: tp.map {
                    switch $0.kind {
                    case .type:
                        return LilaTypeParam(name: $0.name, constraint: $0.constraint.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }, kind: .type)
                    case .comptimeValue(let t):
                        return LilaTypeParam(name: $0.name, constraint: nil, kind: .comptimeValue(rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix)))
                    case .comptimeFunction(let t):
                        return LilaTypeParam(name: $0.name, constraint: nil, kind: .comptimeFunction(rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix)))
                    }
                },
                params: ps.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                returnType: rewriteWherePrefix(in: ret, from: oldPrefix, to: newPrefix),
                body: rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix),
                whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
            )
        case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
            return .structDecl(
                visibility: vis,
                isLocal: isLocal,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeParams: tp,
                conformances: conf.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                fields: fields.map { LilaStructField(name: $0.name, type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix)) },
                deinitBody: deinitBody.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
            return .unionDecl(
                visibility: vis,
                annotations: ann,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeParams: tp,
                conformances: conf.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                variants: variants.map { v in
                    LilaUnionVariant(
                        name: v.name,
                        fields: v.fields.map { LilaStructField(name: $0.name, type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix)) }
                    )
                },
                associatedTypes: assoc.map { LilaAssociatedTypeBinding(name: $0.name, type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix)) },
                methods: methods.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                operators: ops.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            return .objectDecl(
                visibility: vis,
                annotations: ann,
                isSynchronized: isSync,
                isIsolated: isIso,
                isLocal: isLocal,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeParams: tp,
                conformances: conf.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                associatedTypes: assoc.map { LilaAssociatedTypeBinding(name: $0.name, type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix)) },
                fields: fields.map {
                    LilaObjectField(
                        visibility: $0.visibility,
                        isMutable: $0.isMutable,
                        name: $0.name,
                        type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix),
                        defaultValue: $0.defaultValue.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
                    )
                },
                initializer: initDecl.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                deinitDecl: deinitDecl.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                methods: methods.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                operators: ops.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                whereDecls: rewriteWherePrefix(in: whereDecls, from: oldPrefix, to: newPrefix)
            )
        case .newtypeDecl(let vis, let name, let underlying, let conf):
            return .newtypeDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                underlyingType: rewriteWherePrefix(in: underlying, from: oldPrefix, to: newPrefix),
                conformances: conf.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .aliasDecl(let vis, let name, let target):
            return .aliasDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                target: rewriteWhereName(target, from: oldPrefix, to: newPrefix)
            )
        case .aliasTypeDecl(let vis, let name, let targetType):
            return .aliasTypeDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                targetType: rewriteWherePrefix(in: targetType, from: oldPrefix, to: newPrefix)
            )
        case .genericAliasDecl(let vis, let name, let tp, let targetType):
            return .genericAliasDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeParams: tp,
                targetType: rewriteWherePrefix(in: targetType, from: oldPrefix, to: newPrefix)
            )
        case .typespecDecl(let vis, let name, let isSealed, let tp, let perm, let body):
            return .typespecDecl(
                visibility: vis,
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                isSealed: isSealed,
                typeParams: tp,
                permittedTypes: perm?.map { rewriteWhereName($0, from: oldPrefix, to: newPrefix) },
                body: body.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .comptimeBlock(let body):
            return .comptimeBlock(rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix))
        case .block(let body):
            return .block(rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix))
        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingle, let body, let whereDecls):
            return .closureDecl(
                annotations: ann,
                name: name,
                captures: captures,
                params: params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                returnType: ret.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                isSingleExprBody: isSingle,
                body: rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix),
                whereDecls: rewriteWherePrefix(in: whereDecls, from: oldPrefix, to: newPrefix)
            )
        case .stmtWithWhere(let innerStmt, let whereDecls):
            return .stmtWithWhere(
                stmt: rewriteWherePrefix(in: innerStmt, from: oldPrefix, to: newPrefix),
                whereDecls: rewriteWherePrefix(in: whereDecls, from: oldPrefix, to: newPrefix)
            )
        case .expr(let e):
            return .expr(rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix))
        }
    }

    static func rewriteWherePrefix(in expr: LilaExpr, from oldPrefix: String, to newPrefix: String) -> LilaExpr {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .selfRef:
            return expr
        case .numericConvert(let t, let e):
            return .numericConvert(target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix), expr: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix))
        case .variable(let name):
            return .variable(rewriteWhereName(name, from: oldPrefix, to: newPrefix))
        case .functionRef(let name):
            return .functionRef(rewriteWhereName(name, from: oldPrefix, to: newPrefix))
        case .unary(let op, let e):
            return .unary(op: op, expr: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix))
        case .binary(let op, let l, let r):
            return .binary(op: op, lhs: rewriteWherePrefix(in: l, from: oldPrefix, to: newPrefix), rhs: rewriteWherePrefix(in: r, from: oldPrefix, to: newPrefix))
        case .call(let name, let args):
            return .call(
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .genericCall(let name, let tArgs, let args):
            return .genericCall(
                name: rewriteWhereName(name, from: oldPrefix, to: newPrefix),
                typeArgs: tArgs.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .memberAccess(let t, let m):
            return .memberAccess(target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix), member: m)
        case .methodCall(let t, let m, let args):
            return .methodCall(
                target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix),
                method: m,
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .callValue(let c, let args):
            return .callValue(
                callee: rewriteWherePrefix(in: c, from: oldPrefix, to: newPrefix),
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .qualifiedVariant(let tn, let tArgs, let v, let args):
            return .qualifiedVariant(
                typeName: rewriteWhereName(tn, from: oldPrefix, to: newPrefix),
                typeArgs: tArgs.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                variant: v,
                args: args?.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .variantCandidates(let uNames, let v, let args):
            return .variantCandidates(
                unionNames: uNames.map { rewriteWhereName($0, from: oldPrefix, to: newPrefix) },
                variant: v,
                args: args?.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .constructUnion(let tn, let v, let args):
            return .constructUnion(
                typeName: rewriteWhereName(tn, from: oldPrefix, to: newPrefix),
                variant: v,
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .arrayLiteral(let elems):
            return .arrayLiteral(elems.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) })
        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(elems.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) })
        case .subscriptAccess(let t, let i):
            return .subscriptAccess(target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix), index: rewriteWherePrefix(in: i, from: oldPrefix, to: newPrefix))
        case .rangeExpr(let s, let e, let isInc):
            return .rangeExpr(start: rewriteWherePrefix(in: s, from: oldPrefix, to: newPrefix), end: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix), isInclusive: isInc)
        case .rangeSlice(let t, let s, let e, let isInc):
            return .rangeSlice(
                target: rewriteWherePrefix(in: t, from: oldPrefix, to: newPrefix),
                start: s.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                end: e.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                isInclusive: isInc
            )
        case .intrinsicCall(let n, let tArgs, let args):
            return .intrinsicCall(name: n, typeArgs: tArgs.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }, args: args.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) })
        case .constructBuffer(let elems, let cap):
            return .constructBuffer(elements: elems.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }, capacity: cap)
        case .constructObjectDirect(let tn, let fields):
            return .constructObjectDirect(
                typeName: rewriteWhereName(tn, from: oldPrefix, to: newPrefix),
                fields: fields.map { LilaFieldInit(name: $0.name, expr: rewriteWherePrefix(in: $0.expr, from: oldPrefix, to: newPrefix)) }
            )
        case .comptimeExpr(let inner):
            return .comptimeExpr(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .compileError(let inner):
            return .compileError(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .reflectCall(let m, let tType, let args):
            return .reflectCall(
                method: m,
                targetType: tType.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                args: args.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) }
            )
        case .take(let inner):
            return .take(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .mutBorrow(let inner):
            return .mutBorrow(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .allocPointer(let kind, let v):
            return .allocPointer(kind: kind, value: rewriteWherePrefix(in: v, from: oldPrefix, to: newPrefix))
        case .optionalTake(let target, let unionType):
            return .optionalTake(
                target: rewriteWherePrefix(in: target, from: oldPrefix, to: newPrefix),
                unionType: rewriteWherePrefix(in: unionType, from: oldPrefix, to: newPrefix)
            )
        case .convertPointer(let kind, let e):
            return .convertPointer(kind: kind, expr: rewriteWherePrefix(in: e, from: oldPrefix, to: newPrefix))
        case .invocation(let inner):
            return .invocation(rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix))
        case .createInvocation(let fnName, let args, let moved):
            return .createInvocation(
                functionName: rewriteWhereName(fnName, from: oldPrefix, to: newPrefix),
                args: args.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                movedVars: moved
            )
        case .tryExpr(let inner, let target):
            return .tryExpr(
                rewriteWherePrefix(in: inner, from: oldPrefix, to: newPrefix),
                targetResultType: target.map { rewriteWhereName($0, from: oldPrefix, to: newPrefix) }
            )
        case .closureExpr(let ann, let captures, let params, let ret, let isSingle, let body):
            return .closureExpr(
                annotations: ann,
                captures: captures,
                params: params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                returnType: ret.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                isSingleExprBody: isSingle,
                body: rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix)
            )
        case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
            return .loweredClosure(
                name: name,
                annotations: ann,
                captures: captures.map {
                    LilaLoweredCapture(
                        name: $0.name,
                        type: rewriteWherePrefix(in: $0.type, from: oldPrefix, to: newPrefix),
                        initExpr: rewriteWherePrefix(in: $0.initExpr, from: oldPrefix, to: newPrefix),
                        isOwnedMove: $0.isOwnedMove
                    )
                },
                params: params.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                returnType: rewriteWherePrefix(in: ret, from: oldPrefix, to: newPrefix),
                body: rewriteWherePrefix(in: body, from: oldPrefix, to: newPrefix)
            )
        case .matchExpr(let subject, let arms):
            return .matchExpr(
                subject: rewriteWherePrefix(in: subject, from: oldPrefix, to: newPrefix),
                arms: arms.map {
                    LilaMatchExprArm(
                        pattern: rewriteWherePrefix(in: $0.pattern, from: oldPrefix, to: newPrefix),
                        guardExpr: $0.guardExpr.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                        statements: rewriteWherePrefix(in: $0.statements, from: oldPrefix, to: newPrefix),
                        valueExpr: $0.valueExpr.map { rewriteWherePrefix(in: $0, from: oldPrefix, to: newPrefix) },
                        visibleModuleNames: $0.visibleModuleNames,
                        borrowedBindings: $0.borrowedBindings
                    )
                }
            )
        }
    }
}
