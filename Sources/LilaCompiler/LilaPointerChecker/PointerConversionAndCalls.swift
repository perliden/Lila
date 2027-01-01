// PointerConversionAndCalls.swift
//
// Section 7 pointer conversion matrix, automatic read-only borrowing,
// path/source classification, and call-site borrow exclusivity checks.

import Foundation

extension LilaTypeChecker {
    private struct EvaluatedCallArg {
        let expr: LilaExpr
        let type: LilaType
        let isolation: IsolationOrigin?
    }

    private struct CallArgEvaluationState {
        let arg: LilaCallArg
        let param: LilaParam
        let expectedExprType: LilaType
        let isTemp: Bool
        let isLocalSelfRef: Bool
        let isClosureArg: Bool
        let preCheckedArg: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?
        let preCheckedProvenance: TwoComponentProvenance
        var allowMonomorphizedViewDeref: Bool = false
        var capturedProvenance: TwoComponentProvenance = .empty
    }

    private struct CheckedCallArgument {
        let expr: LilaExpr
        let type: LilaType
        let takeVarKey: VarKey?
        let isBorrowOnlyReborrow: Bool

        init(
            expr: LilaExpr,
            type: LilaType,
            takeVarKey: VarKey? = nil,
            isBorrowOnlyReborrow: Bool = false
        ) {
            self.expr = expr
            self.type = type
            self.takeVarKey = takeVarKey
            self.isBorrowOnlyReborrow = isBorrowOnlyReborrow
        }
    }

    private struct EffectiveBorrowAccess {
        let path: AccessPath
        let isExclusive: Bool
    }

    // MARK: - Conversion Matrix (Section 7) & Automatic Read-Only Borrowing (Option B)

    /// Returns `true` when an ordinary (non-pointer) parameter of `type` is passed as an
    /// automatic read-only borrow rather than a small register/scalar value copy.
    private static func isBorrowedValueType(_ type: LilaType, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, ctx: ctx) != nil {
            return false
        }
        if !type.isPointer && !containsLocalType(type, ctx: ctx)
            && containsLinkPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            return false
        }
        var visited = Set<LilaType>()
        return isBorrowedValueType(type, ctx: ctx, visited: &visited)
    }

    private static func isBorrowedValueType(
        _ type: LilaType,
        ctx: CheckContext,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .bool, .void,
             .function, .erasedClosure, .reflectDescriptor, .constant, .inferred,
             .pointer, .invocation, .threadHandle, .channelHandle, .pipeControlHandle, .pendingHandle:
            return false
        case .string, .buffer, .tuple:
            return true
        case .moveRoot:
            return false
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

    private static func paramAccessMode(for param: LilaParam, ctx: CheckContext) -> ParamAccessMode {
        if param.isTake {
            if case .pointer(.single(let isMut), _) = param.type {
                return isMut ? .takeSingleMutPtr : .takeSingleConstPtr
            }
            return .takeValue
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
            case .sync(false): return .syncConstPtr
            case .sync(true): return .syncMutPtr
            // A non-take single-pointer parameter can only reach here through a
            // monomorphized generic `x: T` (declared concrete single-pointer
            // parameters are rejected during declaration checking). It is a
            // read-only auto-borrow, never an ownership transfer.
            case .single:
                return .borrowed
            }
        }
        return isBorrowedValueType(param.type, ctx: ctx) ? .borrowed : .byValue
    }

    /// Returns `nil` when allowed, or a descriptive error message when rejected.
    private static func checkPointerConversion(
        paramName: String,
        source: PointerSourceKind,
        sourceType: LilaType,
        target: ParamAccessMode,
        targetType: LilaType,
        isNonCopyableValue: Bool
    ) -> String? {
        switch (source, target) {
        // Row: ordinary var
        case (.ordinaryVar, .view), (.ordinaryVar, .mut), (.ordinaryVar, .takeValue), (.ordinaryVar, .borrowed): return nil
        case (.ordinaryVar, .multipleConstPtr), (.ordinaryVar, .linkPtr), (.ordinaryVar, .syncConstPtr), (.ordinaryVar, .syncMutPtr),
             (.ordinaryVar, .takeSingleConstPtr), (.ordinaryVar, .takeSingleMutPtr),
             (.ordinaryVar, .takeOptionalSinglePtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryVar, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: ordinary let
        case (.ordinaryLet, .view), (.ordinaryLet, .takeValue), (.ordinaryLet, .borrowed): return nil
        case (.ordinaryLet, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .multipleConstPtr), (.ordinaryLet, .linkPtr), (.ordinaryLet, .syncConstPtr), (.ordinaryLet, .syncMutPtr),
             (.ordinaryLet, .takeSingleConstPtr), (.ordinaryLet, .takeSingleMutPtr),
             (.ordinaryLet, .takeOptionalSinglePtr):
            return "cannot implicitly create persistent pointer '\(targetType.descriptionName)' from existing ordinary value '\(sourceType.descriptionName)'"
        case (.ordinaryLet, .byValue):
            return isNonCopyableValue ? "cannot copy non-copyable value of type '\(sourceType.descriptionName)' for parameter '\(paramName)'" : nil

        // Row: temporary (newly constructed / rvalue)
        case (.temporary, .view),
             (.temporary, .multipleConstPtr), (.temporary, .linkPtr), (.temporary, .syncConstPtr), (.temporary, .syncMutPtr),
             (.temporary, .takeSingleConstPtr), (.temporary, .takeSingleMutPtr),
             (.temporary, .takeOptionalSinglePtr), (.temporary, .takeValue),
             (.temporary, .borrowed), (.temporary, .byValue):
            return nil
        case (.temporary, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from temporary expression"

        // Row: single const ptr
        case (.singleConstPtr, .view),
             (.singleConstPtr, .multipleConstPtr),
             (.singleConstPtr, .takeSingleConstPtr),
             (.singleConstPtr, .takeValue):
            return nil
        case (.singleConstPtr, .borrowed):
            // Only a read-only auto-borrowed single-pointer parameter (generic
            // monomorphization) accepts a single-pointer argument directly.
            if targetType.pointerKind?.isSingle == true { return nil }
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"
        case (.singleConstPtr, .mut), (.singleConstPtr, .takeSingleMutPtr):
            return "cannot obtain mutable access '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.singleConstPtr, .linkPtr):
            return "cannot absorb read-only '\(sourceType.descriptionName)' into '\(targetType.descriptionName)' ('multiple mut ptr') for parameter '\(paramName)'"
        case (.singleConstPtr, .syncConstPtr), (.singleConstPtr, .syncMutPtr), (.singleConstPtr, .takeOptionalSinglePtr),
             (.singleConstPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: single mut ptr
        case (.singleMutPtr, .view), (.singleMutPtr, .mut),
             (.singleMutPtr, .multipleConstPtr), (.singleMutPtr, .linkPtr),
             (.singleMutPtr, .takeSingleConstPtr), (.singleMutPtr, .takeSingleMutPtr),
             (.singleMutPtr, .takeValue):
            return nil
        case (.singleMutPtr, .borrowed):
            if targetType.pointerKind?.isSingle == true { return nil }
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"
        case (.singleMutPtr, .syncConstPtr), (.singleMutPtr, .syncMutPtr), (.singleMutPtr, .takeOptionalSinglePtr),
             (.singleMutPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: multiple const ptr
        case (.multipleConstPtr, .view), (.multipleConstPtr, .multipleConstPtr):
            return nil
        case (.multipleConstPtr, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .takeSingleConstPtr), (.multipleConstPtr, .takeSingleMutPtr),
             (.multipleConstPtr, .takeOptionalSinglePtr), (.multipleConstPtr, .takeValue):
            return "'take' on parameter '\(paramName)' requires 'single const ptr', 'single mut ptr', or a non-copyable value, found '\(sourceType.descriptionName)'"
        case (.multipleConstPtr, .syncConstPtr), (.multipleConstPtr, .syncMutPtr), (.multipleConstPtr, .linkPtr),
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
             (.linkPtr, .takeOptionalSinglePtr), (.linkPtr, .takeValue):
            return "'take' on parameter '\(paramName)' requires 'single const ptr', 'single mut ptr', or a non-copyable value, found '\(sourceType.descriptionName)'"
        case (.linkPtr, .multipleConstPtr), (.linkPtr, .syncConstPtr), (.linkPtr, .syncMutPtr),
             (.linkPtr, .borrowed), (.linkPtr, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: sync (const | mut) ptr
        case (.syncMutPtr, .syncMutPtr), (.syncMutPtr, .syncConstPtr), (.syncConstPtr, .syncConstPtr):
            return nil
        case (.syncConstPtr, .syncMutPtr):
            return "Cannot convert read-only '\(sourceType.descriptionName)' to '\(targetType.descriptionName)'."
        case (.syncMutPtr, _), (.syncConstPtr, _):
            return "cannot borrow or convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: view
        case (.view, .view):
            return nil
        case (.view, .mut):
            return "cannot obtain mutable borrow '\(targetType.descriptionName)' for parameter '\(paramName)' from read-only '\(sourceType.descriptionName)'"
        case (.view, .multipleConstPtr), (.view, .linkPtr), (.view, .syncConstPtr), (.view, .syncMutPtr),
             (.view, .takeSingleConstPtr), (.view, .takeSingleMutPtr),
             (.view, .takeOptionalSinglePtr), (.view, .takeValue):
            return "borrow '\(sourceType.descriptionName)' cannot escape to parameter '\(paramName)' ('\(targetType.descriptionName)')"
        case (.view, .borrowed), (.view, .byValue):
            return "cannot convert '\(sourceType.descriptionName)' to '\(targetType.descriptionName)' for parameter '\(paramName)'"

        // Row: mut
        case (.mut, .view), (.mut, .mut):
            return nil
        case (.mut, .multipleConstPtr), (.mut, .linkPtr), (.mut, .syncConstPtr), (.mut, .syncMutPtr),
             (.mut, .takeSingleConstPtr), (.mut, .takeSingleMutPtr),
             (.mut, .takeOptionalSinglePtr), (.mut, .takeValue):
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
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .rangeExpr,
             .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64,
                 .numericConvert, .string, .boolean, .variable, .selfRef, .unary, .binary,
                 .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
                 .qualifiedVariant, .variantCandidates, .constructUnion,
                 .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .rangeExpr,
                 .intrinsicCall, .constructBuffer, .constructObjectDirect,
                 .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
                 .allocPointer, .convertPointer, .invocation, .createInvocation,
                 .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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

    private static func sourceKind(for expr: LilaExpr, type: LilaType, ctx: CheckContext) -> PointerSourceKind {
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
            let isCaptured: Bool = {
                if case .variable(let vName) = expr {
                    return ctx.closureCapturedVarNames.contains(vName)
                }
                return false
            }()
            return pointerSourceKind(for: kind, selfMode: ctx.callable.selfMode, isCaptured: isCaptured)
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
                if let objDef = lookupCheckedObjectReadOnly(for: pointee, ctx: ctx),
                   let fieldDef = objDef.fields.first(where: { $0.name == member }),
                   !fieldDef.isMutable {
                    return .ordinaryLet
                }
                return .ordinaryVar
            }
            if innerKind == .ordinaryLet { return .ordinaryLet }
            if let objDef = lookupCheckedObjectReadOnly(for: innerType, ctx: ctx),
               let fieldDef = objDef.fields.first(where: { $0.name == member }),
               !fieldDef.isMutable {
                return .ordinaryLet
            }
            return .ordinaryVar
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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

    private static func isSlotMutablePath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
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
            if let st = lookupCheckedStructReadOnly(for: target, ctx: ctx),
               st.fields.contains(where: { $0.name == member }) {
                return true
            }
            if let obj = lookupCheckedObjectReadOnly(for: target, ctx: ctx),
               let f = obj.fields.first(where: { $0.name == member }) {
                return f.isMutable
            }
            return false
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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
            if let st = lookupCheckedStructReadOnly(for: target, ctx: ctx) {
                return st.fields.first(where: { $0.name == member })?.type
            }
            if let obj = lookupCheckedObjectReadOnly(for: target, ctx: ctx) {
                return obj.fields.first(where: { $0.name == member })?.type
            }
            return nil
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
            return nil
        }
    }

    static func lookupCheckedStructReadOnly(for type: LilaType, ctx: CheckContext) -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupStruct(name)
        case .generic(let baseName, _):
            return ctx.program.env.instantiatedStructs[mangleType(type)] ?? ctx.program.env.lookupStruct(baseName)
        case .tuple,
             .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .bool, .void, .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated,
             .function, .erasedClosure, .invocation, .threadHandle, .constant,
             .reflectDescriptor, .localComposite, .inferred:
            return nil
        }
    }

    static func lookupCheckedObjectReadOnly(for type: LilaType, ctx: CheckContext) -> CheckedObjectDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupObject(name)
        case .generic(let baseName, _):
            return ctx.program.env.instantiatedObjects[mangleType(type)] ?? ctx.program.env.lookupObject(baseName)
        case .tuple,
             .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .bool, .void, .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated,
             .function, .erasedClosure, .invocation, .threadHandle, .constant,
             .reflectDescriptor, .localComposite, .inferred:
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
        calleeEffects: LilaEffectSet = .pure,
        defaultContext: DefaultArgEvalContext? = nil,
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
            defaultContext: defaultContext,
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
        calleeEffects: LilaEffectSet = .pure,
        defaultContext: DefaultArgEvalContext? = nil,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false,
        allowMonomorphizedViewDeref: Bool = false
    ) throws -> (args: [LilaCallArg], provenances: [TwoComponentProvenance]) {
        guard args.count == params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
        }

        // Evaluate explicit arguments left-to-right first, then omitted default
        // arguments left-to-right in parameter declaration order (A1).
        var evalOrder: [Int] = []
        evalOrder.reserveCapacity(params.count)
        for i in 0..<params.count where !args[i].isDefault {
            evalOrder.append(i)
        }
        for i in 0..<params.count where args[i].isDefault {
            evalOrder.append(i)
        }

        var orderedLowered: [LilaCallArg?] = Array(repeating: nil, count: params.count)
        var orderedAccesses: [CallAccessRecord?] = Array(repeating: nil, count: params.count)
        var orderedProvenances: [TwoComponentProvenance?] = Array(repeating: nil, count: params.count)

        for i in evalOrder {
            let param = params[i]
            let arg = args[i]
            if let label = arg.label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }

            let targetMode = paramAccessMode(for: param, ctx: ctx)
            let preCheckedArg = preChecked?[i]
            let preCheckedProvenance: TwoComponentProvenance
            if preCheckedArg != nil,
               let provenances = preCheckedProvenances,
               i < provenances.count {
                preCheckedProvenance = provenances[i]
            } else {
                preCheckedProvenance = .empty
            }

            let checkOneSlot: (inout CheckContext) throws -> (LilaCallArg, CallAccessRecord, TwoComponentProvenance) = { ctx in
                if arg.marker == .take {
                    try PureReadConditionValidator.forbidTake(ctx: ctx)
                    if ctx.callable.isPure && LilaTypeChecker.hasExternalMutableProvenance(arg.expr, ctx: ctx) {
                        throw LilaCompileError.pureViolation(
                            reason: "pure function cannot transfer external 'single' pointer via 'take' argument for parameter '\(param.name)'"
                        )
                    }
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

                let expectedExprType = expectedExprHint(for: param.type)
                let isClosureArg: Bool = {
                    if case .closureExpr = arg.expr { return true }
                    if case .variable(let vn) = arg.expr, ctx.pendingStatementWhereDecls[vn] != nil { return true }
                    return false
                }()
                var argState = CallArgEvaluationState(
                    arg: arg,
                    param: param,
                    expectedExprType: expectedExprType,
                    isTemp: isTemp,
                    isLocalSelfRef: isLocalSelfRef,
                    isClosureArg: isClosureArg,
                    preCheckedArg: preCheckedArg,
                    preCheckedProvenance: preCheckedProvenance,
                    allowMonomorphizedViewDeref: allowMonomorphizedViewDeref
                )

                let result: CheckedCallArgument
                switch targetMode {
                case .takeSingleConstPtr, .takeSingleMutPtr:
                    result = try checkTakeSinglePointerArgument(&argState, targetMode: targetMode, ctx: &ctx)
                case .takeOptionalSinglePtr:
                    result = try checkTakeOptionalSinglePointerArgument(&argState, ctx: &ctx)
                case .takeValue:
                    result = try checkTakeValueArgument(&argState, ctx: &ctx)
                case .mut:
                    result = try checkMutArgument(&argState, targetMode: targetMode, ctx: &ctx)
                case .multipleConstPtr:
                    result = try checkMultipleConstPtrArgument(&argState, targetMode: targetMode, ctx: &ctx)
                case .linkPtr:
                    result = try checkLinkPtrArgument(&argState, targetMode: targetMode, ctx: &ctx)
                case .syncConstPtr, .syncMutPtr:
                    result = try checkSyncPtrArgument(&argState, targetMode: targetMode, ctx: &ctx)
                case .localMutableView:
                    result = try checkLocalMutableViewArgument(&argState, ctx: &ctx)
                case .view, .borrowed, .byValue:
                    result = try checkViewOrValueArgument(&argState, targetMode: targetMode, ctx: &ctx)
                }

                let valType = result.type
                let outExpr = result.expr
                let takeVarKey = result.takeVarKey
                let isBorrowOnlyReborrow = result.isBorrowOnlyReborrow
                let capturedArgProvenance = argState.capturedProvenance

                // Fresh non-take rvalues are caller-owned temporaries: their drop
                // effects are checked at the caller (including Pure-Read conditions).
                if argState.isTemp && !param.isTake {
                    let tempDropEffects = deinitEffects(of: valType, ctx: ctx)
                    if !tempDropEffects.isPure {
                        try checkLocalValuePureDeinit(
                            valType,
                            context: "temporary argument for parameter '\(param.name)'",
                            ctx: &ctx
                        )
                        try PureReadConditionValidator.forbidEffectsInCondition(
                            operation: "dropping temporary argument for parameter '\(param.name)'",
                            required: tempDropEffects,
                            ctx: ctx
                        )
                    }
                }

                if arg.marker != .take {
                    if targetMode == .takeSingleConstPtr || targetMode == .takeSingleMutPtr || targetMode == .takeOptionalSinglePtr {
                        try PureReadConditionValidator.forbidTake(ctx: ctx)
                    } else if targetMode == .takeValue && (isNonCopyable(valType, ctx: ctx) || isAbstractType(valType, ctx: ctx)) {
                        try PureReadConditionValidator.forbidTake(ctx: ctx)
                    }
                }
                try PureReadConditionValidator.forbidSyncPtrArgument(type: valType, ctx: ctx)

                if !targetMode.isLocal && !containsLocalType(param.type, ctx: ctx) {
                    recordVariableEscape(arg.expr, type: valType, context: "non-local parameter '\(param.name)'", ctx: &ctx)
                }

                let isDirectSlotBorrow = targetMode.isLocal && (param.type.pointeeType?.isPointer == true)
                let isBorrowTarget = (targetMode == .view || targetMode == .mut || targetMode == .borrowed || targetMode == .localMutableView)
                let path = isBorrowTarget
                    ? borrowLockPath(for: arg.expr, exprType: valType, isDirectSlotBorrow: isDirectSlotBorrow, ctx: ctx)
                    : resolveAccessPath(for: arg.expr, ctx: ctx)
                if arg.marker == .mut || targetMode == .mut || targetMode == .localMutableView || arg.marker == .take {
                    try checkGlobalWritePath(arg.expr, ctx: &ctx)
                }
                let cap: BorrowCapability
                if targetMode == .takeValue
                    && !isAbstractType(param.type, ctx: ctx)
                    && !isNonCopyable(param.type, ctx: ctx) {
                    // Generalized `take x: T` for a concrete Copyable type is a value copy.
                    cap = .valueCopy
                } else {
                    cap = targetMode.borrowCapability
                }
                if (cap.isMutableAccess || arg.marker == .mut), !valType.isPointer {
                    LilaTypeChecker.markTargetRootMutated(arg.expr, ctx: &ctx)
                }
                ctx.program.strictness.consumeResultValueIfVariable(arg.expr, env: ctx.program.env)
                let isStatefulSingleClosureBorrow: Bool = {
                    guard case .pointer(let pk, .erasedClosure(_, _, let effects)) = valType,
                          pk.isSingle, !effects.isPure else {
                        return false
                    }
                    return true
                }()
                let argIsExclusive = cap.isExclusive || isStatefulSingleClosureBorrow || isBorrowOnlyReborrow
                if cap.isExclusive, case .variable(let vn) = arg.expr {
                    try noteCapturedPointerMutation(name: vn, ctx: &ctx)
                }
                let transfersCallableOrInvocation: Bool = {
                    guard case .ownedTransfer = cap else { return false }
                    if case .pointer(_, .invocation) = valType { return true }
                    if unboxedCallableInfo(for: valType, env: ctx.program.env) != nil { return true }
                    return false
                }()
                let access = CallAccessRecord(
                    capability: cap,
                    path: path,
                    rootKey: syntacticRootVarKey(arg.expr, env: ctx.program.env),
                    provenance: capturedArgProvenance,
                    isExclusive: argIsExclusive,
                    isTemp: isTemp,
                    takeVar: takeVarKey,
                    preservesProvenanceModes: transfersCallableOrInvocation
                )
                let outLabel = stripMismatchedLabels ? nil : arg.label
                let loweredArg = LilaCallArg(label: outLabel, marker: arg.marker, expr: outExpr, origin: arg.origin)
                return (loweredArg, access, capturedArgProvenance)
            }

            let (loweredArg, access, capturedArgProvenance): (LilaCallArg, CallAccessRecord, TwoComponentProvenance)
            if arg.isDefault, let defCtx = defaultContext {
                (loweredArg, access, capturedArgProvenance) = try withCalleeDefaultScope(defCtx, ctx: &ctx, checkOneSlot)
            } else {
                (loweredArg, access, capturedArgProvenance) = try checkOneSlot(&ctx)
            }
            orderedLowered[i] = loweredArg
            orderedAccesses[i] = access
            orderedProvenances[i] = capturedArgProvenance
        }

        var loweredArgs: [LilaCallArg] = []
        var argAccesses: [CallAccessRecord] = []
        var argProvenances: [TwoComponentProvenance] = []
        loweredArgs.reserveCapacity(params.count)
        argAccesses.reserveCapacity(params.count)
        argProvenances.reserveCapacity(params.count)
        for i in 0..<params.count {
            guard let la = orderedLowered[i],
                  let acc = orderedAccesses[i],
                  let prov = orderedProvenances[i] else {
                throw LilaCompileError.invalidControlFlow("missing checked call argument slot \(i)")
            }
            loweredArgs.append(la)
            argAccesses.append(acc)
            argProvenances.append(prov)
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
                ctx.flow.markMoved(key)
            }
        }

        return (loweredArgs, argProvenances)
    }

    // MARK: - Per-Argument Call Checking Helpers

    private static func evaluateCallArg(
        _ state: inout CallArgEvaluationState,
        ctx: inout CheckContext
    ) throws -> EvaluatedCallArg {
        var out: EvaluatedCallArg
        if let pre = state.preCheckedArg {
            state.capturedProvenance = state.preCheckedProvenance
            out = EvaluatedCallArg(expr: pre.expr, type: pre.type, isolation: pre.isolation)
        } else {
            ctx.lastExprProvenance = .empty
            let evaluated: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)
            if state.isClosureArg {
                let prev = ctx.isCheckingLocalClosureArg
                ctx.isCheckingLocalClosureArg = true
                defer { ctx.isCheckingLocalClosureArg = prev }
                if state.arg.marker == .take {
                    let prevTake = ctx.isCheckingTakeCallArg
                    ctx.isCheckingTakeCallArg = true
                    defer { ctx.isCheckingTakeCallArg = prevTake }
                    evaluated = try checkExprFull(state.arg.expr, expectedType: state.expectedExprType, ctx: &ctx)
                } else {
                    evaluated = try checkExprFull(state.arg.expr, expectedType: state.expectedExprType, ctx: &ctx)
                }
            } else if state.arg.marker == .take {
                let prevTake = ctx.isCheckingTakeCallArg
                ctx.isCheckingTakeCallArg = true
                defer { ctx.isCheckingTakeCallArg = prevTake }
                evaluated = try checkExprFull(state.arg.expr, expectedType: state.expectedExprType, ctx: &ctx)
            } else {
                evaluated = try checkExprFull(state.arg.expr, expectedType: state.expectedExprType, ctx: &ctx)
            }
            state.capturedProvenance = ctx.lastExprProvenance
            out = EvaluatedCallArg(expr: evaluated.expr, type: evaluated.type, isolation: evaluated.isolation)
        }
        if let coerced = try tryCoerceUnboxedCallableToErased(
            expr: out.expr,
            actualType: out.type,
            targetType: state.param.type,
            ctx: &ctx
        ) {
            out = EvaluatedCallArg(expr: coerced.expr, type: coerced.type, isolation: out.isolation)
        }
        return out
    }

    private static func verifyCallArgBaseType(
        _ valType: LilaType,
        param: LilaParam,
        ctx: inout CheckContext
    ) throws {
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

    private static func checkTakeSinglePointerArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        if arg.marker == .mut {
            throw LilaCompileError.pointerError(
                "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
            )
        }
        if arg.marker == .none {
            if state.isLocalSelfRef {
                throw LilaCompileError.pointerError(
                    "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
                )
            }
            if !state.isTemp {
                throw LilaCompileError.pointerError(
                    "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
                )
            }
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            if let origin = evaluated.isolation {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be passed to non-local parameter '\(param.name)'"
                )
            }
            var takeVarKey: VarKey?
            var outExpr: LilaExpr
            if case .pointer(let kind, let srcPointee) = valType {
                switch kind {
                case .local:
                    throw LilaCompileError.pointerError(
                        "borrow '\(valType.descriptionName)' cannot escape to 'take' parameter '\(param.name)'"
                    )
                case .multiple, .sync:
                    throw LilaCompileError.pointerError(
                        "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                    )
                case .single(let srcMut):
                    if targetMode == .takeSingleMutPtr && !srcMut {
                        throw LilaCompileError.pointerError(
                            "cannot obtain mutable access '\(param.type.descriptionName)' for parameter '\(param.name)' from read-only '\(valType.descriptionName)'"
                        )
                    }
                    if targetMode == .takeSingleConstPtr {
                        try validateSingleConstPointeeNoSyncPtr(pointee: srcPointee, param: param, ctx: ctx)
                    }
                    if srcMut && targetMode == .takeSingleConstPtr {
                        if let key = closureArgTakeKey(
                            isClosureArg: state.isClosureArg,
                            checkedExpr: evaluated.expr,
                            ctx: ctx
                        ) {
                            takeVarKey = key
                            outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(evaluated.expr))
                        } else {
                            outExpr = .convertPointer(kind: .single(isMutable: false), expr: evaluated.expr)
                        }
                    } else if let key = closureArgTakeKey(
                        isClosureArg: state.isClosureArg,
                        checkedExpr: evaluated.expr,
                        ctx: ctx
                    ) {
                        takeVarKey = key
                        outExpr = .take(evaluated.expr)
                    } else {
                        outExpr = evaluated.expr
                    }
                }
            } else {
                let targetKind: LilaPointerKind = (targetMode == .takeSingleMutPtr) ? .single(isMutable: true) : .single(isMutable: false)
                if !targetKind.isMutable {
                    try validateSingleConstPointeeNoSyncPtr(pointee: valType, param: param, ctx: ctx)
                }
                outExpr = .allocPointer(kind: targetKind, value: evaluated.expr)
            }
            return CheckedCallArgument(expr: outExpr, type: valType, takeVarKey: takeVarKey)
        }

        // arg.marker == .take
        if state.isLocalSelfRef {
            throw LilaCompileError.pointerError(
                "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
            )
        }
        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        guard let takeKey = resolveTakeVarKey(
            isClosureArg: state.isClosureArg,
            argExpr: arg.expr,
            checkedExpr: evaluated.expr,
            ctx: ctx
        ) else {
            throw LilaCompileError.pointerError(
                "partial move via 'take' is forbidden; 'take' can only move out of a whole variable or extract from a mutable 'Optional<T>' place"
            )
        }
        let varName = takeKey.name
        try forbidTakeOfStructDeinitField(takeKey, ctx: ctx)
        try forbidTakeOfClosureCapturedVariable(varName, includeRepeatReason: true, ctx: &ctx)
        let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
        if case .view = srcKind {
            throw LilaCompileError.pointerError(
                "borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'"
            )
        }
        if case .mut = srcKind {
            throw LilaCompileError.pointerError(
                "borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'"
            )
        }
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
        try validateArgumentConversion(
            param: param,
            source: srcKind,
            sourceType: valType,
            target: targetMode,
            isNonCopyableValue: nonCopyable
        )
        if targetMode == .takeSingleConstPtr,
           case .pointer(_, let pointee) = effectiveValType {
            try validateSingleConstPointeeNoSyncPtr(pointee: pointee, param: param, ctx: ctx)
        }
        let outExpr: LilaExpr
        if case .createInvocation = evaluated.expr {
            outExpr = evaluated.expr
        } else if case .allocPointer = evaluated.expr {
            outExpr = evaluated.expr
        } else if case .loweredClosure = evaluated.expr {
            outExpr = evaluated.expr
        } else if srcKind == .singleMutPtr && targetMode == .takeSingleConstPtr {
            outExpr = .convertPointer(kind: .single(isMutable: false), expr: .take(evaluated.expr))
        } else {
            outExpr = .take(evaluated.expr)
        }
        return CheckedCallArgument(expr: outExpr, type: valType, takeVarKey: takeKey)
    }

    private static func checkTakeOptionalSinglePointerArgument(
        _ state: inout CallArgEvaluationState,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        if arg.marker == .mut {
            throw LilaCompileError.pointerError(
                "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
            )
        }
        if arg.marker == .none {
            if !state.isTemp {
                throw LilaCompileError.pointerError(
                    "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
                )
            }
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            try verifyCallArgBaseType(evaluated.type, param: param, ctx: &ctx)
            if let origin = evaluated.isolation {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be passed to non-local parameter '\(param.name)'"
                )
            }
            return CheckedCallArgument(expr: evaluated.expr, type: evaluated.type)
        }
        let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: param.type, ctx: &ctx)
        return CheckedCallArgument(expr: optTakeExpr, type: optType)
    }

    static func isMutableOptionalPlace(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            guard let binding = ctx.program.env.lookupVariable(name) else { return false }
            if case .pointer(let pk, let pt) = binding.type, pk.isLocal && pk.isMutable,
               optionalNonCopyableEscapablePayload(pt, ctx: ctx) != nil {
                return true
            }
            return binding.isMutable && !binding.isTakeParam
                && optionalNonCopyableEscapablePayload(binding.type, ctx: ctx) != nil
        case .memberAccess:
            return true
        default:
            return false
        }
    }

    private static func checkTakeValueArgument(
        _ state: inout CallArgEvaluationState,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        if arg.marker == .mut {
            throw LilaCompileError.pointerError(
                "call-site marker mismatch for parameter '\(param.name)': expected 'take', found 'mut'"
            )
        }
        let paramIsAbstract = isAbstractType(param.type, ctx: ctx)
        let paramIsNonCopyable = isNonCopyable(param.type, ctx: ctx)
        // §2.2: Concrete Copyable `take` parameter (e.g., monomorphized generic `fn f<T>(take x: T)`):
        // allow both `f(n)` and `f(take n)` (both copy `n`, leaving `n` Live).
        if !paramIsAbstract && !paramIsNonCopyable {
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
            if valType.isPointer && !param.type.isPointer {
                throw LilaCompileError.pointerError(
                    "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                )
            }
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            if let origin = evaluated.isolation {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be passed to non-local parameter '\(param.name)'"
                )
            }
            return CheckedCallArgument(expr: evaluated.expr, type: valType)
        }

        // `!Copyable` or abstract `<T>` parameter:
        if arg.marker == .none {
            if state.isLocalSelfRef {
                throw LilaCompileError.pointerError(
                    "'self' has local access only and cannot be passed to 'take' parameter '\(param.name)'"
                )
            }
            if !state.isTemp {
                throw LilaCompileError.pointerError(
                    "call-site marker mismatch for parameter '\(param.name)': expected 'take', found no marker"
                )
            }
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
            if valType.isPointer && !param.type.isPointer && !paramIsAbstract {
                throw LilaCompileError.pointerError(
                    "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                )
            }
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            if let origin = evaluated.isolation {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be passed to non-local parameter '\(param.name)'"
                )
            }
            return CheckedCallArgument(expr: evaluated.expr, type: valType)
        }

        // arg.marker == .take
        if case .selfRef = arg.expr {
            if ctx.callable.selfMode == .consuming {
                guard let selfType = ctx.callable.selfType else {
                    throw LilaCompileError.pointerError("'self' is not available in this context")
                }
                if ctx.flow.movedVariables.contains(selfMoveKey) {
                    throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
                }
                if ctx.callable.isPure && hasExternalMutableProvenance(.selfRef, ctx: ctx) {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot transfer external 'self' via 'take'")
                }
                try verifyCallArgBaseType(selfType, param: param, ctx: &ctx)
                let moveKey: VarKey? = (isNonCopyable(selfType, ctx: ctx) || isAbstractType(selfType, ctx: ctx)) ? selfMoveKey : nil
                return CheckedCallArgument(expr: .take(.selfRef), type: selfType, takeVarKey: moveKey)
            }
            if ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing {
                throw LilaCompileError.pointerError(
                    "'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                )
            }
            throw LilaCompileError.pointerError("'take' on 'self' is only allowed inside a 'take fn' consuming method")
        }

        if isMutableOptionalPlace(arg.expr, ctx: ctx) {
            let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: param.type, ctx: &ctx)
            try verifyCallArgBaseType(optType, param: param, ctx: &ctx)
            return CheckedCallArgument(expr: optTakeExpr, type: optType)
        }

        guard case .variable(let varName) = arg.expr else {
            // Handles partial moves (e.g., non-Optional `take s.field`), subscripts, and non-addressable rvalues.
            let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: param.type, ctx: &ctx)
            try verifyCallArgBaseType(optType, param: param, ctx: &ctx)
            return CheckedCallArgument(expr: optTakeExpr, type: optType)
        }

        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
            throw LilaCompileError.undefinedVariable(varName)
        }
        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        let takeKey = resolveTakeVarKey(
            isClosureArg: state.isClosureArg,
            argExpr: arg.expr,
            checkedExpr: evaluated.expr,
            ctx: ctx
        ) ?? VarKey(scopeDepth: depth, name: varName)
        try forbidTakeOfStructDeinitField(takeKey, ctx: ctx)
        try forbidTakeOfClosureCapturedVariable(takeKey.name, includeRepeatReason: true, ctx: &ctx)
        if depth == 0 {
            throw LilaCompileError.pointerError(
                "whole-value 'take' is forbidden on global variable '\(varName)'; wrap it in 'var \(varName): Optional<T>' for destructive extraction"
            )
        }
        try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
        if ctx.callable.isPure && hasExternalMutableProvenance(.variable(varName), ctx: ctx) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot transfer external value '\(varName)' via 'take'"
            )
        }
        if case .pointer(let pk, _) = valType {
            if pk.isLocal {
                throw LilaCompileError.pointerError(
                    "borrow '\(valType.descriptionName)' cannot be passed to 'take' parameter '\(param.name)'"
                )
            }
            if !pk.isSingle && !paramIsAbstract {
                throw LilaCompileError.pointerError(
                    "'take' on parameter '\(param.name)' requires 'single const ptr', 'single mut ptr', or a non-copyable value, found '\(valType.descriptionName)'"
                )
            }
            if !param.type.isPointer && !paramIsAbstract {
                throw LilaCompileError.pointerError(
                    "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                )
            }
        }
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
        let nonCopyable = isNonCopyable(effectiveValType, ctx: ctx)
        try validateArgumentConversion(
            param: param,
            source: srcKind,
            sourceType: valType,
            target: .takeValue,
            isNonCopyableValue: nonCopyable
        )
        let finalTakeKey: VarKey? = (!ctx.callable.isCheckingMonomorphizedCopy || nonCopyable) ? takeKey : nil
        return CheckedCallArgument(expr: .take(evaluated.expr), type: valType, takeVarKey: finalTakeKey)
    }

    private static func checkMutArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        if arg.marker == .take {
            throw LilaCompileError.pointerError(
                "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found 'take'"
            )
        }
        if state.isTemp {
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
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
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            return CheckedCallArgument(expr: evaluated.expr, type: valType)
        }

        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        if arg.marker != .mut {
            guard case .pointer(let pk, _) = valType,
                  pk == .local(isMutable: true),
                  isBorrowOnlyMutableLocal(valType, ctx: ctx) else {
                throw LilaCompileError.pointerError(
                    "call-site marker mismatch for parameter '\(param.name)': expected 'mut', found no marker"
                )
            }
        }
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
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
        try validateArgumentConversion(
            param: param,
            source: srcKind,
            sourceType: valType,
            target: targetMode,
            isNonCopyableValue: nonCopyable
        )
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func checkMultipleConstPtrArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        if arg.marker == .mut {
            throw LilaCompileError.pointerError(
                "call-site marker mismatch for parameter '\(param.name)': expected no marker or 'take', found 'mut'"
            )
        }
        if state.isLocalSelfRef {
            throw LilaCompileError.pointerError(
                "'self' has local access only and cannot escape to parameter '\(param.name)' ('\(param.type.descriptionName)')"
            )
        }
        if arg.marker == .take {
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
            guard let takeKey = resolveTakeVarKey(
                isClosureArg: state.isClosureArg,
                argExpr: arg.expr,
                checkedExpr: evaluated.expr,
                ctx: ctx
            ) else {
                throw LilaCompileError.pointerError(
                    "'take' can only be applied to a whole variable of 'single const ptr' or 'single mut ptr' type"
                )
            }
            try forbidTakeOfStructDeinitField(takeKey, ctx: ctx)
            try forbidTakeOfClosureCapturedVariable(takeKey.name, includeRepeatReason: false, ctx: &ctx)
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            guard case .pointer(.single, _) = valType else {
                throw LilaCompileError.pointerError(
                    "'take' for '\(param.type.descriptionName)' requires a 'single const ptr' or 'single mut ptr' variable, found '\(valType.descriptionName)'"
                )
            }
            try validateMultipleConstPtrPointeeIfNeeded(param: param, ctx: ctx)
            return CheckedCallArgument(
                expr: .convertPointer(kind: .multiple(isMutable: false), expr: .take(evaluated.expr)),
                type: valType,
                takeVarKey: takeKey
            )
        }

        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        if let origin = evaluated.isolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
            )
        }
        if state.isTemp && !valType.isPointer {
            try validateMultipleConstPtrPointeeIfNeeded(param: param, ctx: ctx)
            return CheckedCallArgument(
                expr: .allocPointer(kind: .multiple(isMutable: false), value: evaluated.expr),
                type: valType
            )
        }
        if state.isTemp, case .pointer(let k, _) = valType {
            switch k {
            case .multiple(false):
                return CheckedCallArgument(expr: evaluated.expr, type: valType)
            case .single:
                try validateMultipleConstPtrPointeeIfNeeded(param: param, ctx: ctx)
                return CheckedCallArgument(
                    expr: .convertPointer(kind: .multiple(isMutable: false), expr: evaluated.expr),
                    type: valType
                )
            case .multiple(true), .sync:
                throw LilaCompileError.pointerError(
                    "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                )
            case .local:
                throw LilaCompileError.pointerError(
                    "borrow '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                )
            }
        }
        let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
        if srcKind == .singleConstPtr || srcKind == .singleMutPtr {
            throw LilaCompileError.pointerError(
                "cannot share single pointer without 'take'; use 'take \(arg.expr)' to promote to '\(param.type.descriptionName)'"
            )
        }
        let nonCopyable = !state.isTemp && isNonCopyable(effectiveValType, ctx: ctx)
        try validateArgumentConversion(
            param: param,
            source: srcKind,
            sourceType: valType,
            target: targetMode,
            isNonCopyableValue: nonCopyable
        )
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func checkLinkPtrArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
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
            let evaluated = try evaluateCallArg(&state, ctx: &ctx)
            let valType = evaluated.type
            guard let takeKey = resolveTakeVarKey(
                isClosureArg: state.isClosureArg,
                argExpr: arg.expr,
                checkedExpr: evaluated.expr,
                ctx: ctx
            ) else {
                throw LilaCompileError.pointerError(
                    "'take' can only be applied to a whole variable of 'single mut ptr' type"
                )
            }
            try forbidTakeOfStructDeinitField(takeKey, ctx: ctx)
            try forbidTakeOfClosureCapturedVariable(takeKey.name, includeRepeatReason: false, ctx: &ctx)
            try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
            guard case .pointer(.single(isMutable: true), _) = valType else {
                throw LilaCompileError.pointerError(
                    "cannot absorb '\(valType.descriptionName)' into '\(param.type.descriptionName)' for parameter '\(param.name)'; 'take' absorption requires 'single mut ptr'"
                )
            }
            try validateLinkPtrPointeeIfNeeded(param: param, ctx: ctx)
            return CheckedCallArgument(
                expr: .convertPointer(kind: .multiple(isMutable: true), expr: .take(evaluated.expr)),
                type: valType,
                takeVarKey: takeKey
            )
        }

        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        if let origin = evaluated.isolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be passed to parameter '\(param.name)'"
            )
        }
        if state.isTemp && !valType.isPointer {
            guard ctx.callable.selfMode != .readOnly else {
                throw LilaCompileError.pointerError(
                    "cannot allocate '\(param.type.descriptionName)' for parameter '\(param.name)' in a non-mutating method"
                )
            }
            try validateLinkPtrPointeeIfNeeded(param: param, ctx: ctx)
            return CheckedCallArgument(
                expr: .allocPointer(kind: .multiple(isMutable: true), value: evaluated.expr),
                type: valType
            )
        }
        if state.isTemp, case .pointer(let k, _) = valType {
            switch k {
            case .multiple(true):
                return CheckedCallArgument(expr: evaluated.expr, type: valType)
            case .single(true):
                guard ctx.callable.selfMode != .readOnly else {
                    throw LilaCompileError.pointerError(
                        "cannot absorb '\(valType.descriptionName)' into '\(param.type.descriptionName)' for parameter '\(param.name)' in a non-mutating method"
                    )
                }
                try validateLinkPtrPointeeIfNeeded(param: param, ctx: ctx)
                return CheckedCallArgument(
                    expr: .convertPointer(kind: .multiple(isMutable: true), expr: evaluated.expr),
                    type: valType
                )
            case .single(false), .multiple(false), .sync:
                throw LilaCompileError.pointerError(
                    "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
                )
            case .local:
                throw LilaCompileError.pointerError(
                    "borrow '\(valType.descriptionName)' cannot escape to parameter '\(param.name)'"
                )
            }
        }
        let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
        let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
        if srcKind == .singleMutPtr || srcKind == .singleConstPtr {
            throw LilaCompileError.pointerError(
                "cannot absorb single pointer without 'take'; use 'take \(arg.expr)' to absorb into '\(param.type.descriptionName)'"
            )
        }
        let nonCopyable = !state.isTemp && isNonCopyable(effectiveValType, ctx: ctx)
        try validateArgumentConversion(
            param: param,
            source: srcKind,
            sourceType: valType,
            target: targetMode,
            isNonCopyableValue: nonCopyable
        )
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func checkSyncPtrArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let param = state.param
        try rejectUnexpectedCallMarker(state.arg, param: param)
        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        if let origin = evaluated.isolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be passed to parameter '\(param.name)'"
            )
        }
        guard case .pointer(.sync(let srcMut), _) = valType else {
            throw LilaCompileError.pointerError(
                "cannot convert '\(valType.descriptionName)' to '\(param.type.descriptionName)' for parameter '\(param.name)'"
            )
        }
        if targetMode == .syncMutPtr && !srcMut {
            throw DiagnosticBuilder.cannotUpgradeSyncConstPtr(from: valType, to: param.type)
        }
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func checkLocalMutableViewArgument(
        _ state: inout CallArgEvaluationState,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let param = state.param
        try rejectUnexpectedCallMarker(state.arg, param: param)
        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        if !state.isTemp && isAddressablePathMutable(state.arg.expr, ctx: ctx) == .ordinaryLet {
            throw LilaCompileError.pointerError(
                "cannot obtain mutable view for parameter '\(param.name)' from read-only binding"
            )
        }
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func checkViewOrValueArgument(
        _ state: inout CallArgEvaluationState,
        targetMode: ParamAccessMode,
        ctx: inout CheckContext
    ) throws -> CheckedCallArgument {
        let arg = state.arg
        let param = state.param
        let isNonPointerMode = (targetMode == .byValue || targetMode == .borrowed)
        let isLocalViewParam = containsLocalType(param.type, ctx: ctx)
        // Generic `take T` / `Callable*(take T)` slots normalize to non-take when T
        // resolves to a concrete Copyable type; allow the retained source `take`
        // marker during monomorphized-copy / deferred-template rechecking only.
        let allowMonomorphizedCopyableTake = (arg.marker == .take)
            && (ctx.callable.isCheckingMonomorphizedCopy || ctx.callable.isDeferredComptimeTemplateSpecialization)
            && isNonPointerMode
            && !isNonCopyable(param.type, ctx: ctx)
        if !allowMonomorphizedCopyableTake {
            try rejectUnexpectedCallMarker(arg, param: param)
        }
        if isNonPointerMode && state.isLocalSelfRef {
            throw LilaCompileError.pointerError(
                "'self' has local access only and cannot escape to parameter '\(param.name)'"
            )
        }
        let evaluated = try evaluateCallArg(&state, ctx: &ctx)
        let valType = evaluated.type
        try verifyCallArgBaseType(valType, param: param, ctx: &ctx)
        let isReadOnlyIsolatedSinglePtrBorrow: Bool = {
            guard targetMode == .borrowed, !param.isTake,
                  case .pointer(.single, _) = valType else { return false }
            return true
        }()
        if let origin = evaluated.isolation, !targetMode.isLocal && !isLocalViewParam && !isReadOnlyIsolatedSinglePtrBorrow {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be passed to non-local parameter '\(param.name)' of type '\(param.type.descriptionName)'; use a 'view' parameter"
            )
        }
        if case .view = targetMode,
           containsSyncPtr(valType, ctx: ctx) != nil || isSynchronizedObjectType(valType, env: ctx.program.env) {
            throw LilaCompileError.pointerError(
                "cannot form 'view' borrow from synchronized type '\(valType.descriptionName)'"
            )
        }
        if targetMode == .borrowed, !param.isTake,
           containsSyncPtr(valType, ctx: ctx) != nil {
            throw LilaCompileError.pointerError(
                "cannot auto-borrow '\(valType.descriptionName)' containing a synchronized pointer; pass it via 'take' or access its elements directly"
            )
        }
        if case .pointer(let outerK, .pointer(let innerK, _)) = valType, outerK.isLocal {
            let srcKind: PointerSourceKind = (outerK.isMutable && innerK.isMutable && !innerK.isLink) ? .mut : .view
            let nonCopyable = !state.isTemp && isNonCopyable(valType, ctx: ctx)
            try validateArgumentConversion(
                param: param,
                source: srcKind,
                sourceType: valType,
                target: targetMode,
                isNonCopyableValue: nonCopyable
            )
        } else if state.isTemp, case .pointer(let k, _) = valType {
            let srcKind = pointerSourceKind(for: k, selfMode: ctx.callable.selfMode, isCaptured: false)
            let nonCopyable = isNonCopyable(valType, ctx: ctx)
            if let msg = checkPointerConversion(
                paramName: param.name,
                source: srcKind,
                sourceType: valType,
                target: targetMode,
                targetType: param.type,
                isNonCopyableValue: nonCopyable
            ) {
                try throwViewArgumentConversionError(
                    msg: msg,
                    valType: valType,
                    param: param,
                    isNonPointerMode: isNonPointerMode
                )
            }
        } else {
            let effectiveValType = effectiveCallArgType(valType, paramType: param.type, ctx: ctx)
            let srcKind = sourceKind(for: arg.expr, type: effectiveValType, ctx: ctx)
            let nonCopyable = !state.isTemp && isNonCopyable(effectiveValType, ctx: ctx)
            let canReborrowBorrowOnly = isNonPointerMode && nonCopyable && isBorrowOnlyMutableLocal(effectiveValType, ctx: ctx)
            var isBorrowOnlyReborrow = false
            if canReborrowBorrowOnly {
                isBorrowOnlyReborrow = true
                try PureReadConditionValidator.forbidMutArgument(paramName: param.name, ctx: ctx)
            } else if ctx.readOnlyConditionContext != nil && isNonPointerMode && isBorrowOnlyMutableLocal(effectiveValType, ctx: ctx) {
                try PureReadConditionValidator.forbidMutArgument(paramName: param.name, ctx: ctx)
            }
            let allowViewPCompat = state.allowMonomorphizedViewDeref
                && isNonPointerMode
                && srcKind == .view
                && !param.isTake
                && !param.isMutable
                && valType.pointerKind == .local(isMutable: false)
                && valType.pointeeType == param.type
                && satisfiesEscapable(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams, localTypeParams: ctx.callable.localTypeParams)
                && !containsSynchronizedObject(param.type, env: ctx.program.env)
            if !allowViewPCompat, let msg = checkPointerConversion(
                paramName: param.name,
                source: srcKind,
                sourceType: valType,
                target: targetMode,
                targetType: param.type,
                isNonCopyableValue: canReborrowBorrowOnly ? false : nonCopyable
            ) {
                try throwViewArgumentConversionError(
                    msg: msg,
                    valType: valType,
                    param: param,
                    isNonPointerMode: isNonPointerMode
                )
            }
            return CheckedCallArgument(
                expr: evaluated.expr,
                type: valType,
                isBorrowOnlyReborrow: isBorrowOnlyReborrow
            )
        }
        return CheckedCallArgument(expr: evaluated.expr, type: valType)
    }

    private static func resolveTakeVarKey(
        isClosureArg: Bool,
        argExpr: LilaExpr,
        checkedExpr: LilaExpr,
        ctx: CheckContext
    ) -> VarKey? {
        if isClosureArg, case .variable(let mangledName) = checkedExpr,
           let (_, depth) = ctx.program.env.lookupVariableWithDepth(mangledName) {
            return VarKey(scopeDepth: depth, name: mangledName)
        }
        if case .variable(let vName) = argExpr,
           let (_, depth) = ctx.program.env.lookupVariableWithDepth(vName) {
            return VarKey(scopeDepth: depth, name: vName)
        }
        return nil
    }

    private static func closureArgTakeKey(
        isClosureArg: Bool,
        checkedExpr: LilaExpr,
        ctx: CheckContext
    ) -> VarKey? {
        guard isClosureArg, case .variable(let mangledName) = checkedExpr,
              let (_, depth) = ctx.program.env.lookupVariableWithDepth(mangledName) else {
            return nil
        }
        return VarKey(scopeDepth: depth, name: mangledName)
    }

    private static func forbidTakeOfStructDeinitField(
        _ takeKey: VarKey,
        ctx: CheckContext
    ) throws {
        guard ctx.callable.isInStructDeinit,
              takeKey.scopeDepth == ctx.callable.structDeinitFieldScopeDepth,
              ctx.callable.structDeinitFields.contains(takeKey.name) else {
            return
        }
        throw LilaCompileError.pointerError(
            "'take' cannot move out of field '\(takeKey.name)'"
        )
    }

    private static func forbidTakeOfClosureCapturedVariable(
        _ varName: String,
        includeRepeatReason: Bool,
        ctx: inout CheckContext
    ) throws {
        guard ctx.closureCapturedVarNames.contains(varName) else { return }
        if ctx.isCheckingUnboxedClosureBody && ctx.closureTakeableCaptureNames.contains(varName) {
            ctx.closureConsumedCaptureNames.insert(varName)
            return
        }
        let reason = includeRepeatReason ? ", because the closure may be called more than once" : ""
        throw LilaCompileError.closureError(
            "'\(varName)' is captured by the closure and cannot be moved inside it\(reason)"
        )
    }

    private static func effectiveCallArgType(
        _ valType: LilaType,
        paramType: LilaType,
        ctx: CheckContext
    ) -> LilaType {
        guard !valType.isPointer,
              ctx.program.env.isImmediateNewtypeConversion(from: valType, to: paramType) else {
            return valType
        }
        return ctx.program.env.eraseToRuntimeType(valType)
    }

    private static func validateArgumentConversion(
        param: LilaParam,
        source: PointerSourceKind,
        sourceType: LilaType,
        target: ParamAccessMode,
        isNonCopyableValue: Bool
    ) throws {
        if let msg = checkPointerConversion(
            paramName: param.name,
            source: source,
            sourceType: sourceType,
            target: target,
            targetType: param.type,
            isNonCopyableValue: isNonCopyableValue
        ) {
            throw LilaCompileError.pointerError(msg)
        }
    }

    private static func throwViewArgumentConversionError(
        msg: String,
        valType: LilaType,
        param: LilaParam,
        isNonPointerMode: Bool
    ) throws {
        if isNonPointerMode, case .pointer(let lk, .erasedClosure) = valType, lk.isLocal {
            throw LilaCompileError.pointerError(
                "local closure '\(valType.descriptionName)' cannot escape to non-local parameter '\(param.name)' ('\(param.type.descriptionName)')"
            )
        }
        throw LilaCompileError.pointerError(msg)
    }

    private static func validateSingleConstPointeeNoSyncPtr(
        pointee: LilaType,
        param: LilaParam,
        ctx: CheckContext
    ) throws {
        if let offending = containsSyncPtr(pointee, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "'\(param.type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
            )
        }
    }

    private static func validateMultipleConstPtrPointeeIfNeeded(
        param: LilaParam,
        ctx: CheckContext
    ) throws {
        if let pointee = param.type.pointeeType {
            try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: param.type, ctx: ctx)
        }
    }

    private static func validateLinkPtrPointeeIfNeeded(
        param: LilaParam,
        ctx: CheckContext
    ) throws {
        if let pointee = param.type.pointeeType {
            try validateLinkPtrPointee(pointee: pointee, pointerType: param.type, ctx: ctx)
        }
    }

    private static func rejectUnexpectedCallMarker(_ arg: LilaCallArg, param: LilaParam) throws {
        guard arg.marker != .none else { return }
        let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
        throw LilaCompileError.pointerError(
            "call-site marker mismatch for parameter '\(param.name)': expected no marker, found \(actDesc)"
        )
    }

    private static func pointerSourceKind(
        for kind: LilaPointerKind,
        selfMode: LilaSelfMode?,
        isCaptured: Bool
    ) -> PointerSourceKind {
        switch kind {
        case .single(false): return .singleConstPtr
        case .single(true): return .singleMutPtr
        case .multiple(false): return .multipleConstPtr
        case .multiple(true):
            let isReadOnly = (selfMode == .readOnly) || isCaptured
            return .linkPtr(isReadOnly: isReadOnly)
        case .sync: return .syncMutPtr
        case .local(false): return .view
        case .local(true): return .mut
        }
    }

    private static func provenanceRootIsExclusive(
        _ root: ProvenanceRoot,
        access: CallAccessRecord
    ) -> Bool {
        root.mode == .exclusive || (access.isExclusive && !access.preservesProvenanceModes)
    }

    private static func effectiveBorrowAccesses(_ access: CallAccessRecord) -> [EffectiveBorrowAccess] {
        var list: [EffectiveBorrowAccess] = []
        if let path = access.path {
            list.append(EffectiveBorrowAccess(path: path, isExclusive: access.isExclusive))
        }
        for root in access.provenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
            list.append(EffectiveBorrowAccess(
                path: root.path,
                isExclusive: provenanceRootIsExclusive(root, access: access)
            ))
        }
        return list
    }

    private static func areDisjointFieldsOnSameVariable(_ a: AccessPath?, _ b: AccessPath?) -> Bool {
        guard let a, let b else { return false }
        return !a.fields.isEmpty && !b.fields.isEmpty
            && a.rootScopeDepth == b.rootScopeDepth
            && a.rootName == b.rootName
            && !a.overlaps(b)
    }

    /// Returns true when `ancestor` is the same root path or a prefix of `path`.
    private static func pathIsAncestorOrSame(_ ancestor: AccessPath, of path: AccessPath) -> Bool {
        guard ancestor.rootScopeDepth == path.rootScopeDepth,
              ancestor.rootName == path.rootName,
              ancestor.fields.count <= path.fields.count else {
            return false
        }
        return Array(path.fields.prefix(ancestor.fields.count)) == ancestor.fields
    }

    /// Unified call-site borrow & exclusivity checker.
    /// Enforces all four overlap rules through `BorrowCapability` so `view`/`mut` parameters,
    /// automatic borrows, `mutating self`, and destructive `Optional` `take`
    /// share a single exclusivity implementation:
    ///   1. `for..in` iterated-path exclusivity
    ///   2. Mutable-global vs `@effects(Globals)` shared-borrow aliasing guard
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
                                "cannot pass mutable global '\(name)' as a 'mut' argument to a function with '@effects(\(calleeEffects.description))'"
                            } else {
                                "cannot pass mutable global '\(name)' as an exclusive borrow to a function with '@effects(\(calleeEffects.description))'"
                            }
                        },
                        sharedMessage: {
                            "cannot pass mutable global '\($0)' to a read-only borrowed parameter of a function with '@effects(\(calleeEffects.description))'; copy it into a local variable first"
                        },
                        ctx: ctx
                    )
                }
            }
            for root in access.provenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
                if (root.mode == .exclusive || access.isExclusive),
                   ctx.flow.iteratedPaths.contains(where: {
                       $0.overlaps(root.path) && root.path.fields.count <= $0.fields.count
                   }) {
                    throw LilaCompileError.pointerError(
                        "cannot mutably borrow '\(root.path.rootName)' while it is being iterated in a 'for..in' loop"
                    )
                }
                try BorrowLockValidator.checkMutableGlobalCallConflict(
                    path: root.path,
                    isExclusive: root.mode == .exclusive || access.isExclusive,
                    calleeEffects: calleeEffects,
                    exclusiveMessage: {
                        "cannot pass mutable global '\($0)' as an exclusive borrow to a function with '@effects(\(calleeEffects.description))'"
                    },
                    sharedMessage: {
                        "cannot pass borrow of mutable global '\($0)' to a function with '@effects(\(calleeEffects.description))'"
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
                    "cannot call mutating method with '@effects(\(calleeEffects.description))' on mutable global '\($0)'"
                },
                sharedMessage: {
                    "cannot call method with '@effects(\(calleeEffects.description))' on mutable global '\($0)'; copy it into a local variable first"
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
                    "cannot call mutating method with '@effects(\(calleeEffects.description))' on borrow of mutable global '\($0)'"
                },
                sharedMessage: {
                    "cannot call method with '@effects(\(calleeEffects.description))' on borrow of mutable global '\($0)'"
                },
                ctx: ctx
            )
        }

        // 3. Argument vs argument: overlapping paths conflict if either access is exclusive.
        for i in 0..<args.count {
            let effI = effectiveBorrowAccesses(args[i])
            guard !effI.isEmpty else { continue }
            for j in (i + 1)..<args.count {
                if areDisjointFieldsOnSameVariable(args[i].path, args[j].path) {
                    // Disjoint direct fields on the same variable are non-overlapping; still
                    // reject if a non-ancestor provenance root overlaps the other direct path.
                    let directI = args[i].path!
                    let directJ = args[j].path!
                    for root in args[i].provenance.allRoots
                    where root.path.rootScopeDepth != tempRootDepth
                        && !pathIsAncestorOrSame(root.path, of: directI) {
                        if root.path.overlaps(directJ) && provenanceRootIsExclusive(root, access: args[j]) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(root.path.rootName)' in function call"
                            )
                        }
                    }
                    for root in args[j].provenance.allRoots
                    where root.path.rootScopeDepth != tempRootDepth
                        && !pathIsAncestorOrSame(root.path, of: directJ) {
                        if root.path.overlaps(directI) && provenanceRootIsExclusive(root, access: args[i]) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(root.path.rootName)' in function call"
                            )
                        }
                    }
                    continue
                }
                let effJ = effectiveBorrowAccesses(args[j])
                guard !effJ.isEmpty else { continue }
                for accessI in effI {
                    for accessJ in effJ {
                        if accessI.path.overlaps(accessJ.path) && (accessI.isExclusive || accessJ.isExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(accessI.path.rootName)' in function call"
                            )
                        }
                    }
                }
            }
        }

        // 4. Receiver vs argument: mutating receiver conflicts with overlapping
        // pointer or addressable borrowed arguments; read-only receiver conflicts with exclusive arguments.
        var receiverEntries: [EffectiveBorrowAccess] = []
        if let recvPath = receiverPath {
            receiverEntries.append(EffectiveBorrowAccess(path: recvPath, isExclusive: receiverCapability.isExclusive))
        }
        for root in receiverProvenance.allRoots where root.path.rootScopeDepth != tempRootDepth {
            receiverEntries.append(EffectiveBorrowAccess(
                path: root.path,
                isExclusive: root.mode == .exclusive || receiverCapability.isExclusive
            ))
        }
        if !receiverEntries.isEmpty {
            for access in args {
                if case .valueCopy = access.capability, access.provenance.isEmpty { continue }
                if case .sharedBorrow(isExplicitLocal: false) = access.capability, access.isTemp, access.provenance.isEmpty { continue }
                if areDisjointFieldsOnSameVariable(receiverPath, access.path) {
                    let receiverDirect = receiverPath!
                    let argDirect = access.path!
                    for root in receiverProvenance.allRoots
                    where root.path.rootScopeDepth != tempRootDepth
                        && !pathIsAncestorOrSame(root.path, of: receiverDirect) {
                        if root.path.overlaps(argDirect)
                            && (root.mode == .exclusive || receiverCapability.isExclusive || access.isExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(root.path.rootName)' between method receiver and argument"
                            )
                        }
                    }
                    for root in access.provenance.allRoots
                    where root.path.rootScopeDepth != tempRootDepth
                        && !pathIsAncestorOrSame(root.path, of: argDirect) {
                        if root.path.overlaps(receiverDirect)
                            && (root.mode == .exclusive || access.isExclusive || receiverCapability.isExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(root.path.rootName)' between method receiver and argument"
                            )
                        }
                    }
                    continue
                }
                let effArgs = effectiveBorrowAccesses(access)
                for receiver in receiverEntries {
                    for argAccess in effArgs {
                        if receiver.path.overlaps(argAccess.path) && (receiver.isExclusive || argAccess.isExclusive) {
                            throw LilaCompileError.pointerError(
                                "conflicting access to overlapping path '\(receiver.path.rootName)' between method receiver and argument"
                            )
                        }
                    }
                }
            }
        }
    }

}
