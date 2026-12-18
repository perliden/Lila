// PointerConversionAndCalls.swift
//
// Section 7 pointer conversion matrix, automatic read-only borrowing,
// path/source classification, and call-site borrow exclusivity checks.

import Foundation

extension LilaTypeChecker {
    // MARK: - Conversion Matrix (Section 7) & Automatic Read-Only Borrowing (Option B)

    /// Returns `true` when an ordinary (non-pointer) parameter of `type` is passed as an
    /// automatic read-only borrow rather than a small register/scalar value copy.
    static func isBorrowedValueType(_ type: LilaType, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            return false
        }
        if !type.isPointer && !containsLocalType(type, ctx: ctx)
            && containsLinkPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            return false
        }
        var visited = Set<LilaType>()
        return isBorrowedValueType(type, ctx: ctx, visited: &visited)
    }

    static func isBorrowedValueType(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .reflectDescriptor, .constant, .inferred,
             .pointer, .invocation, .threadHandle:
            return false
        case .string, .buffer:
            return true
        case .selfType, .associated, .localComposite:
            return true
        case .custom(let name):
            if ctx.callable.activeTypeParams[name] != nil {
                return true
            }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = ctx.program.env.lookupTypeAlias(name) {
                return isBorrowedValueType(aliasT, ctx: ctx, visited: &visited)
            }
            if let nt = ctx.program.env.lookupNewtype(name) {
                return isBorrowedValueType(nt.baseRuntimeType, ctx: ctx, visited: &visited)
            }
            if let obj = ctx.program.env.instantiatedObjects[name] ?? ctx.program.env.lookupObject(name) {
                return !obj.isSynchronized
            }
            if ctx.program.env.instantiatedStructs[name] != nil || ctx.program.env.lookupStruct(name) != nil {
                return true
            }
            if ctx.program.env.instantiatedUnions[name] != nil || ctx.program.env.lookupUnion(name) != nil {
                return true
            }
            return false
        case .generic(let baseName, _):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = ctx.program.env.instantiatedObjects[mangled] ?? ctx.program.env.lookupObject(baseName) {
                return !obj.isSynchronized
            }
            return true
        }
    }

    static func paramAccessMode(for param: LilaParam, ctx: CheckContext) -> ParamAccessMode {
        if param.isTake {
            if case .pointer(.single(let isMut), _) = param.type {
                return isMut ? .takeSingleMutPtr : .takeSingleConstPtr
            }
            if isOptionalSinglePtr(param.type) != nil {
                return .takeOptionalSinglePtr
            }
        }
        if param.isMutable && isLocalCompositeType(param.type, env: ctx.program.env) {
            return .localMutableView
        }
        if case .pointer(let kind, _) = param.type {
            switch kind {
            case .local(false): return .view
            case .local(true): return .mut
            case .multiple(false): return .multipleConstPtr
            case .multiple(true): return .linkPtr
            case .sync: return .syncMutPtr
            case .single(false): return .takeSingleConstPtr
            case .single(true): return .takeSingleMutPtr
            }
        }
        return isBorrowedValueType(param.type, ctx: ctx) ? .borrowed : .byValue
    }

    /// Returns `nil` when allowed, or a descriptive error message when rejected.
    static func checkPointerConversion(
        paramName: String,
        source: PointerSourceKind,
        sourceType: LilaType,
        target: ParamAccessMode,
        targetType: LilaType,
        isNonCopyableValue: Bool
    ) -> String? {
        switch (source, target) {
        // Row: ordinary var
        case (.ordinaryVar, .view), (.ordinaryVar, .mut): return nil
        case (.ordinaryVar, .multipleConstPtr), (.ordinaryVar, .linkPtr), (.ordinaryVar, .syncMutPtr),
             (.ordinaryVar, .takeSingleConstPtr), (.ordinaryVar, .takeSingleMutPtr),
             (.ordinaryVar, .takeOptionalSinglePtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryVar, .borrowed), (.ordinaryVar, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: ordinary let
        case (.ordinaryLet, .view): return nil
        case (.ordinaryLet, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .multipleConstPtr), (.ordinaryLet, .linkPtr), (.ordinaryLet, .syncMutPtr),
             (.ordinaryLet, .takeSingleConstPtr), (.ordinaryLet, .takeSingleMutPtr),
             (.ordinaryLet, .takeOptionalSinglePtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .borrowed), (.ordinaryLet, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: temporary (newly constructed / rvalue)
        case (.temporary, .view),
             (.temporary, .multipleConstPtr), (.temporary, .linkPtr), (.temporary, .syncMutPtr),
             (.temporary, .takeSingleConstPtr), (.temporary, .takeSingleMutPtr),
             (.temporary, .takeOptionalSinglePtr),
             (.temporary, .borrowed), (.temporary, .byValue):
            return nil
        case (.temporary, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from temporary expression"

        // Row: single const ptr
        case (.singleConstPtr, .view),
             (.singleConstPtr, .multipleConstPtr),
             (.singleConstPtr, .takeSingleConstPtr):
            return nil
        case (.singleConstPtr, .mut), (.singleConstPtr, .takeSingleMutPtr):
            return "cannot obtain mutable access '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.singleConstPtr, .linkPtr):
            return "cannot absorb read-only '\(sourceType.descriptionName)' into '\(targetType.descriptionName)' ('multiple mut ptr') for parameter '\(paramName)'"
        case (.singleConstPtr, .syncMutPtr), (.singleConstPtr, .takeOptionalSinglePtr),
             (.singleConstPtr, .borrowed), (.singleConstPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: single mut ptr
        case (.singleMutPtr, .view), (.singleMutPtr, .mut),
             (.singleMutPtr, .multipleConstPtr), (.singleMutPtr, .linkPtr),
             (.singleMutPtr, .takeSingleConstPtr), (.singleMutPtr, .takeSingleMutPtr):
            return nil
        case (.singleMutPtr, .syncMutPtr), (.singleMutPtr, .takeOptionalSinglePtr),
             (.singleMutPtr, .borrowed), (.singleMutPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: multiple const ptr
        case (.multipleConstPtr, .view), (.multipleConstPtr, .multipleConstPtr):
            return nil
        case (.multipleConstPtr, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .takeSingleConstPtr), (.multipleConstPtr, .takeSingleMutPtr),
             (.multipleConstPtr, .takeOptionalSinglePtr):
            return "'take' on parameter '\(paramName)' requires 'single const ptr', 'single mut ptr', or 'Optional<single ptr>', found '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .syncMutPtr), (.multipleConstPtr, .linkPtr),
             (.multipleConstPtr, .borrowed), (.multipleConstPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: link T (multiple mut ptr T)
        case (.linkPtr, .view), (.linkPtr, .linkPtr):
            return nil
        case (.linkPtr(let isReadOnly), .mut):
            return isReadOnly
                ? "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from '\(sourceType.descriptionName)' in a non-mutating method or read-only closure"
                : nil
        case (.linkPtr, .takeSingleConstPtr), (.linkPtr, .takeSingleMutPtr),
             (.linkPtr, .takeOptionalSinglePtr):
            return "'take' on parameter '\(paramName)' requires 'single const ptr', 'single mut ptr', or 'Optional<single ptr>', found '\(sourceType.descriptionName)'"
        case (.linkPtr, .multipleConstPtr), (.linkPtr, .syncMutPtr),
             (.linkPtr, .borrowed), (.linkPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: sync mut ptr
        case (.syncMutPtr, .syncMutPtr):
            return nil
        case (.syncMutPtr, _):
            return "cannot borrow or convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: view
        case (.view, .view):
            return nil
        case (.view, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.view, .multipleConstPtr), (.view, .linkPtr), (.view, .syncMutPtr),
             (.view, .takeSingleConstPtr), (.view, .takeSingleMutPtr),
             (.view, .takeOptionalSinglePtr):
            return "borrow '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case (.view, .borrowed), (.view, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: mut
        case (.mut, .view), (.mut, .mut):
            return nil
        case (.mut, .multipleConstPtr), (.mut, .linkPtr), (.mut, .syncMutPtr),
             (.mut, .takeSingleConstPtr), (.mut, .takeSingleMutPtr),
             (.mut, .takeOptionalSinglePtr):
            return "borrow '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case (.mut, .borrowed), (.mut, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        case (_, .localMutableView):
            return "incompatible access for parameter '\(paramName)': '\(sourceType.descriptionName)' -> '\(targetType.descriptionName)'"
        }
    }

    // MARK: - Path & Source Classification Helpers

    static func isAddressablePath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            return ctx.program.env.lookupVariable(name) != nil
        case .selfRef:
            return true
        case .memberAccess(let inner, _):
            return isAddressablePath(inner, ctx: ctx)
        default:
            return false
        }
    }

    static func borrowLockPath(
        for expr: LilaExpr,
        exprType: LilaType,
        isDirectSlotBorrow: Bool = false,
        ctx: CheckContext
    ) -> AccessPath? {
        if !isDirectSlotBorrow {
            if exprType.pointerKind?.isLink == true || pathTraversesLinkPtr(expr, ctx: ctx) != nil {
                return AccessPath(rootScopeDepth: -1, rootName: "self", fields: [])
            }
        }
        return resolveAccessPath(for: expr, ctx: ctx)
    }

    static func resolveAccessPath(for expr: LilaExpr, ctx: CheckContext) -> AccessPath? {
        switch expr {
        case .variable(let name):
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
                return nil
            }
            return binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
        case .selfRef:
            return AccessPath(rootScopeDepth: -1, rootName: "self", fields: [])
        case .memberAccess(let inner, let member):
            return resolveAccessPath(for: inner, ctx: ctx)?.appending(member)
        case .subscriptAccess(let inner, _), .rangeSlice(let inner, _, _, _):
            return resolveAccessPath(for: inner, ctx: ctx)?.appending("[]")
        default:
            return nil
        }
    }

    static func isPathRootedAtIsolatedSelfField(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        guard let objName = ctx.callable.objectType else { return false }
        let objDef = ctx.program.env.instantiatedObjects[objName] ?? ctx.program.env.lookupObject(objName)
        var curr = expr
        while true {
            switch curr {
            case .memberAccess(let inner, let member):
                if case .selfRef = inner {
                    return objDef?.fields.first(where: { $0.name == member })?.visibility == .isolated
                }
                curr = inner
            case .subscriptAccess(let inner, _), .rangeSlice(let inner, _, _, _):
                curr = inner
            default:
                return false
            }
        }
    }

    static func recordVariableEscape(_ expr: LilaExpr, type: LilaType, context: String, ctx: inout CheckContext) {
        guard case .variable(let name) = expr else { return }
        guard !isCopyableAndPointerFree(type, ctx: ctx) else { return }
        guard let (_, depth) = ctx.program.env.lookupVariableWithDepth(name) else { return }
        let key = VarKey(scopeDepth: depth, name: name)
        if ctx.flow.escapedVariables[key] == nil {
            ctx.flow.escapedVariables[key] = context
        }
    }

    static func sourceKind(for expr: LilaExpr, type: LilaType, ctx: CheckContext) -> PointerSourceKind {
        if case .selfRef = expr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            return .mut
        }
        if case .pointer(let kind, _) = type {
            if ctx.callable.selfMode == .readOnly,
               case .single(true) = kind,
               isPathRootedAtIsolatedSelfField(expr, ctx: ctx) {
                return .singleConstPtr
            }
            if case .memberAccess(let inner, _) = expr,
               case .single(true) = kind,
               isAddressablePathMutable(inner, ctx: ctx) == .ordinaryLet {
                return .singleConstPtr
            }
            switch kind {
            case .single(false): return .singleConstPtr
            case .single(true): return .singleMutPtr
            case .multiple(false): return .multipleConstPtr
            case .multiple(true):
                let isCaptured: Bool = {
                    if case .variable(let vName) = expr {
                        return ctx.closureCapturedVarNames.contains(vName)
                    }
                    return false
                }()
                let isReadOnly = (ctx.callable.selfMode == .readOnly) || isCaptured
                return .linkPtr(isReadOnly: isReadOnly)
            case .sync: return .syncMutPtr
            case .local(false): return .view
            case .local(true): return .mut
            }
        }
        return isAddressablePathMutable(expr, ctx: ctx)
    }

    static func isAddressablePathMutable(_ expr: LilaExpr, ctx: CheckContext) -> PointerSourceKind {
        switch expr {
        case .variable(let name):
            guard let binding = ctx.program.env.lookupVariable(name) else { return .temporary }
            if case .pointer(let pk, _) = binding.type {
                return pk.isMutable ? .ordinaryVar : .ordinaryLet
            }
            return binding.isMutable ? .ordinaryVar : .ordinaryLet
        case .selfRef:
            return ctx.callable.selfMode == .readOnly ? .ordinaryLet : .ordinaryVar
        case .memberAccess(let inner, let member):
            let innerKind = isAddressablePathMutable(inner, ctx: ctx)
            if innerKind == .temporary { return .temporary }
            // Look up if inner is a pointer or ordinary struct/object
            guard let innerType = inferredPathType(inner, ctx: ctx) else { return innerKind }
            if innerKind == .ordinaryLet {
                if case .pointer(let pk, _) = innerType, !pk.isMutable {
                    return .ordinaryLet
                }
                if isPathThroughDeeplyImmutablePointer(inner, ctx: ctx) {
                    return .ordinaryLet
                }
            }
            if case .pointer(let ptrKind, let pointee) = innerType {
                if !ptrKind.isMutable {
                    return .ordinaryLet
                }
                if let objDef = try? lookupCheckedObjectReadOnly(for: pointee, ctx: ctx),
                   let fieldDef = objDef.fields.first(where: { $0.name == member }),
                   !fieldDef.isMutable {
                    return .ordinaryLet
                }
                return .ordinaryVar
            }
            if innerKind == .ordinaryLet { return .ordinaryLet }
            if let objDef = try? lookupCheckedObjectReadOnly(for: innerType, ctx: ctx),
               let fieldDef = objDef.fields.first(where: { $0.name == member }),
               !fieldDef.isMutable {
                return .ordinaryLet
            }
            return .ordinaryVar
        default:
            return .temporary
        }
    }

    static func isPathThroughDeeplyImmutablePointer(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        var cur = expr
        while true {
            if case .selfRef = cur, ctx.callable.selfMode == .readOnly {
                return true
            }
            if let t = inferredPathType(cur, ctx: ctx),
               case .pointer(let pk, _) = t,
               pk == .single(isMutable: false) || pk == .multiple(isMutable: false) || pk == .local(isMutable: false) {
                return true
            }
            if case .memberAccess(let inner, _) = cur {
                cur = inner
            } else {
                return false
            }
        }
    }

    static func isSlotMutablePath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            guard let b = ctx.program.env.lookupVariable(name) else { return false }
            return b.isMutable
        case .selfRef:
            return ctx.callable.selfMode != .readOnly
        case .memberAccess(let inner, let member):
            guard isAddressablePathMutable(inner, ctx: ctx) == .ordinaryVar,
                  !isPathThroughDeeplyImmutablePointer(inner, ctx: ctx),
                  let innerType = inferredPathType(inner, ctx: ctx) else {
                return false
            }
            let target = innerType.pointeeType ?? innerType
            if let st = try? lookupCheckedStructReadOnly(for: target, ctx: ctx),
               st.fields.contains(where: { $0.name == member }) {
                return true
            }
            if let obj = try? lookupCheckedObjectReadOnly(for: target, ctx: ctx),
               let f = obj.fields.first(where: { $0.name == member }) {
                return f.isMutable
            }
            return false
        default:
            return false
        }
    }

    static func inferredPathType(_ expr: LilaExpr, ctx: CheckContext) -> LilaType? {
        switch expr {
        case .variable(let name):
            return ctx.program.env.lookupVariable(name)?.type
        case .selfRef:
            return ctx.callable.selfType
        case .memberAccess(let inner, let member):
            guard let innerType = inferredPathType(inner, ctx: ctx) else { return nil }
            let target = innerType.pointeeType ?? innerType
            if let st = try? lookupCheckedStructReadOnly(for: target, ctx: ctx) {
                return st.fields.first(where: { $0.name == member })?.type
            }
            if let obj = try? lookupCheckedObjectReadOnly(for: target, ctx: ctx) {
                return obj.fields.first(where: { $0.name == member })?.type
            }
            return nil
        default:
            return nil
        }
    }

    static func lookupCheckedStructReadOnly(for type: LilaType, ctx: CheckContext) throws -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupStruct(name)
        case .generic(let baseName, _):
            return ctx.program.env.instantiatedStructs[mangleType(type)] ?? ctx.program.env.lookupStruct(baseName)
        default:
            return nil
        }
    }

    static func lookupCheckedObjectReadOnly(for type: LilaType, ctx: CheckContext) throws -> CheckedObjectDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupObject(name)
        case .generic(let baseName, _):
            return ctx.program.env.instantiatedObjects[mangleType(type)] ?? ctx.program.env.lookupObject(baseName)
        default:
            return nil
        }
    }

    // MARK: - Call Argument Checking & Exclusivity

    static func checkPointerAwareCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [TwoComponentProvenance]? = nil,
        receiverPath: AccessPath? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsExclusive: Bool = false,
        calleeEffects: LilaEffectSet = .none,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> [LilaCallArg] {
        try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            receiverPath: receiverPath,
            receiverProvenance: receiverProvenance,
            receiverIsExclusive: receiverIsExclusive,
            calleeEffects: calleeEffects,
            ctx: &ctx,
            stripMismatchedLabels: stripMismatchedLabels
        ).args
    }

    static func checkPointerAwareCallArgumentsWithProvenance(
        _ args: [LilaCallArg],
        params: [LilaParam],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [TwoComponentProvenance]? = nil,
        receiverPath: AccessPath? = nil,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverIsExclusive: Bool = false,
        calleeEffects: LilaEffectSet = .none,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> (args: [LilaCallArg], provenances: [TwoComponentProvenance]) {
        guard args.count == params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
        }

        var loweredArgs: [LilaCallArg] = []
        var argAccesses: [CallAccessRecord] = []
        var argProvenances: [TwoComponentProvenance] = []

        for (i, param) in params.enumerated() {
            let arg = args[i]
            if let label = arg.label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }

            let targetMode = paramAccessMode(for: param, ctx: ctx)
            if arg.marker == .take {
                try PureReadConditionValidator.forbidTake(ctx: ctx)
            }
            if arg.marker == .mut || targetMode == .mut || targetMode == .localMutableView {
                try PureReadConditionValidator.forbidMutArgument(paramName: param.name, ctx: ctx)
            }
            let isTemp = !isAddressablePath(arg.expr, ctx: ctx)
            let isLocalSelfRef: Bool
            if case .selfRef = arg.expr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                isLocalSelfRef = true
            } else {
                isLocalSelfRef = false
            }

            let expectedExprType = param.type.pointeeType ?? param.type
            let isClosureArg: Bool = {
                if case .closureExpr = arg.expr { return true }
                if case .variable(let vn) = arg.expr, ctx.pendingStatementWhereDecls[vn] != nil { return true }
                return false
            }()
            var capturedArgProvenance: TwoComponentProvenance = .empty
            func evaluateArg() throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
                if let pre = preChecked?[i] {
                    capturedArgProvenance = (preCheckedProvenances != nil && i < preCheckedProvenances!.count)
                        ? preCheckedProvenances![i]
                        : .empty
                    return pre
                }
                ctx.lastExprProvenance = .empty
                let res: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)
                if isClosureArg {
                    let prev = ctx.isCheckingLocalClosureArg
                    ctx.isCheckingLocalClosureArg = true
                    defer { ctx.isCheckingLocalClosureArg = prev }
                    res = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                } else {
                    res = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                }
                capturedArgProvenance = ctx.lastExprProvenance
                return res
            }

            func verifyBaseType(_ valType: LilaType) throws {
                let actualBaseType = valType.pointeeType ?? valType
                let expectedBaseType = param.type.pointeeType ?? param.type
                if param.type.isPointer {
                    // 1-level `view U` or `mut U` receiving a 2-level `view|mut (innerPtr U)`
                    if case .pointer(let outerK, .pointer(let innerK, let innerPt)) = valType,
                       outerK.isLocal, !innerK.isLocal,
                       case .pointer(let paramK, _) = param.type, paramK.isLocal,
                       !expectedBaseType.isPointer,
                       isTypeAssignable(innerPt, to: expectedBaseType) {
                        return
                    }
                    // 2-level `view|mut (expectedInnerPtr U)` parameter
                    if case .pointer(let paramK, .pointer(let expInnerK, let expInnerPt)) = param.type, paramK.isLocal {
                        if case .pointer(let valK, .pointer(let valInnerK, let valInnerPt)) = valType, valK.isLocal {
                            let innerOk = valInnerK == expInnerK
                                || (!paramK.isMutable && !expInnerK.isMutable && expInnerK.isSingle && valInnerK.isSingle)
                            if innerOk && isTypeAssignable(valInnerPt, to: expInnerPt) {
                                return
                            }
                        } else if case .pointer(let srcK, let srcPt) = valType, !srcK.isLocal {
                            let innerOk = srcK == expInnerK
                                || (!paramK.isMutable && !expInnerK.isMutable && expInnerK.isSingle && srcK.isSingle)
                            if innerOk && isTypeAssignable(srcPt, to: expInnerPt) {
                                return
                            }
                        }
                    }
                    if !valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type) {
                        try checkImplicitNewtypeConversion(from: valType, to: param.type, ctx: &ctx)
                        return
                    }
                    guard isTypeAssignable(actualBaseType, to: expectedBaseType) else {
                        throw LilaCompileError.typeMismatch(
                            expected: param.type.descriptionName,
                            actual: valType.descriptionName
                        )
                    }
                } else if !valType.isPointer {
                    try checkTypeAssignableOrImplicitNewtype(actual: valType, expected: param.type, ctx: &ctx)
                } else {
                    guard isTypeAssignable(actualBaseType, to: expectedBaseType) else {
                        throw LilaCompileError.typeMismatch(
                            expected: param.type.descriptionName,
                            actual: valType.descriptionName
                        )
                    }
                }
            }

            var takeVarKey: VarKey? = nil
            var outExpr: LilaExpr
            let valType: LilaType
            var isBorrowOnlyReborrow = false

            switch targetMode {
            case .takeSingleConstPtr, .takeSingleMutPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
                    )
                }
                if arg.marker == .none {
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
                        )
                    }
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)'"
                        )
                    }
                    if case .pointer(let k, let srcPointee) = valType {
                        if k.isLocal {
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape to 'take' parameter '\(param.name)'"
                            )
                        }
                        if case .multiple = k {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                        if case .sync = k {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        }
                        if case .single(let srcMut) = k {
                            if targetMode == .takeSingleMutPtr && !srcMut {
                                throw LilaCompileError.pointerError(
                                    "cannot obtain mutable access '\(param.type.descriptionName)' for parameter '\(param.name)' from read-only '\(valType.descriptionName)'"
                                )
                            }
                            if targetMode == .takeSingleConstPtr,
                               let offending = containsSyncPtr(srcPointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                                throw LilaCompileError.pointerError(
                                    "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                                )
                            }
                            if srcMut && targetMode == .takeSingleConstPtr {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
                                    takeVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(checkedExpr))
                                } else {
                                    outExpr = .convertPointer(kind: .single(isMutable: false), expr: checkedExpr)
                                }
                            } else {
                                if isClosureArg, case .variable(let mangledName) = checkedExpr,
                                   let (_, mDepth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
                                    takeVarKey = VarKey(scopeDepth: mDepth, name: mangledName)
                                    outExpr = .take(checkedExpr)
                                } else {
                                    outExpr = checkedExpr
                                }
                            }
                        } else {
                            outExpr = checkedExpr
                        }
                    } else {
                        let targetKind: LilaPointerKind = (targetMode == .takeSingleMutPtr) ? .single(isMutable: true) : .single(isMutable: false)
                        if !targetKind.isMutable,
                           let offending = containsSyncPtr(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                            )
                        }
                        outExpr = .allocPointer(kind: targetKind, value: checkedExpr)
                    }
                } else {
                    // arg.marker == .take
                    if isLocalSelfRef {
                        throw LilaCompileError.pointerError(
                            "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    let resolvedNameAndDepth: (String, Int)? = {
                        if isClosureArg, case .variable(let mangledName) = checkedExpr,
                           let (_, mDepth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
                            return (mangledName, mDepth)
                        }
                        if case .variable(let vName) = arg.expr,
                           let (_, vDepth) = ctx.program.env.lookupVariableWithDepth(vName) {
                            return (vName, vDepth)
                        }
                        return nil
                    }()
                    guard let (varName, depth) = resolvedNameAndDepth else {
                        throw LilaCompileError.pointerError(
                            "'take' can only move out of a whole variable of 'single const ptr' / 'single mut ptr' or a mutable 'Optional<single (const | mut) ptr T>' place"
                        )
                    }
                    if ctx.callable.isInStructDeinit && depth == ctx.callable.structDeinitFieldScopeDepth && ctx.callable.structDeinitFields.contains(varName) {
                        throw LilaCompileError.pointerError(
                            "'take' cannot move out of field '\(varName)'"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it, because the closure may be called more than once"
                        )
                    }
                    let effectiveValType = (!valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.program.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    if case .view = srcKind {
                        throw LilaCompileError.pointerError("borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'")
                    }
                    if case .mut = srcKind {
                        throw LilaCompileError.pointerError("borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'")
                    }
                    try verifyBaseType(valType)
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                    if targetMode == .takeSingleConstPtr,
                       case .pointer(_, let pt) = effectiveValType,
                       let offending = containsSyncPtr(pt, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw LilaCompileError.pointerError(
                            "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                        )
                    }
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    if srcKind == .singleMutPtr && targetMode == .takeSingleConstPtr {
                        outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(checkedExpr))
                    } else {
                        outExpr = .take(checkedExpr)
                    }
                }

            case .takeOptionalSinglePtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
                    )
                }
                if arg.marker == .none {
                    if !isTemp {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
                        )
                    }
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)'"
                        )
                    }
                    outExpr = checkedExpr
                } else {
                    let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: param.type, ctx: &ctx)
                    valType = optType
                    outExpr = optTakeExpr
                }

            case .mut:
                if arg.marker == .take {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found 'take'"
                    )
                }
                if isTemp {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    guard case .pointer(let pk, _) = valType,
                          pk == .local(isMutable: true) else {
                        throw LilaCompileError.pointerError(
                            "cannot pass a temporary expression as 'mut' parameter '\(param.name)'"
                        )
                    }
                    if arg.marker != .mut && !isBorrowOnlyMutableLocal(valType, ctx: ctx) {
                        throw LilaCompileError.pointerError(
                            "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                        )
                    }
                    try verifyBaseType(valType)
                    outExpr = checkedExpr
                } else {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    if arg.marker != .mut {
                        guard case .pointer(let pk, _) = valType,
                              pk == .local(isMutable: true),
                              isBorrowOnlyMutableLocal(valType, ctx: ctx) else {
                            throw LilaCompileError.pointerError(
                                "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                            )
                        }
                    }
                    try verifyBaseType(valType)
                    let effectiveValType = (!valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.program.env.eraseToRuntimeType(valType)
                        : valType
                    let isTwoLevelParam = param.type.pointeeType?.isPointer == true
                    let srcKind: PointerSourceKind
                    if isTwoLevelParam {
                        if case .pointer(let outerK, .pointer) = effectiveValType, outerK.isLocal {
                            srcKind = outerK.isMutable ? .mut : .view
                        } else {
                            srcKind = isSlotMutablePath(arg.expr, ctx: ctx) ? .mut : .view
                        }
                    } else if case .pointer(let outerK, .pointer(let innerK, _)) = effectiveValType, outerK.isLocal {
                        srcKind = (outerK.isMutable && innerK.isMutable && !innerK.isLink) ? .mut : .view
                    } else {
                        srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    }
                    let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                    outExpr = checkedExpr
                }

            case .multipleConstPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'take', found 'mut'"
                    )
                }
                if isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        "'self' has local access only and cannot escape to parameter '\(param.name)' ('\(param.type.descriptionName)')"
                    )
                }
                if arg.marker == .take {
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    let resolvedNameAndDepth: (String, Int)? = {
                        if isClosureArg, case .variable(let mangledName) = checkedExpr,
                           let (_, mDepth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
                            return (mangledName, mDepth)
                        }
                        if case .variable(let vName) = arg.expr,
                           let (_, vDepth) = ctx.program.env.lookupVariableWithDepth(vName) {
                            return (vName, vDepth)
                        }
                        return nil
                    }()
                    guard let (varName, depth) = resolvedNameAndDepth else {
                        throw LilaCompileError.pointerError(
                            "'take' can only be applied to a whole variable of 'single const ptr' or 'single mut ptr' type"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it"
                        )
                    }
                    try verifyBaseType(valType)
                    guard case .pointer(.single, _) = valType else {
                        throw LilaCompileError.pointerError(
                            "'take' for '\(param.type.descriptionName)' requires a 'single const ptr' or 'single mut ptr' variable, found '\(valType.descriptionName)'"
                        )
                    }
                    if let pointee = param.type.pointeeType {
                        try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                    }
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    outExpr = .convertPointer(kind: .multiple(isMutable: false), expr: .take(checkedExpr))
                } else {
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
                        )
                    }
                    if isTemp && !valType.isPointer {
                        if let pointee = param.type.pointeeType {
                            try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                        }
                        outExpr = .allocPointer(kind: .multiple(isMutable: false), value: checkedExpr)
                    } else if isTemp, case .pointer(let k, _) = valType {
                        switch k {
                        case .multiple(false):
                            outExpr = checkedExpr
                        case .single:
                            if let pointee = param.type.pointeeType {
                                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
                            }
                            outExpr = .convertPointer(kind: .multiple(isMutable: false), expr: checkedExpr)
                        case .multiple(true), .sync:
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                            )
                        }
                    } else {
                        let effectiveValType = (!valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                            ? ctx.program.env.eraseToRuntimeType(valType)
                            : valType
                        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                        if srcKind == .singleConstPtr || srcKind == .singleMutPtr {
                            throw LilaCompileError.pointerError(
                                "cannot share single pointer without 'take'; use 'take \(arg.expr)' to promote to '\(param.type.descriptionName)'"
                            )
                        }
                        let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                        if let msg = checkPointerConversion(
                            paramName: param.name,
                            source: srcKind,
                            sourceType: valType,
                            target: targetMode,
                            targetType: param.type,
                            isNonCopyableValue: nonCopyable
                        ) {
                            throw LilaCompileError.pointerError(msg)
                        }
                        outExpr = checkedExpr
                    }
                }

            case .linkPtr:
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'take', found 'mut'"
                    )
                }
                guard ctx.callable.isInsideIsolatedObject else {
                    throw LilaCompileError.pointerError(
                        "'\(param.type.descriptionName)' ('multiple mut ptr') is only permitted inside an 'isolated object'"
                    )
                }
                if arg.marker == .take {
                    guard ctx.callable.selfMode != .readOnly else {
                        throw LilaCompileError.pointerError(
                            "cannot absorb into '\(param.type.descriptionName)' for parameter '\(param.name)' in a non-mutating method"
                        )
                    }
                    let (checkedExpr, evaluatedType, _) = try evaluateArg()
                    valType = evaluatedType
                    let resolvedNameAndDepth: (String, Int)? = {
                        if isClosureArg, case .variable(let mangledName) = checkedExpr,
                           let (_, mDepth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
                            return (mangledName, mDepth)
                        }
                        if case .variable(let vName) = arg.expr,
                           let (_, vDepth) = ctx.program.env.lookupVariableWithDepth(vName) {
                            return (vName, vDepth)
                        }
                        return nil
                    }()
                    guard let (varName, depth) = resolvedNameAndDepth else {
                        throw LilaCompileError.pointerError(
                            "'take' can only be applied to a whole variable of 'single mut ptr' type"
                        )
                    }
                    if ctx.closureCapturedVarNames.contains(varName) {
                        throw LilaCompileError.closureError(
                            "'\(varName)' is captured by the closure and cannot be moved inside it"
                        )
                    }
                    try verifyBaseType(valType)
                    guard case .pointer(.single(isMutable: true), _) = valType else {
                        throw LilaCompileError.pointerError(
                            "cannot absorb '\(valType.descriptionName)' into '\(param.type.descriptionName)' for parameter '\(param.name)'; 'take' absorption requires 'single mut ptr'"
                        )
                    }
                    if let pointee = param.type.pointeeType {
                        try validateLinkPtrPointee(pointee: pointee, pointerType: param.type, ctx: ctx)
                    }
                    takeVarKey = VarKey(scopeDepth: depth, name: varName)
                    outExpr = .convertPointer(kind: .multiple(isMutable: true), expr: .take(checkedExpr))
                } else {
                    let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                    valType = evaluatedType
                    try verifyBaseType(valType)
                    if let origin = valIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to parameter '\(param.name)'"
                        )
                    }
                    if isTemp && !valType.isPointer {
                        guard ctx.callable.selfMode != .readOnly else {
                            throw LilaCompileError.pointerError(
                                "cannot allocate '\(param.type.descriptionName)' for parameter '\(param.name)' in a non-mutating method"
                            )
                        }
                        if let pointee = param.type.pointeeType {
                            try validateLinkPtrPointee(pointee: pointee, pointerType: param.type, ctx: ctx)
                        }
                        outExpr = .allocPointer(kind: .multiple(isMutable: true), value: checkedExpr)
                    } else if isTemp, case .pointer(let k, _) = valType {
                        switch k {
                        case .multiple(true):
                            outExpr = checkedExpr
                        case .single(true):
                            guard ctx.callable.selfMode != .readOnly else {
                                throw LilaCompileError.pointerError(
                                    "cannot absorb '\(valType.descriptionName)' into '\(param.type.descriptionName)' for parameter '\(param.name)' in a non-mutating method"
                                )
                            }
                            if let pointee = param.type.pointeeType {
                                try validateLinkPtrPointee(pointee: pointee, pointerType: param.type, ctx: ctx)
                            }
                            outExpr = .convertPointer(kind: .multiple(isMutable: true), expr: checkedExpr)
                        case .single(false), .multiple(false), .sync:
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                            )
                        case .local:
                            throw LilaCompileError.pointerError(
                                "borrow '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                            )
                        }
                    } else {
                        let effectiveValType = (!valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                            ? ctx.program.env.eraseToRuntimeType(valType)
                            : valType
                        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                        if srcKind == .singleMutPtr || srcKind == .singleConstPtr {
                            throw LilaCompileError.pointerError(
                                "cannot absorb single pointer without 'take'; use 'take \(arg.expr)' to absorb into '\(param.type.descriptionName)'"
                            )
                        }
                        let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                        if let msg = checkPointerConversion(
                            paramName: param.name,
                            source: srcKind,
                            sourceType: valType,
                            target: targetMode,
                            targetType: param.type,
                            isNonCopyableValue: nonCopyable
                        ) {
                            throw LilaCompileError.pointerError(msg)
                        }
                        outExpr = checkedExpr
                    }
                }

            case .syncMutPtr:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to parameter '\(param.name)'"
                    )
                }
                guard case .pointer(.sync(isMutable: true), _) = valType else {
                    throw LilaCompileError.pointerError(
                        "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                    )
                }
                outExpr = checkedExpr

            case .localMutableView:
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                let (checkedExpr, evaluatedType, _) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if !isTemp {
                    if isAddressablePathMutable(arg.expr, ctx: ctx) == .ordinaryLet {
                        throw LilaCompileError.pointerError(
                            "cannot obtain mutable view for parameter '\(param.name)' from read-only binding"
                        )
                    }
                }
                outExpr = checkedExpr

            case .view, .borrowed, .byValue:
                let isNonPointerMode = (targetMode == .byValue || targetMode == .borrowed)
                let isLocalViewParam = containsLocalType(param.type, ctx: ctx)
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError(
                        "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
                    )
                }
                if isNonPointerMode && isLocalSelfRef {
                    throw LilaCompileError.pointerError(
                        "'self' has local access only and cannot escape to parameter '\(param.name)'"
                    )
                }
                let (checkedExpr, evaluatedType, valIsolation) = try evaluateArg()
                valType = evaluatedType
                try verifyBaseType(valType)
                if let origin = valIsolation, !targetMode.isLocal && !isLocalViewParam {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
                    )
                }
                if case .view = targetMode,
                   containsSyncPtr(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil || isSynchronizedObjectType(valType, env: ctx.program.env) {
                    throw LilaCompileError.pointerError(
                        "cannot form 'view' borrow from synchronized type '\(valType.descriptionName)'"
                    )
                }
                if case .pointer(let outerK, .pointer(let innerK, _)) = valType, outerK.isLocal {
                    let srcKind: PointerSourceKind = (outerK.isMutable && innerK.isMutable && !innerK.isLink) ? .mut : .view
                    let nonCopyable = !isTemp && isNonCopyable(valType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        throw LilaCompileError.pointerError(msg)
                    }
                } else if isTemp, case .pointer(let k, _) = valType {
                    let srcKind: PointerSourceKind
                    switch k {
                    case .single(false): srcKind = .singleConstPtr
                    case .single(true): srcKind = .singleMutPtr
                    case .multiple(false): srcKind = .multipleConstPtr
                    case .multiple(true): srcKind = .linkPtr(isReadOnly: ctx.callable.selfMode == .readOnly)
                    case .sync: srcKind = .syncMutPtr
                    case .local(false): srcKind = .view
                    case .local(true): srcKind = .mut
                    }
                    let nonCopyable = isNonCopyable(valType, ctx: ctx)
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: nonCopyable
                    ) {
                        if isNonPointerMode, case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(msg)
                    }
                } else {
                    let effectiveValType = (!valType.isPointer && ctx.program.env.isImmediateNewtypeConversion(from: valType, to: param.type))
                        ? ctx.program.env.eraseToRuntimeType(valType)
                        : valType
                    let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
                    let nonCopyable = !isTemp && isNonCopyable(effectiveValType, ctx: ctx)
                    let canReborrowBorrowOnly = isNonPointerMode && nonCopyable && isBorrowOnlyMutableLocal(effectiveValType, ctx: ctx)
                    if canReborrowBorrowOnly {
                        isBorrowOnlyReborrow = true
                        try PureReadConditionValidator.forbidMutArgument(paramName: param.name, ctx: ctx)
                    }
                    if let msg = checkPointerConversion(
                        paramName: param.name,
                        source: srcKind,
                        sourceType: valType,
                        target: targetMode,
                        targetType: param.type,
                        isNonCopyableValue: canReborrowBorrowOnly ? false : nonCopyable
                    ) {
                        if isNonPointerMode, case .pointer(let lk, .function) = valType, lk.isLocal {
                            throw LilaCompileError.pointerError(
                                "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
                            )
                        }
                        throw LilaCompileError.pointerError(msg)
                    }
                }
                outExpr = checkedExpr
            }

            try PureReadConditionValidator.forbidSyncMutPtrArgument(type: valType, ctx: ctx)

            if !targetMode.isLocal && !containsLocalType(param.type, ctx: ctx) {
                recordVariableEscape(arg.expr, type: valType, context: "non-local parameter '\(param.name)'", ctx: &ctx)
            }

            let isDirectSlotBorrow = targetMode.isLocal && (param.type.pointeeType?.isPointer == true)
            let isBorrowTarget = (targetMode == .view || targetMode == .mut || targetMode == .borrowed || targetMode == .localMutableView)
            let path = isBorrowTarget
                ? borrowLockPath(for: arg.expr, exprType: valType, isDirectSlotBorrow: isDirectSlotBorrow, ctx: ctx)
                : resolveAccessPath(for: arg.expr, ctx: ctx)
            if (arg.marker == .mut || targetMode == .mut || targetMode == .localMutableView || arg.marker == .take),
               let path,
               path.rootScopeDepth == 0,
               let globalBinding = ctx.program.env.scopes.first?.variables[path.rootName] {
                try checkVariableAccessEffects(
                    name: path.rootName,
                    depth: 0,
                    binding: globalBinding,
                    access: .readWrite,
                    ctx: &ctx
                )
            }
            let cap = targetMode.borrowCapability
            if (cap.isMutableAccess || arg.marker == .mut), !valType.isPointer {
                LilaTypeChecker.markTargetRootMutated(arg.expr, ctx: &ctx)
            }
            ctx.program.strictness.consumeResultValueIfVariable(arg.expr, env: ctx.program.env)
            let isStatefulSingleClosureBorrow: Bool = {
                guard case .pointer(let pk, .function(_, _, _, let isPure)) = valType,
                      pk.isSingle, !isPure else {
                    return false
                }
                return true
            }()
            let argIsExclusive = cap.isExclusive || isStatefulSingleClosureBorrow || isBorrowOnlyReborrow
            if cap.isExclusive, case .variable(let vn) = arg.expr {
                try noteCapturedPointerMutation(name: vn, ctx: &ctx)
            }
            argAccesses.append(CallAccessRecord(
                capability: cap,
                path: path,
                rootKey: syntacticRootVarKey(arg.expr, env: ctx.program.env),
                provenance: capturedArgProvenance,
                isExclusive: argIsExclusive,
                isTemp: isTemp,
                takeVar: takeVarKey
            ))
            argProvenances.append(capturedArgProvenance)

            let outLabel = stripMismatchedLabels ? nil : arg.label
            loweredArgs.append(LilaCallArg(label: outLabel, marker: arg.marker, expr: outExpr))
        }

        try checkCallSiteBorrowExclusivity(
            receiverPath: receiverPath,
            receiverProvenance: receiverProvenance,
            receiverCapability: receiverIsExclusive ? .exclusiveBorrow : .sharedBorrow(isExplicitLocal: false),
            args: argAccesses,
            calleeEffects: calleeEffects,
            ctx: ctx
        )

        // Apply moves for `take` arguments now that exclusivity and conversions have succeeded.
        for access in argAccesses {
            if let key = access.takeVar {
                ctx.flow.movedVariables.insert(key)
            }
        }

        return (loweredArgs, argProvenances)
    }

    /// Unified call-site borrow & exclusivity checker.
    /// Enforces all four overlap rules through `BorrowCapability` so `view`/`mut` parameters,
    /// automatic borrows, `mutating self`, and destructive `Optional` `take`
    /// share a single exclusivity implementation:
    ///   1. `for..in` iterated-path exclusivity
    ///   2. Mutable-global vs `@sideEffects(Globals)` shared-borrow aliasing guard
    ///   3. Argument-vs-argument overlapping path exclusivity (including view provenance)
    ///   4. Receiver-vs-argument overlapping path exclusivity (including view provenance)
    static func checkCallSiteBorrowExclusivity(
        receiverPath: AccessPath?,
        receiverProvenance: TwoComponentProvenance = .empty,
        receiverCapability: BorrowCapability,
        args: [CallAccessRecord],
        calleeEffects: LilaEffectSet,
        ctx: CheckContext
    ) throws {
        // 0. Check active upward-borrow locks against directly accessed argument paths.
        for access in args {
            if let argPath = access.path {
                try checkBorrowLocks(accessing: argPath, throughKey: access.rootKey, isWrite: access.isExclusive, ctx: ctx)
            }
        }

        // 1. Iterated-path exclusivity & 2. Mutable-global aliasing guard
        for access in args {
            if let argPath = access.path {
                if access.isExclusive,
                   ctx.flow.iteratedPaths.contains(where: { $0.overlaps(argPath) }) {
                    throw LilaCompileError.pointerError(
                        "cannot mutate or transfer '\(argPath.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
                if !access.isTemp && (access.isExclusive || access.capability.isSharedBorrow) {
                    let isExclusiveArg: Bool = {
                        if case .exclusiveBorrow = access.capability { return true }
                        return false
                    }()
                    try BorrowLockValidator.checkMutableGlobalCallConflict(
                        path: argPath,
                        isExclusive: access.isExclusive,
                        calleeEffects: calleeEffects,
                        exclusiveMessage: { name in
                            if isExclusiveArg {
                                "cannot pass mutable global '\(name)' as a 'mut' argument to a function with '@sideEffects(\(calleeEffects.description))'"
                            } else {
                                "cannot pass mutable global '\(name)' as an exclusive borrow to a function with '@sideEffects(\(calleeEffects.description))'"
                            }
                        },
                        sharedMessage: {
                            "cannot pass mutable global '\($0)' to a read-only borrowed parameter of a function with '@sideEffects(\(calleeEffects.description))'; copy it into a local variable first"
                        },
                        ctx: ctx
                    )
                }
            }
            for root in access.provenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
                if (root.mode == .exclusive || access.isExclusive),
                   ctx.flow.iteratedPaths.contains(where: { $0.overlaps(root.path) }) {
                    throw LilaCompileError.pointerError(
                        "cannot mutably borrow '\(root.path.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
                try BorrowLockValidator.checkMutableGlobalCallConflict(
                    path: root.path,
                    isExclusive: root.mode == .exclusive || access.isExclusive,
                    calleeEffects: calleeEffects,
                    exclusiveMessage: {
                        "cannot pass mutable global '\($0)' as an exclusive borrow to a function with '@sideEffects(\(calleeEffects.description))'"
                    },
                    sharedMessage: {
                        "cannot pass borrow of mutable global '\($0)' to a function with '@sideEffects(\(calleeEffects.description))'"
                    },
                    ctx: ctx
                )
            }
        }
        if let recvPath = receiverPath,
           (receiverCapability.isExclusive || receiverCapability.isSharedBorrow) {
            try BorrowLockValidator.checkMutableGlobalCallConflict(
                path: recvPath,
                isExclusive: receiverCapability.isExclusive,
                calleeEffects: calleeEffects,
                exclusiveMessage: {
                    "cannot call mutating method with '@sideEffects(\(calleeEffects.description))' on mutable global '\($0)'"
                },
                sharedMessage: {
                    "cannot call method with '@sideEffects(\(calleeEffects.description))' on mutable global '\($0)'; copy it into a local variable first"
                },
                ctx: ctx
            )
        }
        for root in receiverProvenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
            try BorrowLockValidator.checkMutableGlobalCallConflict(
                path: root.path,
                isExclusive: root.mode == .exclusive || receiverCapability.isExclusive,
                calleeEffects: calleeEffects,
                exclusiveMessage: {
                    "cannot call mutating method with '@sideEffects(\(calleeEffects.description))' on borrow of mutable global '\($0)'"
                },
                sharedMessage: {
                    "cannot call method with '@sideEffects(\(calleeEffects.description))' on borrow of mutable global '\($0)'"
                },
                ctx: ctx
            )
        }

        func effectiveAccesses(_ access: CallAccessRecord) -> [(path: AccessPath, isExclusive: Bool)] {
            var list: [(path: AccessPath, isExclusive: Bool)] = []
            if let p = access.path {
                list.append((p, access.isExclusive))
            }
            for root in access.provenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
                list.append((root.path, (root.mode == .exclusive) || access.isExclusive))
            }
            return list
        }

        func areDisjointFieldsOnSameVariable(_ a: AccessPath?, _ b: AccessPath?) -> Bool {
            guard let a, let b else { return false }
            return !a.fields.isEmpty && !b.fields.isEmpty
                && a.rootScopeDepth == b.rootScopeDepth
                && a.rootName == b.rootName
                && !a.overlaps(b)
        }

        // 3. Argument vs argument: overlapping paths conflict if either access is exclusive.
        for i in 0..<args.count {
            let effI = effectiveAccesses(args[i])
            guard !effI.isEmpty else { continue }
            for j in (i + 1)..<args.count {
                if areDisjointFieldsOnSameVariable(args[i].path, args[j].path),
                   let pI = args[i].path, let pJ = args[j].path {
                    if pI.overlaps(pJ) && (args[i].isExclusive || args[j].isExclusive) {
                        throw LilaCompileError.pointerError(
                            "conflicting access to overlapping path '\(pI.rootName)' in function call"
                        )
                    }
                    continue
                }
                let effJ = effectiveAccesses(args[j])
                guard !effJ.isEmpty else { continue }
                for (pathI, excI) in effI {
                    for (pathJ, excJ) in effJ {
                        if pathI.overlaps(pathJ) && (excI || excJ) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(pathI.rootName)' in function call"
                            )
                        }
                    }
                }
            }
        }

        // 4. Receiver vs argument: mutating receiver conflicts with overlapping
        // pointer or addressable borrowed arguments; read-only receiver conflicts with exclusive arguments.
        var receiverEntries: [(path: AccessPath, isExclusive: Bool)] = []
        if let recvPath = receiverPath {
            receiverEntries.append((recvPath, receiverCapability.isExclusive))
        }
        for root in receiverProvenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
            receiverEntries.append((root.path, (root.mode == .exclusive) || receiverCapability.isExclusive))
        }
        if !receiverEntries.isEmpty {
            for access in args {
                if case .valueCopy = access.capability, access.provenance.isEmpty { continue }
                if case .sharedBorrow(isExplicitLocal: false) = access.capability, access.isTemp, access.provenance.isEmpty { continue }
                if areDisjointFieldsOnSameVariable(receiverPath, access.path),
                   let recvP = receiverPath, let argP = access.path {
                    if recvP.overlaps(argP) && (receiverCapability.isExclusive || access.isExclusive) {
                        throw LilaCompileError.pointerError(
                            "conflicting access to overlapping path '\(recvP.rootName)' between method receiver and argument"
                        )
                    }
                    continue
                }
                let effArgs = effectiveAccesses(access)
                for (recvPath, recvIsExclusive) in receiverEntries {
                    for (argPath, argIsExclusive) in effArgs {
                        if recvPath.overlaps(argPath) && (recvIsExclusive || argIsExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(recvPath.rootName)' between method receiver and argument"
                            )
                        }
                    }
                }
            }
        }
    }

}
