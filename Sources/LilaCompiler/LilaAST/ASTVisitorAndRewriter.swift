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
        try stmt.mapChildrenRemovable(&self)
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
        LilaTypespecRef(name: ref.name, typeArgs: try rewriteTypes(ref.typeArgs))
    }

    public mutating func rewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
        try defaultRewriteTypespecExpr(expr)
    }

    public mutating func defaultRewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            return .named(name: name, typeArgs: try rewriteTypes(args))
        case .behavioral(let members):
            return .behavioral(members: try rewriteTypespecMembers(members))
        case .callable(let tier, let annotations, let params, let returnType):
            let newParams = try params.map { LilaFunctionParam(type: try rewriteType($0.type), isTake: $0.isTake) }
            return .callable(tier: tier, annotations: annotations, params: newParams, returnType: try rewriteType(returnType))
        case .intersection(let lhs, let rhs):
            return .intersection(try rewriteTypespecExpr(lhs), try rewriteTypespecExpr(rhs))
        case .union(let lhs, let rhs):
            return .union(try rewriteTypespecExpr(lhs), try rewriteTypespecExpr(rhs))
        }
    }

    public mutating func rewriteStmts(_ stmts: [LilaStmt]) throws -> [LilaStmt] {
        // A `nil` result from `rewriteStmt` is the rewriter's explicit request to
        // remove that statement from its enclosing list, not a swallowed error.
        try stmts.compactMap { try rewriteStmt($0) }
    }

    public mutating func rewriteParam(_ param: LilaParam) throws -> LilaParam {
        LilaParam(
            name: param.name,
            type: try rewriteType(param.type),
            isTake: param.isTake,
            isComptime: param.isComptime,
            isMutable: param.isMutable,
            defaultValue: try param.defaultValue.map { try rewriteExpr($0) }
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
        return LilaTypeParam(name: param.name, constraint: constraint, kind: kind, allowsLocal: param.allowsLocal)
    }

    public mutating func rewriteCallArg(_ arg: LilaCallArg) throws -> LilaCallArg {
        LilaCallArg(label: arg.label, marker: arg.marker, expr: try rewriteExpr(arg.expr), origin: arg.origin)
    }

    public mutating func rewriteObjectField(_ field: LilaObjectField) throws -> LilaObjectField {
        LilaObjectField(
            visibility: field.visibility,
            isMutable: field.isMutable,
            name: field.name,
            type: try rewriteType(field.type),
            defaultValue: try field.defaultValue.map { try rewriteExpr($0) },
            docComment: field.docComment,
            allowedWarnings: field.allowedWarnings
        )
    }

    public mutating func rewriteObjectInit(_ initDecl: LilaObjectInit) throws -> LilaObjectInit {
        LilaObjectInit(
            annotations: initDecl.annotations,
            visibility: initDecl.visibility,
            params: try rewriteParams(initDecl.params),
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
            isConsuming: method.isConsuming,
            name: method.name,
            params: try rewriteParams(method.params),
            returnType: try rewriteType(method.returnType),
            isSingleExprBody: method.isSingleExprBody,
            body: try rewriteStmts(method.body),
            whereDecls: try rewriteStmts(method.whereDecls),
            docComment: method.docComment,
            isStatic: method.isStatic,
            isStaticConstant: method.isStaticConstant,
            typeParams: try method.typeParams.map { try rewriteTypeParam($0) }
        )
    }

    public mutating func rewriteOperatorDecl(_ opDecl: LilaOperatorDecl) throws -> LilaOperatorDecl {
        LilaOperatorDecl(
            annotations: opDecl.annotations,
            visibility: opDecl.visibility,
            op: opDecl.op,
            params: try rewriteParams(opDecl.params),
            returnType: try rewriteType(opDecl.returnType),
            isSingleExprBody: opDecl.isSingleExprBody,
            body: try rewriteStmts(opDecl.body),
            whereDecls: try rewriteStmts(opDecl.whereDecls),
            docComment: opDecl.docComment
        )
    }

    // MARK: - Shared Child Mapping Helpers

    // These one-line list mappers keep the recursive `mapChildren` dispatchers
    // (and the declaration helpers above) free of repeated `map { try ... }`
    // closures, so a child-mapping rule only needs to change in one place.

    fileprivate mutating func rewriteTypeParams(_ typeParams: [LilaTypeParam]) throws -> [LilaTypeParam] {
        try typeParams.map { try rewriteTypeParam($0) }
    }

    fileprivate mutating func rewriteParams(_ params: [LilaParam]) throws -> [LilaParam] {
        try params.map { try rewriteParam($0) }
    }

    fileprivate mutating func rewriteCallArgs(_ args: [LilaCallArg]) throws -> [LilaCallArg] {
        try args.map { try rewriteCallArg($0) }
    }

    fileprivate mutating func rewriteExprs(_ exprs: [LilaExpr]) throws -> [LilaExpr] {
        try exprs.map { try rewriteExpr($0) }
    }

    fileprivate mutating func rewriteTypes(_ types: [LilaType]) throws -> [LilaType] {
        try types.map { try rewriteType($0) }
    }

    fileprivate mutating func rewriteConformances(_ conformances: [LilaTypespecRef]) throws -> [LilaTypespecRef] {
        try conformances.map { try rewriteTypespecRef($0) }
    }

    fileprivate mutating func rewriteObjectMethods(_ methods: [LilaObjectMethod]) throws -> [LilaObjectMethod] {
        try methods.map { try rewriteObjectMethod($0) }
    }

    fileprivate mutating func rewriteOperatorDecls(_ operators: [LilaOperatorDecl]) throws -> [LilaOperatorDecl] {
        try operators.map { try rewriteOperatorDecl($0) }
    }

    fileprivate mutating func rewriteStructFields(_ fields: [LilaStructField]) throws -> [LilaStructField] {
        try fields.map { try rewriteStructField($0) }
    }

    /// Shared by struct declarations and union variant fields so both positions
    /// rewrite a field's type identically.
    fileprivate mutating func rewriteStructField(_ field: LilaStructField) throws -> LilaStructField {
        LilaStructField(name: field.name, type: try rewriteType(field.type))
    }

    fileprivate mutating func rewriteAssociatedTypes(
        _ bindings: [LilaAssociatedTypeBinding]
    ) throws -> [LilaAssociatedTypeBinding] {
        try bindings.map { try rewriteAssociatedTypeBinding($0) }
    }

    /// Shared by union and object declarations, which both carry associated-type bindings.
    fileprivate mutating func rewriteAssociatedTypeBinding(
        _ binding: LilaAssociatedTypeBinding
    ) throws -> LilaAssociatedTypeBinding {
        LilaAssociatedTypeBinding(name: binding.name, type: try rewriteType(binding.type))
    }

    fileprivate mutating func rewriteTypespecMembers(_ members: [LilaTypespecMember]) throws -> [LilaTypespecMember] {
        try members.map { try rewriteTypespecMember($0) }
    }

    /// Behavioral-typespec member mapping, extracted from
    /// `defaultRewriteTypespecExpr` to keep that recursive frame small.
    fileprivate mutating func rewriteTypespecMember(_ member: LilaTypespecMember) throws -> LilaTypespecMember {
        switch member {
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .method(
                annotations: annotations,
                isMutating: isMutating,
                isConsuming: isConsuming,
                name: name,
                typeParams: try typeParams.map { try rewriteTypeParam($0) },
                params: try rewriteParams(params),
                returnType: try rewriteType(returnType),
                defaultImpl: try rewriteTypespecDefaultBody(defaultImpl)
            )
        case .field(let isMutable, let name, let type):
            return .field(isMutable: isMutable, name: name, type: try rewriteType(type))
        case .operatorReq(let annotations, let op, let params, let returnType, let defaultImpl):
            return .operatorReq(
                annotations: annotations,
                op: op,
                params: try rewriteParams(params),
                returnType: try rewriteType(returnType),
                defaultImpl: try rewriteTypespecDefaultBody(defaultImpl)
            )
        case .associatedType(let name, let constraint):
            return .associatedType(
                name: name,
                constraint: try constraint.map { try rewriteTypespecExpr($0) }
            )
        case .staticMethod(let annotations, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .staticMethod(
                annotations: annotations,
                name: name,
                typeParams: try typeParams.map { try rewriteTypeParam($0) },
                params: try rewriteParams(params),
                returnType: try rewriteType(returnType),
                defaultImpl: try rewriteTypespecDefaultBody(defaultImpl)
            )
        case .staticConstant(let name, let type):
            return .staticConstant(name: name, type: try rewriteType(type))
        }
    }

    fileprivate mutating func rewriteTypespecDefaultBody(_ body: LilaTypespecDefaultBody?) throws -> LilaTypespecDefaultBody? {
        guard var body else { return nil }
        body.body = try rewriteStmts(body.body)
        return body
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

        case .allowWarnings(let payload):
            try visitor.walk(payload.stmt)

        case .moduleDecl(_, _, let body, _):
            try visitor.walk(body)

        case .letDecl(_, _, _, let value),
             .letDestructure(_, _, _, let value),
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

        case .ifElse(let cond, let thenBranch, let elseBranch, _):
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

        case .forEachLoop(_, _, let collection, let body),
             .forEachPatternLoop(_, _, let collection, let body):
            try visitor.walk(collection)
            try visitor.walk(body)

        case .funcDecl(_, _, _, _, _, let params, _, _, let body, let whereDecls):
            try walkParamDefaults(&visitor, params: params)
            try visitor.walk(body)
            try visitor.walk(whereDecls)

        case .returnStmt(let expr):
            if let expr {
                try visitor.walk(expr)
            }

        case .block(let body), .comptimeBlock(let body):
            try visitor.walk(body)

        case .comptimeIf(let payload):
            for branch in payload.branches {
                try visitor.walk(branch.condition)
                try visitor.walk(branch.body)
            }
            if let elseBranch = payload.elseBranch {
                try visitor.walk(elseBranch)
            }

        case .comptimeMatch(let payload):
            try visitor.walk(payload.subject)
            for arm in payload.arms {
                if let guardExpr = arm.guardExpr {
                    try visitor.walk(guardExpr)
                }
                try visitor.walk(arm.body)
            }

        case .structDecl(_, _, _, _, _, _, let deinitBody):
            if let deinitBody {
                try visitor.walk(deinitBody)
            }

        case .unionDecl(_, _, _, _, _, _, _, let methods, let operators):
            try walkMethodsAndOperators(&visitor, methods: methods, operators: operators)

        case .matchStmt(let subject, let arms):
            try visitor.walk(subject)
            for arm in arms {
                if let guardExpr = arm.guardExpr {
                    try visitor.walk(guardExpr)
                }
                try visitor.walk(arm.body)
            }

        case .objectDecl(_, _, _, _, _, _, _, _, _, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
            try walkObjectDeclChildren(
                &visitor,
                fields: fields,
                initializer: initializer,
                deinitDecl: deinitDecl,
                methods: methods,
                operators: operators,
                whereDecls: whereDecls
            )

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
            // Non-optional compatibility path: `mapChildrenRemovable` propagates
            // removal through this wrapper; direct callers get an empty block.
            guard let mapped = try rewriter.rewriteStmt(inner) else {
                return .block([])
            }
            return .documented(doc: doc, stmt: mapped)

        case .allowWarnings(let payload):
            guard let mapped = try rewriter.rewriteStmt(payload.stmt) else {
                return .block([])
            }
            return .allowWarnings(AllowWarningsPayload(allowedWarnings: payload.allowedWarnings, stmt: mapped))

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

        case .letDestructure(let visibility, let pattern, let type, let value):
            return .letDestructure(
                visibility: visibility,
                pattern: try rewriter.rewritePattern(pattern),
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

        case .ifElse(let cond, let thenBranch, let elseBranch, let isElseIf):
            return .ifElse(
                cond: try rewriter.rewriteExpr(cond),
                thenBranch: try rewriter.rewriteStmts(thenBranch),
                elseBranch: try elseBranch.map { try rewriter.rewriteStmts($0) },
                isElseIf: isElseIf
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

        case .forEachPatternLoop(let pattern, let mode, let collection, let body):
            return .forEachPatternLoop(
                pattern: try rewriter.rewritePattern(pattern),
                mode: mode,
                collection: try rewriter.rewriteExpr(collection),
                body: try rewriter.rewriteStmts(body)
            )

        case .funcDecl(let visibility, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            return .funcDecl(
                visibility: visibility,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                params: try rewriter.rewriteParams(params),
                returnType: try rewriter.rewriteType(returnType),
                isSingleExprBody: isSingleExprBody,
                body: try rewriter.rewriteStmts(body),
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try rewriter.rewriteExpr($0) })

        case .block(let body):
            return .block(try rewriter.rewriteStmts(body))

        case .comptimeBlock(let body):
            return .comptimeBlock(try rewriter.rewriteStmts(body))

        case .comptimeIf(let payload):
            let mappedBranches = try payload.branches.map { branch in
                ComptimeIfBranch(
                    condition: try rewriter.rewriteExpr(branch.condition),
                    body: try rewriter.rewriteStmts(branch.body),
                    conditionSpan: branch.conditionSpan
                )
            }
            let mappedElse = try payload.elseBranch.map { try rewriter.rewriteStmts($0) }
            return .comptimeIf(payload.with(branches: mappedBranches, elseBranch: .some(mappedElse)))

        case .comptimeMatch(let payload):
            let mappedSubject = try rewriter.rewriteExpr(payload.subject)
            let mappedArms = try payload.arms.map { arm in
                LilaMatchArm(
                    pattern: try rewriter.rewritePattern(arm.pattern),
                    guardExpr: try arm.guardExpr.map { try rewriter.rewriteExpr($0) },
                    body: try rewriter.rewriteStmts(arm.body),
                    borrowedBindings: arm.borrowedBindings
                )
            }
            return .comptimeMatch(payload.with(subject: mappedSubject, arms: mappedArms))

        case .structDecl(let visibility, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
            return .structDecl(
                visibility: visibility,
                isLocal: isLocal,
                name: name,
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                conformances: try rewriter.rewriteConformances(conformances),
                fields: try rewriter.rewriteStructFields(fields),
                deinitBody: try deinitBody.map { try rewriter.rewriteStmts($0) }
            )

        case .unionDecl(let visibility, let annotations, let name, let typeParams, let conformances, let variants, let associatedTypes, let methods, let operators):
            return .unionDecl(
                visibility: visibility,
                annotations: annotations,
                name: name,
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                conformances: try rewriter.rewriteConformances(conformances),
                variants: try variants.map { variant in
                    LilaUnionVariant(
                        name: variant.name,
                        fields: try rewriter.rewriteStructFields(variant.fields)
                    )
                },
                associatedTypes: try rewriter.rewriteAssociatedTypes(associatedTypes),
                methods: try rewriter.rewriteObjectMethods(methods),
                operators: try rewriter.rewriteOperatorDecls(operators)
            )

        case .matchStmt(let subject, let arms):
            let mappedSubject = try rewriter.rewriteExpr(subject)
            let mappedArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: try rewriter.rewritePattern(arm.pattern),
                    guardExpr: try arm.guardExpr.map { try rewriter.rewriteExpr($0) },
                    body: try rewriter.rewriteStmts(arm.body),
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
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                conformances: try rewriter.rewriteConformances(conformances),
                associatedTypes: try rewriter.rewriteAssociatedTypes(associatedTypes),
                fields: try fields.map { try rewriter.rewriteObjectField($0) },
                initializer: try initializer.map { try rewriter.rewriteObjectInit($0) },
                deinitDecl: try deinitDecl.map { try rewriter.rewriteObjectDeinit($0) },
                methods: try rewriter.rewriteObjectMethods(methods),
                operators: try rewriter.rewriteOperatorDecls(operators),
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .newtypeDecl(let visibility, let name, let underlyingType, let conformances):
            return .newtypeDecl(
                visibility: visibility,
                name: name,
                underlyingType: try rewriter.rewriteType(underlyingType),
                conformances: try rewriter.rewriteConformances(conformances)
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
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                targetType: try rewriter.rewriteType(targetType)
            )

        case .typespecDecl(let visibility, let name, let isSealed, let typeParams, let permittedTypes, let body):
            return .typespecDecl(
                visibility: visibility,
                name: name,
                isSealed: isSealed,
                typeParams: try rewriter.rewriteTypeParams(typeParams),
                permittedTypes: permittedTypes,
                body: try body.map { try rewriter.rewriteTypespecExpr($0) }
            )

        case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            let mappedCaptures = try captures.map { cap -> LilaCaptureSpec in
                if case .aliasExpr(let alias, let initExpr, let isMut) = cap {
                    return .aliasExpr(alias: alias, expr: try rewriter.rewriteExpr(initExpr), isMutable: isMut)
                }
                return cap
            }
            return .closureDecl(
                annotations: annotations,
                name: name,
                captures: mappedCaptures,
                params: try rewriter.rewriteParams(params),
                returnType: try returnType.map { try rewriter.rewriteType($0) },
                isSingleExprBody: isSingleExprBody,
                body: try rewriter.rewriteStmts(body),
                whereDecls: try rewriter.rewriteStmts(whereDecls)
            )

        case .stmtWithWhere(let inner, let whereDecls):
            // Non-optional compatibility path: a removed inner statement takes its
            // scoped `where` declarations with it and leaves an empty block.
            guard let mapped = try rewriter.rewriteStmt(inner) else {
                return .block([])
            }
            return .stmtWithWhere(stmt: mapped, whereDecls: try rewriter.rewriteStmts(whereDecls))

        case .expr(let expr):
            return .expr(try rewriter.rewriteExpr(expr))
        }
    }

    /// Child mapping with a removal channel: unlike `mapChildren`, wrappers such as
    /// `.documented` and `.stmtWithWhere` return `nil` when their wrapped statement is
    /// removed so `rewriteStmts` drops the whole wrapper (including scoped `where`
    /// declarations) instead of leaving a residual empty block.
    public func mapChildrenRemovable(_ rewriter: inout some LilaASTRewriter) throws -> LilaStmt? {
        switch self {
        case .documented(let doc, let inner):
            guard let mapped = try rewriter.rewriteStmt(inner) else { return nil }
            return .documented(doc: doc, stmt: mapped)
        case .allowWarnings(let payload):
            guard let mapped = try rewriter.rewriteStmt(payload.stmt) else { return nil }
            return .allowWarnings(AllowWarningsPayload(allowedWarnings: payload.allowedWarnings, stmt: mapped))
        case .stmtWithWhere(let inner, let whereDecls):
            guard let mapped = try rewriter.rewriteStmt(inner) else { return nil }
            return .stmtWithWhere(stmt: mapped, whereDecls: try rewriter.rewriteStmts(whereDecls))
        default:
            return try mapChildren(&rewriter)
        }
    }

    /// Walks default expressions on callable parameters without enlarging parent frames.
    private func walkParamDefaults(
        _ visitor: inout some LilaASTVisitor,
        params: [LilaParam]
    ) throws {
        for param in params {
            if let defaultValue = param.defaultValue {
                try visitor.walk(defaultValue)
            }
        }
    }

    /// Walks the member bodies shared by union and object declarations.
    private func walkMethodsAndOperators(
        _ visitor: inout some LilaASTVisitor,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl]
    ) throws {
        for method in methods {
            try walkParamDefaults(&visitor, params: method.params)
            try visitor.walk(method.body)
            try visitor.walk(method.whereDecls)
        }
        for opDecl in operators {
            try visitor.walk(opDecl.body)
            try visitor.walk(opDecl.whereDecls)
        }
    }

    /// Walks object-specific children: field defaults, initializer/deinit bodies and
    /// `where` declarations. Extracted so the recursive `walkChildren` frame stays small.
    private func walkObjectDeclChildren(
        _ visitor: inout some LilaASTVisitor,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt]
    ) throws {
        for field in fields {
            if let defaultValue = field.defaultValue {
                try visitor.walk(defaultValue)
            }
        }
        if let initializer {
            try walkParamDefaults(&visitor, params: initializer.params)
            try visitor.walk(initializer.body)
            try visitor.walk(initializer.whereDecls)
        }
        if let deinitDecl {
            try visitor.walk(deinitDecl.body)
            try visitor.walk(deinitDecl.whereDecls)
        }
        try walkMethodsAndOperators(&visitor, methods: methods, operators: operators)
        try visitor.walk(whereDecls)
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

        case .interpolatedString(let parts):
            for part in parts {
                if case .expression(let inner, _) = part {
                    try visitor.walk(inner)
                }
            }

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

        case .methodCall(let target, _, let args),
             .genericMethodCall(let target, _, _, let args):
            try visitor.walk(target)
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .qualifiedGenericCall(_, _, _, _, let args):
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .callValue(let callee, let args):
            try visitor.walk(callee)
            for arg in args {
                try visitor.walk(arg.expr)
            }

        case .tupleLiteral(let elems),
             .arrayLiteral(let elems),
             .unopenedArrayLiteral(let elems),
             .constructBuffer(let elems, _),
             .intrinsicCall(_, _, let elems),
             .reflectCall(_, _, let elems),
             .createInvocation(_, let elems, _, _):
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

        case .interpolatedString(let parts):
            return .interpolatedString(try parts.map { part in
                switch part {
                case .literal(let text): return .literal(text)
                case .expression(let inner, let isDebug):
                    return .expression(try rewriter.rewriteExpr(inner), isDebug: isDebug)
                }
            })

        case .call(let name, let args):
            return .call(name: name, args: try rewriter.rewriteCallArgs(args))

        case .genericCall(let name, let typeArgs, let args):
            return .genericCall(
                name: name,
                typeArgs: try rewriter.rewriteTypes(typeArgs),
                args: try rewriter.rewriteCallArgs(args)
            )

        case .memberAccess(let target, let member):
            return .memberAccess(target: try rewriter.rewriteExpr(target), member: member)

        case .methodCall(let target, let method, let args):
            return .methodCall(
                target: try rewriter.rewriteExpr(target),
                method: method,
                args: try rewriter.rewriteCallArgs(args)
            )

        case .genericMethodCall(let target, let method, let typeArgs, let args):
            return .genericMethodCall(
                target: try rewriter.rewriteExpr(target),
                method: method,
                typeArgs: try rewriter.rewriteTypes(typeArgs),
                args: try rewriter.rewriteCallArgs(args)
            )

        case .qualifiedGenericCall(let typeName, let typeArgs, let method, let methodTypeArgs, let args):
            return .qualifiedGenericCall(
                typeName: typeName,
                typeArgs: try rewriter.rewriteTypes(typeArgs),
                method: method,
                methodTypeArgs: try rewriter.rewriteTypes(methodTypeArgs),
                args: try rewriter.rewriteCallArgs(args)
            )

        case .callValue(let callee, let args):
            return .callValue(
                callee: try rewriter.rewriteExpr(callee),
                args: try rewriter.rewriteCallArgs(args)
            )

        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            return .qualifiedVariant(
                typeName: typeName,
                typeArgs: try rewriter.rewriteTypes(typeArgs),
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
                args: try rewriter.rewriteCallArgs(args)
            )

        case .tupleLiteral(let elems):
            return .tupleLiteral(try rewriter.rewriteExprs(elems))

        case .arrayLiteral(let elems):
            return .arrayLiteral(try rewriter.rewriteExprs(elems))

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try rewriter.rewriteExprs(elems))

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
                typeArgs: try rewriter.rewriteTypes(typeArgs),
                args: try rewriter.rewriteExprs(args)
            )

        case .constructBuffer(let elements, let capacity):
            return .constructBuffer(elements: try rewriter.rewriteExprs(elements), capacity: capacity)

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
                args: try rewriter.rewriteExprs(args)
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

        case .createInvocation(let functionName, let args, let movedVars, let defaultArgIndices):
            return .createInvocation(
                functionName: functionName,
                args: try rewriter.rewriteExprs(args),
                movedVars: movedVars,
                defaultArgIndices: defaultArgIndices
            )

        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(try rewriter.rewriteExpr(inner), targetResultType: targetResultType)

        case .closureExpr(let annotations, let captures, let params, let returnType, let isSingleExprBody, let body):
            let mappedCaptures = try captures.map { cap -> LilaCaptureSpec in
                if case .aliasExpr(let alias, let initExpr, let isMut) = cap {
                    return .aliasExpr(alias: alias, expr: try rewriter.rewriteExpr(initExpr), isMutable: isMut)
                }
                return cap
            }
            return .closureExpr(
                annotations: annotations,
                captures: mappedCaptures,
                params: try rewriter.rewriteParams(params),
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
                    isOwnedMove: $0.isOwnedMove,
                    isMutable: $0.isMutable
                )
            }
            return .loweredClosure(
                name: name,
                annotations: annotations,
                captures: mappedCaptures,
                params: try rewriter.rewriteParams(params),
                returnType: try rewriter.rewriteType(returnType),
                body: try rewriter.rewriteStmts(body)
            )

        case .optionalTake(let target, let unionType):
            return .optionalTake(
                target: try rewriter.rewriteExpr(target),
                unionType: try rewriter.rewriteType(unionType)
            )
        }
    }
}
