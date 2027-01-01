// ASTExprAndStmt.swift
//
// Primary surface LILA AST expression (`LilaExpr` / `SurfaceExpr`) and statement
// (`LilaStmt` / `SurfaceStmt`) enums along with convenience factory helpers on `LilaStmt`.
// Surface AST is produced by `LilaParser`, resolved by `LilaModuleSystem`, and
// transformed by `LilaTypeChecker` before lowering to `LoweredAST`.

/// Surface expression AST produced by `LilaParser` and consumed by `LilaModuleSystem` / `LilaTypeChecker`.
public typealias SurfaceExpr = LilaExpr
/// Surface statement AST produced by `LilaParser` and consumed by `LilaModuleSystem` / `LilaTypeChecker`.
public typealias SurfaceStmt = LilaStmt

/// One part of an opted-in `fmt"..."` interpolated string literal.
public indirect enum LilaInterpolatedPart: Equatable, Sendable {
    case literal(String)
    case expression(LilaExpr, isDebug: Bool)
}

public indirect enum LilaExpr: Equatable, Sendable {
    case intLiteral(String)
    case floatLiteral(String)
    case int8(Int8)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case uint8(UInt8)
    case uint16(UInt16)
    case uint32(UInt32)
    case uint64(UInt64)
    case float32(Float)
    case float64(Double)
    case numericConvert(target: LilaType, expr: LilaExpr)
    case string(String)
    case interpolatedString([LilaInterpolatedPart])
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaUnaryOp, expr: LilaExpr)
    case binary(op: LilaBinaryOp, lhs: LilaExpr, rhs: LilaExpr)
    case call(name: String, args: [LilaCallArg])
    case genericCall(name: String, typeArgs: [LilaType], args: [LilaCallArg])
    case memberAccess(target: LilaExpr, member: String)
    case methodCall(target: LilaExpr, method: String, args: [LilaCallArg])
    /// Generic method call `target.method<TypeArgs>(args...)` before type checking /
    /// specialization. A concrete generic method call is lowered to a specialized
    /// `methodCall`; an abstract/generic template retains this node until substitution.
    case genericMethodCall(target: LilaExpr, method: String, typeArgs: [LilaType], args: [LilaCallArg])
    /// Type-qualified generic call `Owner<OwnerArgs>.method<MethodArgs>(args...)`.
    case qualifiedGenericCall(typeName: String, typeArgs: [LilaType], method: String, methodTypeArgs: [LilaType], args: [LilaCallArg])
    /// Call of a function-valued expression, e.g. `getOperation()(1, 2)` or `handler.callback(1)`.
    case callValue(callee: LilaExpr, args: [LilaCallArg])
    /// Lowered reference to a named function by canonical name (produced by the type checker).
    case functionRef(String)
    /// Comptime method-reference value produced for `reflect.*(Type.method)`.
    /// Handled as a first-class reference kind, never as a synthetic function alias.
    case methodReference(String)
    /// Explicitly qualified generic union variant syntax, e.g. `Result<Int, String>.Ok(42)` or `List<Int>.Empty`.
    case qualifiedVariant(typeName: String, typeArgs: [LilaType], variant: String, args: [LilaCallArg]?)
    /// Module-resolved candidate unions for an unqualified variant expression/call.
    case variantCandidates(unionNames: [String], variant: String, args: [LilaCallArg]?)
    /// Lowered union value construction (produced by the type checker).
    case constructUnion(typeName: String, variant: String, args: [LilaCallArg])
    /// Tuple literal `(e1, e2, ...)` (arity >= 2).
    case tupleLiteral([LilaExpr])
    /// Array literal `[e1, e2, ...]`.
    case arrayLiteral([LilaExpr])
    /// Array literal `[e1, e2, ...]` parsed where `Collections.Array` was not opened in scope (valid only with an explicit expected array type).
    case unopenedArrayLiteral([LilaExpr])
    /// Subscript access `target[index]`.
    case subscriptAccess(target: LilaExpr, index: LilaExpr)
    /// Range expression `start..end` or `start..<end`.
    case rangeExpr(start: LilaExpr, end: LilaExpr, isInclusive: Bool)
    /// Bracket range slice expression `target[start..]`, `target[..<end]`, `target[..end]`, `target[..]`.
    case rangeSlice(target: LilaExpr, start: LilaExpr?, end: LilaExpr?, isInclusive: Bool)
    /// Lowered runtime/compiler intrinsic call (e.g. `__bufAlloc`, `__bufGet`, `__bufSet`, `__bufClear`, `__trap`).
    case intrinsicCall(name: String, typeArgs: [LilaType], args: [LilaExpr])
    /// Lowered contiguous buffer literal (used for array literals and folded comptime collections).
    case constructBuffer(elements: [LilaExpr], capacity: Int)
    /// Lowered direct object construction bypassing `init` visibility (used for array literals and comptime folding).
    case constructObjectDirect(typeName: String, fields: [LilaFieldInit])
    /// `comptime <expr>` — evaluated during compilation and replaced by a constant literal.
    case comptimeExpr(LilaExpr)
    /// `compileError(msg)` — aborts compilation with a user diagnostic message during comptime evaluation.
    case compileError(LilaExpr)
    /// `reflect.<method>(arg0, ...)` — compile-time reflection query.
    case reflectCall(method: String, targetType: LilaType?, args: [LilaExpr])
    /// Explicit ownership transfer prefix `take expr` (outside calls, or lowered from `return singlePtr`).
    case take(LilaExpr)
    /// Explicit mutable local borrow prefix `mut expr` on the RHS of a `let m: mut T := mut x` binding.
    case mutBorrow(LilaExpr)
    /// Lowered heap allocation of a newly constructed value into a persistent pointer.
    case allocPointer(kind: LilaPointerKind, value: LilaExpr)
    /// Lowered pointer conversion (freeze `single -> multiple`, or drop `mut` on `single`),
    /// re-tagging the runtime pointer kind on the same heap box without running cleanup.
    case convertPointer(kind: LilaPointerKind, expr: LilaExpr)
    /// `invocation f(args...)` — parsed deferred invocation expression.
    case invocation(LilaExpr)
    /// Lowered invocation creation: evaluates `args` left-to-right before committing `movedVars`.
    case createInvocation(functionName: String, args: [LilaExpr], movedVars: [LilaMovedArgInfo], defaultArgIndices: [Int])
    /// Prefix error-propagation expression `try expr` (type checker sets `targetResultType` to enclosing mangled `Result` name).
    case tryExpr(LilaExpr, targetResultType: String?)
    /// Inline closure expression `[@pure] fn [captures...] (params) [-> Ret] { ... } | = expr`.
    case closureExpr(
        annotations: LilaAnnotations,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt]
    )
    /// Type-checked, lowered closure expression produced by `LilaTypeChecker`.
    case loweredClosure(
        name: String,
        annotations: LilaAnnotations,
        captures: [LilaLoweredCapture],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    )
    /// Lowered `Optional<T>.take()` destructive swap with `None`.
    case optionalTake(target: LilaExpr, unionType: LilaType)
}

/// A single `if` or `else if` branch inside a `comptime if` statement.
public struct ComptimeIfBranch: Equatable, Sendable {
    public let condition: LilaExpr
    public let body: [LilaStmt]
    public let conditionSpan: SourceSpan?

    public init(condition: LilaExpr, body: [LilaStmt], conditionSpan: SourceSpan? = nil) {
        self.condition = condition
        self.body = body
        self.conditionSpan = conditionSpan
    }

    public static func == (lhs: ComptimeIfBranch, rhs: ComptimeIfBranch) -> Bool {
        lhs.condition == rhs.condition && lhs.body == rhs.body
    }
}

/// A deferred `where`-prefix rewrite attached to an unelaborated `comptime if`/`comptime match`.
public struct WherePrefixRewrite: Equatable, Sendable {
    public let from: String
    public let to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

/// Indirect boxed payload for a body-level `comptime if` statement.
/// Keeping this reference-backed prevents enlarging `LilaStmt` and preserves `-Onone` stack headroom.
public final class ComptimeIfPayload: Equatable, Sendable {
    public let branches: [ComptimeIfBranch]
    public let elseBranch: [LilaStmt]?
    public let stmtSpan: SourceSpan?
    public let resolutionContextID: Int?
    public let typeSubstitutions: [String: LilaType]
    public let selfTypeSubstitution: LilaType?
    public let wherePrefixRewrites: [WherePrefixRewrite]
    public let localNominalMonoPrefix: String?

    public init(
        branches: [ComptimeIfBranch],
        elseBranch: [LilaStmt]? = nil,
        stmtSpan: SourceSpan? = nil,
        resolutionContextID: Int? = nil,
        typeSubstitutions: [String: LilaType] = [:],
        selfTypeSubstitution: LilaType? = nil,
        wherePrefixRewrites: [WherePrefixRewrite] = [],
        localNominalMonoPrefix: String? = nil
    ) {
        self.branches = branches
        self.elseBranch = elseBranch
        self.stmtSpan = stmtSpan
        self.resolutionContextID = resolutionContextID
        self.typeSubstitutions = typeSubstitutions
        self.selfTypeSubstitution = selfTypeSubstitution
        self.wherePrefixRewrites = wherePrefixRewrites
        self.localNominalMonoPrefix = localNominalMonoPrefix
    }

    public static func == (lhs: ComptimeIfPayload, rhs: ComptimeIfPayload) -> Bool {
        lhs.branches == rhs.branches && lhs.elseBranch == rhs.elseBranch
    }

    public func with(
        branches: [ComptimeIfBranch]? = nil,
        elseBranch: [LilaStmt]?? = nil
    ) -> ComptimeIfPayload {
        ComptimeIfPayload(
            branches: branches ?? self.branches,
            elseBranch: elseBranch ?? self.elseBranch,
            stmtSpan: stmtSpan,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func withResolutionContext(_ id: Int) -> ComptimeIfPayload {
        ComptimeIfPayload(
            branches: branches,
            elseBranch: elseBranch,
            stmtSpan: stmtSpan,
            resolutionContextID: id,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func applyingSubstitution(map: [String: LilaType], selfType: LilaType?) -> ComptimeIfPayload {
        guard !map.isEmpty || selfType != nil else { return self }
        var merged = composeTypeSubstitutions(existing: typeSubstitutions, incoming: map, selfType: selfType)
        if merged.isEmpty { merged = typeSubstitutions }
        let resolvedSelf: LilaType? = selfTypeSubstitution.map {
            LilaTypeChecker.substituteTypeRaw($0, map: map, selfType: selfType)
        } ?? selfType
        return ComptimeIfPayload(
            branches: branches,
            elseBranch: elseBranch,
            stmtSpan: stmtSpan,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: merged,
            selfTypeSubstitution: resolvedSelf,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func addingWherePrefixRewrite(from: String, to: String) -> ComptimeIfPayload {
        guard from != to else { return self }
        var updated = wherePrefixRewrites
        updated.append(WherePrefixRewrite(from: from, to: to))
        return ComptimeIfPayload(
            branches: branches,
            elseBranch: elseBranch,
            stmtSpan: stmtSpan,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: updated,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func withLocalNominalMonoPrefix(_ prefix: String) -> ComptimeIfPayload {
        ComptimeIfPayload(
            branches: branches,
            elseBranch: elseBranch,
            stmtSpan: stmtSpan,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: prefix
        )
    }
}

/// Indirect boxed payload for a body-level statement-only `comptime match` statement.
public final class ComptimeMatchPayload: Equatable, Sendable {
    public let subject: LilaExpr
    public let arms: [LilaMatchArm]
    public let stmtSpan: SourceSpan?
    public let subjectSpan: SourceSpan?
    public let armPatternSpans: [SourceSpan?]
    public let armGuardSpans: [SourceSpan?]
    public let resolutionContextID: Int?
    public let typeSubstitutions: [String: LilaType]
    public let selfTypeSubstitution: LilaType?
    public let wherePrefixRewrites: [WherePrefixRewrite]
    public let localNominalMonoPrefix: String?

    public init(
        subject: LilaExpr,
        arms: [LilaMatchArm],
        stmtSpan: SourceSpan? = nil,
        subjectSpan: SourceSpan? = nil,
        armPatternSpans: [SourceSpan?] = [],
        armGuardSpans: [SourceSpan?] = [],
        resolutionContextID: Int? = nil,
        typeSubstitutions: [String: LilaType] = [:],
        selfTypeSubstitution: LilaType? = nil,
        wherePrefixRewrites: [WherePrefixRewrite] = [],
        localNominalMonoPrefix: String? = nil
    ) {
        self.subject = subject
        self.arms = arms
        self.stmtSpan = stmtSpan
        self.subjectSpan = subjectSpan
        self.armPatternSpans = armPatternSpans
        self.armGuardSpans = armGuardSpans
        self.resolutionContextID = resolutionContextID
        self.typeSubstitutions = typeSubstitutions
        self.selfTypeSubstitution = selfTypeSubstitution
        self.wherePrefixRewrites = wherePrefixRewrites
        self.localNominalMonoPrefix = localNominalMonoPrefix
    }

    public static func == (lhs: ComptimeMatchPayload, rhs: ComptimeMatchPayload) -> Bool {
        lhs.subject == rhs.subject && lhs.arms == rhs.arms
    }

    public func with(
        subject: LilaExpr? = nil,
        arms: [LilaMatchArm]? = nil
    ) -> ComptimeMatchPayload {
        ComptimeMatchPayload(
            subject: subject ?? self.subject,
            arms: arms ?? self.arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: armPatternSpans,
            armGuardSpans: armGuardSpans,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func withResolutionContext(_ id: Int) -> ComptimeMatchPayload {
        ComptimeMatchPayload(
            subject: subject,
            arms: arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: armPatternSpans,
            armGuardSpans: armGuardSpans,
            resolutionContextID: id,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func applyingSubstitution(map: [String: LilaType], selfType: LilaType?) -> ComptimeMatchPayload {
        guard !map.isEmpty || selfType != nil else { return self }
        var merged = composeTypeSubstitutions(existing: typeSubstitutions, incoming: map, selfType: selfType)
        if merged.isEmpty { merged = typeSubstitutions }
        let resolvedSelf: LilaType? = selfTypeSubstitution.map {
            LilaTypeChecker.substituteTypeRaw($0, map: map, selfType: selfType)
        } ?? selfType
        return ComptimeMatchPayload(
            subject: subject,
            arms: arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: armPatternSpans,
            armGuardSpans: armGuardSpans,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: merged,
            selfTypeSubstitution: resolvedSelf,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func addingWherePrefixRewrite(from: String, to: String) -> ComptimeMatchPayload {
        guard from != to else { return self }
        var updated = wherePrefixRewrites
        updated.append(WherePrefixRewrite(from: from, to: to))
        return ComptimeMatchPayload(
            subject: subject,
            arms: arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: armPatternSpans,
            armGuardSpans: armGuardSpans,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: updated,
            localNominalMonoPrefix: localNominalMonoPrefix
        )
    }

    public func withLocalNominalMonoPrefix(_ prefix: String) -> ComptimeMatchPayload {
        ComptimeMatchPayload(
            subject: subject,
            arms: arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: armPatternSpans,
            armGuardSpans: armGuardSpans,
            resolutionContextID: resolutionContextID,
            typeSubstitutions: typeSubstitutions,
            selfTypeSubstitution: selfTypeSubstitution,
            wherePrefixRewrites: wherePrefixRewrites,
            localNominalMonoPrefix: prefix
        )
    }
}

private func composeTypeSubstitutions(
    existing: [String: LilaType],
    incoming: [String: LilaType],
    selfType: LilaType?
) -> [String: LilaType] {
    var result: [String: LilaType] = [:]
    result.reserveCapacity(existing.count + incoming.count)
    for (k, v) in existing {
        result[k] = LilaTypeChecker.substituteTypeRaw(v, map: incoming, selfType: selfType)
    }
    for (k, v) in incoming where result[k] == nil {
        result[k] = v
    }
    return result
}

public indirect enum LilaStmt: Equatable, Sendable {
    case strictnessDirective(LilaStrictnessLevel)
    case documented(doc: String, stmt: LilaStmt)
    case moduleHeader(visibility: LilaVisibility?, path: [String])
    case moduleDecl(visibility: LilaVisibility, path: [String], body: [LilaStmt], strictness: LilaStrictnessLevel?)
    case openDecl(isPublic: Bool, path: [String], kind: LilaOpenKind)
    case letDecl(visibility: LilaVisibility, name: String, type: LilaType?, value: LilaExpr)
    /// Destructuring `let (a, b[: Type]) := expr` (tuple patterns only).
    case letDestructure(visibility: LilaVisibility, pattern: LilaPattern, type: LilaType?, value: LilaExpr)
    case varDecl(name: String, type: LilaType?, value: LilaExpr)
    case assignment(name: String, value: LilaExpr)
    case memberAssignment(target: LilaExpr, member: String, value: LilaExpr)
    case subscriptAssignment(target: LilaExpr, index: LilaExpr, value: LilaExpr)
    case ifElse(cond: LilaExpr, thenBranch: [LilaStmt], elseBranch: [LilaStmt]?, isElseIf: Bool = false)
    case whileLoop(cond: LilaExpr, body: [LilaStmt])
    case forLoop(varName: String, start: LilaExpr, end: LilaExpr, body: [LilaStmt])
    case forRangeLoop(varName: String, start: LilaExpr, end: LilaExpr, isInclusive: Bool, body: [LilaStmt])
    case forEachLoop(varName: String, mode: LilaForEachMode = .value, collection: LilaExpr, body: [LilaStmt])
    /// Tuple-destructuring `for [view|mut] (pattern) in collection { ... }`.
    case forEachPatternLoop(pattern: LilaPattern, mode: LilaForEachMode = .value, collection: LilaExpr, body: [LilaStmt])
    case breakStmt
    case continueStmt
    case funcDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt]
    )
    case returnStmt(LilaExpr?)
    case block([LilaStmt])
    case structDecl(
        visibility: LilaVisibility,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?
    )
    case unionDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl]
    )
    case matchStmt(subject: LilaExpr, arms: [LilaMatchArm])
    case objectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt]
    )
    case newtypeDecl(
        visibility: LilaVisibility,
        name: String,
        underlyingType: LilaType,
        conformances: [LilaTypespecRef]
    )
    case aliasDecl(visibility: LilaVisibility, name: String, target: String)
    case aliasTypeDecl(visibility: LilaVisibility, name: String, targetType: LilaType)
    /// `alias PairOf<T> = Pair<T, T>` — an alias with type and/or compile-time parameters.
    case genericAliasDecl(visibility: LilaVisibility, name: String, typeParams: [LilaTypeParam], targetType: LilaType)
    case typespecDecl(
        visibility: LilaVisibility,
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?
    )
    case comptimeBlock([LilaStmt])
    case comptimeIf(ComptimeIfPayload)
    case comptimeMatch(ComptimeMatchPayload)
    /// Named closure declaration inside a function body or statement-level `where`.
    case closureDecl(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt]
    )
    /// Expression-bearing statement with an attached statement-level `where` clause.
    case stmtWithWhere(stmt: LilaStmt, whereDecls: [LilaStmt])
    /// Indirect boxed `@allow(...)` warning-suppression wrapper on a declaration or statement.
    case allowWarnings(AllowWarningsPayload)
    case expr(LilaExpr)
}

/// Indirect boxed payload for `@allow(...)` warning suppression on a statement or declaration.
public final class AllowWarningsPayload: Equatable, Sendable {
    public let allowedWarnings: LilaAllowedWarnings
    public let stmt: LilaStmt

    public init(allowedWarnings: LilaAllowedWarnings, stmt: LilaStmt) {
        self.allowedWarnings = allowedWarnings
        self.stmt = stmt
    }

    public static func == (lhs: AllowWarningsPayload, rhs: AllowWarningsPayload) -> Bool {
        lhs.allowedWarnings == rhs.allowedWarnings && lhs.stmt == rhs.stmt
    }
}

extension LilaStmt {
    public static func moduleDecl(visibility: LilaVisibility, path: [String], body: [LilaStmt]) -> LilaStmt {
        .moduleDecl(visibility: visibility, path: path, body: body, strictness: nil)
    }

    /// Peels exactly one `.documented` wrapper. The parser never nests doc
    /// wrappers (a documented statement is not itself documentable), so callers
    /// only need the outer layer; nested wrappers would be left intact.
    public var unwrappingDoc: (doc: String?, stmt: LilaStmt) {
        if case .documented(let doc, let inner) = self {
            return (doc, inner)
        }
        return (nil, self)
    }

    /// Peels any nested `.allowWarnings` wrappers, unioning their warning bitsets.
    public var unwrappingAllow: (allowedWarnings: LilaAllowedWarnings, stmt: LilaStmt) {
        var allowed = LilaAllowedWarnings.empty
        var current = self
        while case .allowWarnings(let payload) = current {
            allowed.formUnion(payload.allowedWarnings)
            current = payload.stmt
        }
        return (allowed, current)
    }

    /// Peels `.documented` and `.allowWarnings` wrappers in either nesting order.
    public var unwrappingDocAndAllow: (doc: String?, allowedWarnings: LilaAllowedWarnings, stmt: LilaStmt) {
        var doc: String? = nil
        var allowed = LilaAllowedWarnings.empty
        var current = self
        while true {
            switch current {
            case .documented(let d, let inner):
                if doc == nil { doc = d }
                current = inner
            case .allowWarnings(let payload):
                allowed.formUnion(payload.allowedWarnings)
                current = payload.stmt
            default:
                return (doc, allowed, current)
            }
        }
    }

    public var isComptimeIf: Bool {
        if case .comptimeIf = self { return true }
        return false
    }

    public static func letDecl(name: String, type: LilaType?, value: LilaExpr) -> LilaStmt {
        .letDecl(visibility: .private, name: name, type: type, value: value)
    }

    public static func funcDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    ) -> LilaStmt {
        .funcDecl(
            visibility: visibility,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            isSingleExprBody: false,
            body: body,
            whereDecls: []
        )
    }

    public static func funcDecl(
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool = false,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .funcDecl(
            visibility: .private,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls
        )
    }

    public static func funcDecl(
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool = false,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        funcDecl(
            annotations: .empty,
            isComptime: false,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls
        )
    }

    public static func funcDecl(
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    ) -> LilaStmt {
        funcDecl(name: name, typeParams: [], params: params, returnType: returnType, body: body)
    }

    public static func structDecl(
        visibility: LilaVisibility,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil
    ) -> LilaStmt {
        .structDecl(visibility: visibility, isLocal: false, name: name, typeParams: typeParams, conformances: conformances, fields: fields, deinitBody: deinitBody)
    }

    public static func structDecl(
        name: String,
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil
    ) -> LilaStmt {
        structDecl(visibility: .private, name: name, typeParams: [], conformances: [], fields: fields, deinitBody: deinitBody)
    }

    public static func objectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt] = []
    ) -> LilaStmt {
        .objectDecl(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: false,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }

    public static func objectDecl(
        name: String,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [LilaObjectMethod]
    ) -> LilaStmt {
        objectDecl(
            visibility: .private,
            annotations: .empty,
            name: name,
            typeParams: [],
            conformances: [],
            associatedTypes: [],
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: []
        )
    }

    public static func newtypeDecl(
        name: String,
        underlyingType: LilaType
    ) -> LilaStmt {
        .newtypeDecl(visibility: .private, name: name, underlyingType: underlyingType, conformances: [])
    }

    public static func aliasDecl(name: String, target: String) -> LilaStmt {
        .aliasDecl(visibility: .private, name: name, target: target)
    }

    public static func aliasTypeDecl(name: String, targetType: LilaType) -> LilaStmt {
        .aliasTypeDecl(visibility: .private, name: name, targetType: targetType)
    }

    public static func typespecDecl(
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?
    ) -> LilaStmt {
        .typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: typeParams, permittedTypes: permittedTypes, body: body)
    }
}
