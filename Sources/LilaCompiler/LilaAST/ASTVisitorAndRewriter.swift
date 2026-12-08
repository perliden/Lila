// ASTVisitorAndRewriter.swift
//
// Exhaustive AST traversal (`LilaASTVisitor`) and transformation (`LilaASTRewriter`)
// protocols and child-walking/mapping implementations on `LilaStmt` and `LilaExpr`.
//
// `walkChildren` and `mapChildren` intentionally omit `default:` cases so that
// adding a new `LilaStmt` or `LilaExpr` variant produces a compile-time error
// here rather than silently skipping nodes across compiler passes.

public protocol LilaASTVisitor {
    /// Visits a statement before its children. Return `false` to skip `stmt.walkChildren(&self)`.
    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool
    /// Visits an expression before its children. Return `false` to skip `expr.walkChildren(&self)`.
    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool
}

extension LilaASTVisitor {
    public mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool { true }
    public mutating func visitExpr(_ expr: LilaExpr) throws -> Bool { true }

    public mutating func walk(_ stmt: LilaStmt) throws {
        if try visitStmt(stmt) {
            try stmt.walkChildren(&self)
        }
    }

    public mutating func walk(_ stmts: [LilaStmt]) throws {
        for stmt in stmts {
            try walk(stmt)
        }
    }

    public mutating func walk(_ expr: LilaExpr) throws {
        if try visitExpr(expr) {
            try expr.walkChildren(&self)
        }
    }
}

public protocol LilaASTRewriter {
    /// Rewrites a statement. Returning `nil` removes it from its enclosing statement list.
    mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt?
    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr
    mutating func rewriteType(_ type: LilaType) throws -> LilaType
    mutating func rewritePattern(_ pattern: LilaPattern) throws -> LilaPattern
    mutating func rewriteTypespecRef(_ ref: LilaTypespecRef) throws -> LilaTypespecRef
    mutating func rewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr
}

extension LilaASTRewriter {
    public mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
        try stmt.mapChildren(&self)
    }

    public mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
        try expr.mapChildren(&self)
    }

    public mutating func rewriteType(_ type: LilaType) throws -> LilaType {
        type
    }

    public mutating func rewritePattern(_ pattern: LilaPattern) throws -> LilaPattern {
        pattern
    }

    public mutating func rewriteTypespecRef(_ ref: LilaTypespecRef) throws -> LilaTypespecRef {
        LilaTypespecRef(
            name: ref.name,
            typeArgs: try ref.typeArgs.map { try rewriteType($0) }
        )
    }

    public mutating func rewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
        try defaultRewriteTypespecExpr(expr)
    }

    public mutating func defaultRewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            return .named(name: name, typeArgs: try args.map { try rewriteType($0) })
        case .behavioral(let members):
            let mappedMembers: [LilaTypespecMember] = try members.map { member in
                switch member {
                case .method(let annotations, let isMutating, let name, let params, let returnType):
                    return .method(
                        annotations: annotations,
                        isMutating: isMutating,
                        name: name,
                        params: try params.map { try rewriteParam($0) },
                        returnType: try rewriteType(returnType)
                    )
                case .field(let isMutable, let name, let type):
                    return .field(isMutable: isMutable, name: name, type: try rewriteType(type))
                case .operatorReq(let annotations, let op, let params, let returnType):
                    return .operatorReq(
                        annotations: annotations,
                        op: op,
                        params: try params.map { try rewriteParam($0) },
                        returnType: try rewriteType(returnType)
                    )
                case .associatedType(let name, let constraint):
                    return .associatedType(
                        name: name,
                        constraint: try constraint.map { try rewriteTypespecExpr($0) }
                    )
                }
            }
            return .behavioral(members: mappedMembers)
        case .intersection(let lhs, let rhs):
            return .intersection(try rewriteTypespecExpr(lhs), try rewriteTypespecExpr(rhs))
        case .union(let lhs, let rhs):
            return .union(try rewriteTypespecExpr(lhs), try rewriteTypespecExpr(rhs))
        }
    }

    public mutating func rewriteStmts(_ stmts: [LilaStmt]) throws -> [LilaStmt] {
        try stmts.compactMap { try rewriteStmt($0) }
    }

    public mutating func rewriteParam(_ param: LilaParam) throws -> LilaParam {
        LilaParam(
            name: param.name,
            type: try rewriteType(param.type),
            isTake: param.isTake,
            isComptime: param.isComptime,
            isMutable: param.isMutable
        )
    }

    public mutating func rewriteTypeParam(_ param: LilaTypeParam) throws -> LilaTypeParam {
        let constraint = try param.constraint.map { try rewriteTypespecExpr($0) }
        let kind: LilaGenericParamKind
        switch param.kind {
        case .type:
            kind = .type
        case .comptimeValue(let t):
            kind = .comptimeValue(try rewriteType(t))
        case .comptimeFunction(let t):
            kind = .comptimeFunction(try rewriteType(t))
        }
        return LilaTypeParam(name: param.name, constraint: constraint, kind: kind)
    }

    public mutating func rewriteCallArg(_ arg: LilaCallArg) throws -> LilaCallArg {
        LilaCallArg(label: arg.label, marker: arg.marker, expr: try rewriteExpr(arg.expr))
    }

    public mutating func rewriteObjectField(_ field: LilaObjectField) throws -> LilaObjectField {
        LilaObjectField(
            visibility: field.visibility,
            isMutable: field.isMutable,
            name: field.name,
            type: try rewriteType(field.type),
            defaultValue: try field.defaultValue.map { try rewriteExpr($0) },
            docComment: field.docComment
        )
    }

    public mutating func rewriteObjectInit(_ initDecl: LilaObjectInit) throws -> LilaObjectInit {
        LilaObjectInit(
            annotations: initDecl.annotations,
            visibility: initDecl.visibility,
            params: try initDecl.params.map { try rewriteParam($0) },
            body: try rewriteStmts(initDecl.body),
            whereDecls: try rewriteStmts(initDecl.whereDecls),
            docComment: initDecl.docComment
        )
    }

    public mutating func rewriteObjectDeinit(_ deinitDecl: LilaObjectDeinit) throws -> LilaObjectDeinit {
        LilaObjectDeinit(
            annotations: deinitDecl.annotations,
            body: try rewriteStmts(deinitDecl.body),
            whereDecls: try rewriteStmts(deinitDecl.whereDecls)
        )
    }

    public mutating func rewriteObjectMethod(_ method: LilaObjectMethod) throws -> LilaObjectMethod {
        LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            isMutating: method.isMutating,
            name: method.name,
            params: try method.params.map { try rewriteParam($0) },
            returnType: try rewriteType(method.returnType),
            body: try rewriteStmts(method.body),
            whereDecls: try rewriteStmts(method.whereDecls),
            docComment: method.docComment
        )
    }

    public mutating func rewriteOperatorDecl(_ opDecl: LilaOperatorDecl) throws -> LilaOperatorDecl {
        LilaOperatorDecl(
            annotations: opDecl.annotations,
            visibility: opDecl.visibility,
            op: opDecl.op,
            params: try opDecl.params.map { try rewriteParam($0) },
            returnType: try rewriteType(opDecl.returnType),
            body: try rewriteStmts(opDecl.body),
            whereDecls: try rewriteStmts(opDecl.whereDecls),
            docComment: opDecl.docComment
        )
    }
}

extension LilaStmt {
    public func walkChildren(_ visitor: inout some LilaASTVisitor) throws {
        switch self {
        case .strictnessDirective, .moduleHeader, .openDecl,
             .breakStmt, .continueStmt, .newtypeDecl,
             .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            break

        case .documented(_, let inner):
            try visitor.walk(inner)

        case .moduleDecl(_, _, let body, _):
            try visitor.walk(body)

        case .letDecl(_, _, _, let value),
             .varDecl(_, _, let value),
             .assignment(_, let value):
            try visitor.walk(value)

        case .memberAssignment(let target, _, let value):
            try visitor.walk(target)
            try visitor.walk(value)

        case .subscriptAssignment(let target, let index, let value):
            try visitor.walk(target)
            try visitor.walk(index)
            try visitor.walk(value)

        case .ifElse(let cond, let thenBranch, let elseBranch):
            try visitor.walk(cond)
            try visitor.walk(thenBranch)
            if let elseBranch {
                try visitor.walk(elseBranch)
            }

        case .whileLoop(let cond, let body):
            try visitor.walk(cond)
            try visitor.walk(body)

        case .forLoop(_, let start, let end, let body),
             .forRangeLoop(_, let start, let end, _, let body):
            try visitor.walk(start)
            try visitor.walk(end)
            try visitor.walk(body)

        case .forEachLoop(_, _, let collection, let body):
            try visitor.walk(collection)
            try visitor.walk(body)

        case .funcDecl(_, _, _, _, _, _, _, let body, let whereDecls):
            try visitor.walk(body)
            try visitor.walk(whereDecls)

        case .returnStmt(let expr):
            if let expr {
                try visitor.walk(expr)
            }

        case .block(let body), .comptimeBlock(let body):
            try visitor.walk(body)

        case .structDecl(_, _, _, _, _, _, let deinitBody):
            if let deinitBody {
                try visitor.walk(deinitBody)
            }

        case .unionDecl(_, _, _, _, _, _, _, let methods, let operators):
            for method in methods {
                try visitor.walk(method.body)
                try visitor.walk(method.whereDecls)
            }
            for opDecl in operators {
                try visitor.walk(opDecl.body)
                try visitor.walk(opDecl.whereDecls)
            }

        case .matchStmt(let subject, let arms):
            try visitor.walk(subject)
            for arm in arms {
                if let guardExpr = arm.guardExpr {
                    try visitor.walk(guardExpr)
                }
                try visitor.walk(arm.body)
            }

        case .objectDecl(_, _, _, _, _, _, _, _, _, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            for field in fields {
                if let defaultValue = field.defaultValue {
                    try visitor.walk(defaultValue)
                }
            }
            if let initializer {
                try visitor.walk(initializer.body)
                try visitor.walk(initializer.whereDecls)
            }
            if let deinitDecl {
                try visitor.walk(deinitDecl.body)
                try visitor.walk(deinitDecl.whereDecls)
            }
            for method in methods {
                try visitor.walk(method.body)
                try visitor.walk(method.whereDecls)
            }
            for opDecl in operators {
                try visitor.walk(opDecl.body)
                try visitor.walk(opDecl.whereDecls)
            }
            try visitor.walk(whereDecls)

        case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
            try visitor.walk(body)
            try visitor.walk(whereDecls)

        case .stmtWithWhere(let inner, let whereDecls):
            try visitor.walk(inner)
            try visitor.walk(whereDecls)

        case .expr(let expr):
            try visitor.walk(expr)
        }
    }

    public func mapChildren(_ rewriter: inout some LilaASTRewriter) throws -> LilaStmt {
        switch self {
        case .strictnessDirective, .moduleHeader, .openDecl,
             .breakStmt, .continueStmt, .aliasDecl:
            return self

        case .documented(let doc, let inner):
            guard let mapped = try rewriter.rewriteStmt(inner) else {
                return .block([])
            }
            return .documented(doc: doc, stmt: mapped)

        case .moduleDecl(let visibility, let path, let body, let strictness):
            return .moduleDecl(
                visibility: visibility,
                path: path,
                body: try rewriter.rewriteStmts(body),
                strictness: strictness
            )

        case .letDecl(let visibility, let name, let type, let value):
            return .letDecl(
                visibility: visibility,
                name: name,
                type: try type.map { try rewriter.rewriteType($0) },
                value: try rewriter.rewriteExpr(value)
            )

        case .varDecl(let name, let type, let value):
            return .varDecl(
                name: name,
                type: try type.map { try rewriter.rewriteType($0) },
                value: try rewriter.rewriteExpr(value)
            )

        case .assignment(let name, let value):
            return .assignment(name: name, value: try rewriter.rewriteExpr(value))

        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: try rewriter.rewriteExpr(target),
                member: member,
                value: try rewriter.rewriteExpr(value)
            )

        case .subscriptAssignment(let target, let index, let value):
            return .subscriptAssignment(
                target: try rewriter.rewriteExpr(target),
                index: try rewriter.rewriteExpr(index),
                value: try rewriter.rewriteExpr(value)
            )

        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: try rewriter.rewriteExpr(cond),
                thenBranch: try rewriter.rewriteStmts(thenBranch),
                elseBranch: try elseBranch.map { try rewriter.rewriteStmts($0) }
            )

        case .whileLoop(let cond, let body):
            return .whileLoop(
                cond: try rewriter.rewriteExpr(cond),
                body: try rewriter.rewriteStmts(body)
            )

        case .forLoop(let varName, let start, let end, let body):
            return .forLoop(
                varName: varName,
                start: try rewriter.rewriteExpr(start),
                end: try rewriter.rewriteExpr(end),
                body: try rewriter.rewriteStmts(body)
            )

        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return .forRangeLoop(
                varName: varName,
                start: try rewriter.rewriteExpr(start),
                end: try rewriter.rewriteExpr(end),
                isInclusive: isInclusive,
                body: try rewriter.rewriteStmts(body)
            )

        case .forEachLoop(let varName, let mode, let collection, let body):
            return .forEachLoop(
                varName: varName,
                mode: mode,
                collection: try rewriter.rewriteExpr(collection),
                body: try rewriter.rewriteStmts(body)
            )

        case .funcDecl(let visibility, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body, let whereDecls):
            return .funcDecl(
                visibility: visibility,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                params: try params.map { try rewriter.rewriteParam($0) },
                returnType: try rewriter.rewriteType(returnType),
                body: try rewriter.rewriteStmts(body),
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try rewriter.rewriteExpr($0) })

        case .block(let body):
            return .block(try rewriter.rewriteStmts(body))

        case .comptimeBlock(let body):
            return .comptimeBlock(try rewriter.rewriteStmts(body))

        case .structDecl(let visibility, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
            return .structDecl(
                visibility: visibility,
                isLocal: isLocal,
                name: name,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                conformances: try conformances.map { try rewriter.rewriteTypespecRef($0) },
                fields: try fields.map { LilaStructField(name: $0.name, type: try rewriter.rewriteType($0.type)) },
                deinitBody: try deinitBody.map { try rewriter.rewriteStmts($0) }
            )

        case .unionDecl(let visibility, let annotations, let name, let typeParams, let conformances, let variants, let associatedTypes, let methods, let operators):
            return .unionDecl(
                visibility: visibility,
                annotations: annotations,
                name: name,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                conformances: try conformances.map { try rewriter.rewriteTypespecRef($0) },
                variants: try variants.map { v in
                    LilaUnionVariant(
                        name: v.name,
                        fields: try v.fields.map { LilaStructField(name: $0.name, type: try rewriter.rewriteType($0.type)) }
                    )
                },
                associatedTypes: try associatedTypes.map {
                    LilaAssociatedTypeBinding(name: $0.name, type: try rewriter.rewriteType($0.type))
                },
                methods: try methods.map { try rewriter.rewriteObjectMethod($0) },
                operators: try operators.map { try rewriter.rewriteOperatorDecl($0) }
            )

        case .matchStmt(let subject, let arms):
            let mappedSubject = try rewriter.rewriteExpr(subject)
            let mappedArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: try rewriter.rewritePattern(arm.pattern),
                    guardExpr: try arm.guardExpr.map { try rewriter.rewriteExpr($0) },
                    body: try rewriter.rewriteStmts(arm.body),
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchStmt(subject: mappedSubject, arms: mappedArms)

        case .objectDecl(let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal, let name, let typeParams, let conformances, let associatedTypes, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            return .objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                conformances: try conformances.map { try rewriter.rewriteTypespecRef($0) },
                associatedTypes: try associatedTypes.map {
                    LilaAssociatedTypeBinding(name: $0.name, type: try rewriter.rewriteType($0.type))
                },
                fields: try fields.map { try rewriter.rewriteObjectField($0) },
                initializer: try initializer.map { try rewriter.rewriteObjectInit($0) },
                deinitDecl: try deinitDecl.map { try rewriter.rewriteObjectDeinit($0) },
                methods: try methods.map { try rewriter.rewriteObjectMethod($0) },
                operators: try operators.map { try rewriter.rewriteOperatorDecl($0) },
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .newtypeDecl(let visibility, let name, let underlyingType, let conformances):
            return .newtypeDecl(
                visibility: visibility,
                name: name,
                underlyingType: try rewriter.rewriteType(underlyingType),
                conformances: try conformances.map { try rewriter.rewriteTypespecRef($0) }
            )

        case .aliasTypeDecl(let visibility, let name, let targetType):
            return .aliasTypeDecl(
                visibility: visibility,
                name: name,
                targetType: try rewriter.rewriteType(targetType)
            )

        case .genericAliasDecl(let visibility, let name, let typeParams, let targetType):
            return .genericAliasDecl(
                visibility: visibility,
                name: name,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                targetType: try rewriter.rewriteType(targetType)
            )

        case .typespecDecl(let visibility, let name, let isSealed, let typeParams, let permittedTypes, let body):
            return .typespecDecl(
                visibility: visibility,
                name: name,
                isSealed: isSealed,
                typeParams: try typeParams.map { try rewriter.rewriteTypeParam($0) },
                permittedTypes: permittedTypes,
                body: try body.map { try rewriter.rewriteTypespecExpr($0) }
            )

        case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            return .closureDecl(
                annotations: annotations,
                name: name,
                captures: captures,
                params: try params.map { try rewriter.rewriteParam($0) },
                returnType: try returnType.map { try rewriter.rewriteType($0) },
                isSingleExprBody: isSingleExprBody,
                body: try rewriter.rewriteStmts(body),
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .stmtWithWhere(let inner, let whereDecls):
            guard let mapped = try rewriter.rewriteStmt(inner) else {
                return .block([])
            }
            return .stmtWithWhere(stmt: mapped, whereDecls: try rewriter.rewriteStmts(whereDecls))

        case .expr(let expr):
            return .expr(try rewriter.rewriteExpr(expr))
        }
    }
}

extension LilaExpr {
    public func walkChildren(_ visitor: inout some LilaASTVisitor) throws {
        switch self {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .variable, .selfRef, .functionRef:
            break

        case .numericConvert(_, let expr),
             .unary(_, let expr),
             .memberAccess(let expr, _),
             .comptimeExpr(let expr),
             .compileError(let expr),
             .take(let expr),
             .mutBorrow(let expr),
             .allocPointer(_, let expr),
             .convertPointer(_, let expr),
             .invocation(let expr),
             .tryExpr(let expr, _),
             .optionalTake(let expr, _):
            try visitor.walk(expr)

        case .binary(_, let lhs, let rhs):
            try visitor.walk(lhs)
            try visitor.walk(rhs)

        case .subscriptAccess(let target, let index):
            try visitor.walk(target)
            try visitor.walk(index)

        case .rangeExpr(let start, let end, _):
            try visitor.walk(start)
            try visitor.walk(end)

        case .rangeSlice(let target, let start, let end, _):
            try visitor.walk(target)
            if let start {
                try visitor.walk(start)
            }
            if let end {
                try visitor.walk(end)
            }

        case .call(_, let args),
             .genericCall(_, _, let args),
             .constructUnion(_, _, let args):
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .qualifiedVariant(_, _, _, let args),
             .variantCandidates(_, _, let args):
            if let args {
                for arg in args {
                    try visitor.walk(arg.expr)
                }
            }

        case .methodCall(let target, _, let args):
            try visitor.walk(target)
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .callValue(let callee, let args):
            try visitor.walk(callee)
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .arrayLiteral(let elems),
             .unopenedArrayLiteral(let elems),
             .constructBuffer(let elems, _),
             .intrinsicCall(_, _, let elems),
             .reflectCall(_, _, let elems),
             .createInvocation(_, let elems, _):
            for elem in elems {
                try visitor.walk(elem)
            }

        case .constructObjectDirect(_, let fields):
            for field in fields {
                try visitor.walk(field.expr)
            }

        case .closureExpr(_, _, _, _, _, let body):
            try visitor.walk(body)

        case .loweredClosure(_, _, let captures, _, _, let body):
            for cap in captures {
                try visitor.walk(cap.initExpr)
            }
            try visitor.walk(body)

        case .matchExpr(let subject, let arms):
            try visitor.walk(subject)
            for arm in arms {
                if let guardExpr = arm.guardExpr {
                    try visitor.walk(guardExpr)
                }
                try visitor.walk(arm.statements)
                if let valueExpr = arm.valueExpr {
                    try visitor.walk(valueExpr)
                }
            }
        }
    }

    public func mapChildren(_ rewriter: inout some LilaASTRewriter) throws -> LilaExpr {
        switch self {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .variable, .selfRef, .functionRef:
            return self

        case .numericConvert(let target, let expr):
            return .numericConvert(target: try rewriter.rewriteType(target), expr: try rewriter.rewriteExpr(expr))

        case .unary(let op, let expr):
            return .unary(op: op, expr: try rewriter.rewriteExpr(expr))

        case .binary(let op, let lhs, let rhs):
            return .binary(op: op, lhs: try rewriter.rewriteExpr(lhs), rhs: try rewriter.rewriteExpr(rhs))

        case .call(let name, let args):
            return .call(name: name, args: try args.map { try rewriter.rewriteCallArg($0) })

        case .genericCall(let name, let typeArgs, let args):
            return .genericCall(
                name: name,
                typeArgs: try typeArgs.map { try rewriter.rewriteType($0) },
                args: try args.map { try rewriter.rewriteCallArg($0) }
            )

        case .memberAccess(let target, let member):
            return .memberAccess(target: try rewriter.rewriteExpr(target), member: member)

        case .methodCall(let target, let method, let args):
            return .methodCall(
                target: try rewriter.rewriteExpr(target),
                method: method,
                args: try args.map { try rewriter.rewriteCallArg($0) }
            )

        case .callValue(let callee, let args):
            return .callValue(
                callee: try rewriter.rewriteExpr(callee),
                args: try args.map { try rewriter.rewriteCallArg($0) }
            )

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            return .qualifiedVariant(
                typeName: typeName,
                typeArgs: try typeArgs.map { try rewriter.rewriteType($0) },
                variant: variant,
                args: try args?.map { try rewriter.rewriteCallArg($0) }
            )

        case .variantCandidates(let unionNames, let variant, let args):
            return .variantCandidates(
                unionNames: unionNames,
                variant: variant,
                args: try args?.map { try rewriter.rewriteCallArg($0) }
            )

        case .constructUnion(let typeName, let variant, let args):
            return .constructUnion(
                typeName: typeName,
                variant: variant,
                args: try args.map { try rewriter.rewriteCallArg($0) }
            )

        case .arrayLiteral(let elems):
            return .arrayLiteral(try elems.map { try rewriter.rewriteExpr($0) })

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map { try rewriter.rewriteExpr($0) })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(target: try rewriter.rewriteExpr(target), index: try rewriter.rewriteExpr(index))

        case .rangeExpr(let start, let end, let isInclusive):
            return .rangeExpr(
                start: try rewriter.rewriteExpr(start),
                end: try rewriter.rewriteExpr(end),
                isInclusive: isInclusive
            )

        case .rangeSlice(let target, let start, let end, let isInclusive):
            return .rangeSlice(
                target: try rewriter.rewriteExpr(target),
                start: try start.map { try rewriter.rewriteExpr($0) },
                end: try end.map { try rewriter.rewriteExpr($0) },
                isInclusive: isInclusive
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: try typeArgs.map { try rewriter.rewriteType($0) },
                args: try args.map { try rewriter.rewriteExpr($0) }
            )

        case .constructBuffer(let elements, let capacity):
            return .constructBuffer(elements: try elements.map { try rewriter.rewriteExpr($0) }, capacity: capacity)

        case .constructObjectDirect(let typeName, let fields):
            return .constructObjectDirect(
                typeName: typeName,
                fields: try fields.map { LilaFieldInit(name: $0.name, expr: try rewriter.rewriteExpr($0.expr)) }
            )

        case .comptimeExpr(let inner):
            return .comptimeExpr(try rewriter.rewriteExpr(inner))

        case .compileError(let inner):
            return .compileError(try rewriter.rewriteExpr(inner))

        case .reflectCall(let method, let targetType, let args):
            return .reflectCall(
                method: method,
                targetType: try targetType.map { try rewriter.rewriteType($0) },
                args: try args.map { try rewriter.rewriteExpr($0) }
            )

        case .take(let inner):
            return .take(try rewriter.rewriteExpr(inner))

        case .mutBorrow(let inner):
            return .mutBorrow(try rewriter.rewriteExpr(inner))

        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: try rewriter.rewriteExpr(value))

        case .convertPointer(let kind, let expr):
            return .convertPointer(kind: kind, expr: try rewriter.rewriteExpr(expr))

        case .invocation(let inner):
            return .invocation(try rewriter.rewriteExpr(inner))

        case .createInvocation(let functionName, let args, let movedVars):
            return .createInvocation(
                functionName: functionName,
                args: try args.map { try rewriter.rewriteExpr($0) },
                movedVars: movedVars
            )

        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(try rewriter.rewriteExpr(inner), targetResultType: targetResultType)

        case .closureExpr(let annotations, let captures, let params, let returnType, let isSingleExprBody, let body):
            return .closureExpr(
                annotations: annotations,
                captures: captures,
                params: try params.map { try rewriter.rewriteParam($0) },
                returnType: try returnType.map { try rewriter.rewriteType($0) },
                isSingleExprBody: isSingleExprBody,
                body: try rewriter.rewriteStmts(body)
            )

        case .loweredClosure(let name, let annotations, let captures, let params, let returnType, let body):
            let mappedCaptures = try captures.map {
                LilaLoweredCapture(
                    name: $0.name,
                    type: try rewriter.rewriteType($0.type),
                    initExpr: try rewriter.rewriteExpr($0.initExpr),
                    isOwnedMove: $0.isOwnedMove
                )
            }
            return .loweredClosure(
                name: name,
                annotations: annotations,
                captures: mappedCaptures,
                params: try params.map { try rewriter.rewriteParam($0) },
                returnType: try rewriter.rewriteType(returnType),
                body: try rewriter.rewriteStmts(body)
            )

        case .optionalTake(let target, let unionType):
            return .optionalTake(
                target: try rewriter.rewriteExpr(target),
                unionType: try rewriter.rewriteType(unionType)
            )

        case .matchExpr(let subject, let arms):
            let mappedSubject = try rewriter.rewriteExpr(subject)
            let mappedArms = try arms.map { arm in
                LilaMatchExprArm(
                    pattern: try rewriter.rewritePattern(arm.pattern),
                    guardExpr: try arm.guardExpr.map { try rewriter.rewriteExpr($0) },
                    statements: try rewriter.rewriteStmts(arm.statements),
                    valueExpr: try arm.valueExpr.map { try rewriter.rewriteExpr($0) },
                    visibleModuleNames: arm.visibleModuleNames,
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .matchExpr(subject: mappedSubject, arms: mappedArms)
        }
    }
}
