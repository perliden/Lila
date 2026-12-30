// FormatChecking.swift
//
// Type-directed dispatch for fmt"..." interpolation and the compiler-recognized
// __formatDisplay<T> stdlib helper used by std.io printing.

import Foundation

extension LilaTypeChecker {
    private static func formattableConstraint() -> LilaTypespecExpr {
        .named(name: LilaStdlibNames.formattable, typeArgs: [])
    }

    private static func typeConformsToFormattable(_ type: LilaType, ctx: CheckContext) -> Bool {
        typeSatisfies(type, formattableConstraint(), ctx: ctx)
    }

    private static func peelProbeType(_ type: LilaType) -> LilaType {
        var current = type
        while case .pointer(_, let inner) = current {
            current = inner
        }
        return current
    }

    private static func isPointerSlotWithBorrowablePointee(_ type: LilaType, ctx: CheckContext) -> LilaType? {
        guard case .pointer(let kind, let pointee) = type else { return nil }
        switch kind {
        case .local(isMutable: _), .single, .multiple(isMutable: false):
            guard !containsLocalType(pointee, ctx: ctx) else { return nil }
            return pointee
        case .multiple(isMutable: true), .sync:
            return nil
        }
    }

    private static func isDebugStringType(_ type: LilaType) -> Bool {
        switch peelProbeType(type) {
        case .string, .custom(LilaStdlibNames.stringSlice):
            return true
        default:
            return false
        }
    }

    private static func checkPrecheckedHelperCall(
        canonicalName: String,
        typeArg: LilaType,
        originalArgExpr: LilaExpr,
        checkedArgExpr: LilaExpr,
        checkedArgType: LilaType,
        checkedArgIsolation: IsolationOrigin?,
        checkedArgProvenance: TwoComponentProvenance,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        guard let sig = ctx.program.env.lookupFunctionOrAlias(canonicalName) else {
            throw LilaCompileError.undefinedFunction(canonicalName)
        }
        let args = [LilaCallArg(expr: originalArgExpr)]
        let preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = [
            (checkedArgExpr, checkedArgType, checkedArgIsolation)
        ]
        let meta = ArgInvocationMeta(
            origin: nil,
            isAbstract: false,
            containsLocal: containsLocalType(checkedArgType, ctx: ctx),
            provenance: checkedArgProvenance
        )
        let (callExpr, retType, _, _) = try checkGenericFunctionCallInternal(
            sig: sig,
            explicitTypeArgs: [typeArg],
            args: args,
            expectedType: .string,
            tryErrorHint: nil,
            checkEffectsAtCallSite: true,
            rejectAllIsolation: false,
            precomputedArgs: (preChecked: preChecked, invMeta: [meta]),
            ctx: &ctx
        )
        return (callExpr, retType)
    }

    /// Handles the stdlib-only `__formatDisplay<T>(value)` intrinsic by choosing
    /// the concrete Formattable or structural helper at monomorphization.
    static func checkFormatDisplayCall(
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard let typeArgs = explicitTypeArgs, typeArgs.count == 1 else {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: "__formatDisplay",
                expected: 1,
                actual: explicitTypeArgs?.count ?? 0
            )
        }
        guard args.count == 1 else {
            throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
        }
        let displayType = typeArgs[0]
        if typeConformsToFormattable(displayType, ctx: ctx) {
            let helper: String
            if case .pointer(.sync, _) = displayType {
                helper = LilaStdlibNames.formatFormattable
            } else if isPointerSlotWithBorrowablePointee(displayType, ctx: ctx) != nil {
                helper = LilaStdlibNames.formatFormattableBorrow
            } else {
                helper = LilaStdlibNames.formatFormattable
            }
            let arg = args[0]
            let call: LilaExpr
            if helper == LilaStdlibNames.formatFormattableBorrow,
               case .pointer(_, let pointee) = displayType {
                call = .genericCall(name: helper, typeArgs: [pointee], args: [arg])
            } else {
                call = .genericCall(name: helper, typeArgs: [displayType], args: [arg])
            }
            let result = try checkExprFull(call, expectedType: expectedType ?? .string, ctx: &ctx)
            return (result.expr, result.type)
        }
        if !containsAbstractTypeParam(displayType, ctx: ctx) {
            try validatePrintableType(displayType, operation: "__formatDisplay", ctx: ctx)
            let helper: String
            let call: LilaExpr
            if let pointee = isPointerSlotWithBorrowablePointee(displayType, ctx: ctx) {
                helper = LilaStdlibNames.formatStructuralBorrow
                call = .genericCall(name: helper, typeArgs: [pointee], args: [args[0]])
            } else {
                helper = LilaStdlibNames.formatStructural
                call = .genericCall(name: helper, typeArgs: [displayType], args: [args[0]])
            }
            let result = try checkExprFull(call, expectedType: expectedType ?? .string, ctx: &ctx)
            return (result.expr, result.type)
        }
        // Abstract unconstrained/non-Formattable T: defer dispatch to the
        // eventual monomorphization. The raw body keeps the source call and is
        // re-checked with concrete type arguments.
        if ctx.callable.isAdaptsScope {
            ctx.callable.sawAdaptingOperation = true
        } else {
            ctx.callable.invokedEffectAgnosticRequirement = true
        }
        let param = LilaParam(name: "value", type: displayType)
        let slots = try resolveCallArguments(
            args: args,
            params: [param],
            callableName: "__formatDisplay",
            ctx: ctx
        )
        let (loweredArgs, _) = try checkPointerAwareCallArgumentsWithProvenance(
            slots.map(\.arg),
            params: [param],
            calleeEffects: .pure,
            ctx: &ctx
        )
        return (
            .intrinsicCall(
                name: IRIntrinsic.formatValue.rawValue,
                typeArgs: [displayType],
                args: [loweredArgs[0].expr]
            ),
            .string
        )
    }

    private enum InterpolatedSlotDisposition {
        case directString(LilaExpr)
        case helper(canonicalName: String, typeArg: LilaType)
    }

    private static func resolveInterpolatedSlotDisposition(
        rawExpr: LilaExpr,
        checkedExpr: LilaExpr,
        slotType: LilaType,
        isDebug: Bool,
        ctx: inout CheckContext
    ) throws -> InterpolatedSlotDisposition {
        if isDebug {
            if isDebugStringType(slotType) {
                if let pointee = isPointerSlotWithBorrowablePointee(slotType, ctx: ctx) {
                    return .helper(canonicalName: LilaStdlibNames.fmtDebugQuotedBorrow, typeArg: pointee)
                }
                return .helper(canonicalName: LilaStdlibNames.fmtDebugQuoted, typeArg: slotType)
            }
            if !containsAbstractTypeParam(slotType, ctx: ctx) {
                try validatePrintableType(slotType, operation: "fmt debug formatting", ctx: ctx)
            }
            if let pointee = isPointerSlotWithBorrowablePointee(slotType, ctx: ctx) {
                return .helper(canonicalName: LilaStdlibNames.formatStructuralBorrow, typeArg: pointee)
            }
            return .helper(canonicalName: LilaStdlibNames.formatStructural, typeArg: slotType)
        }

        if ctx.callable.isAdaptsScope && containsAbstractTypeParam(slotType, ctx: ctx) {
            ctx.callable.sawAdaptingOperation = true
        }
        if slotType == .string {
            return .directString(checkedExpr)
        }
        if typeConformsToFormattable(slotType, ctx: ctx) {
            if let pointee = isPointerSlotWithBorrowablePointee(slotType, ctx: ctx) {
                return .helper(canonicalName: LilaStdlibNames.formatFormattableBorrow, typeArg: pointee)
            }
            return .helper(canonicalName: LilaStdlibNames.formatFormattable, typeArg: slotType)
        }
        if !containsAbstractTypeParam(slotType, ctx: ctx) {
            try validatePrintableType(slotType, operation: "fmt interpolation", ctx: ctx)
        }
        if let pointee = isPointerSlotWithBorrowablePointee(slotType, ctx: ctx) {
            return .helper(canonicalName: LilaStdlibNames.formatStructuralBorrow, typeArg: pointee)
        }
        return .helper(canonicalName: LilaStdlibNames.formatStructural, typeArg: slotType)
    }

    static func checkInterpolatedStringExpr(
        parts: [LilaInterpolatedPart],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        var renderedParts: [LilaExpr] = []
        var literalBuffer = ""
        func flushLiteral() {
            if !literalBuffer.isEmpty {
                renderedParts.append(.string(literalBuffer))
                literalBuffer = ""
            }
        }

        for part in parts {
            switch part {
            case .literal(let text):
                literalBuffer += text
            case .expression(let rawExpr, let isDebug):
                flushLiteral()
                switch rawExpr {
                case .take, .mutBorrow:
                    throw LilaCompileError.pointerError(
                        "'take' and 'mut' are not allowed at the top level of a fmt interpolation slot"
                    )
                default:
                    break
                }
                ctx.lastExprProvenance = .empty
                let (checkedExpr, slotType, slotIso) = try checkExprFull(
                    rawExpr,
                    expectedType: nil,
                    ctx: &ctx
                )
                let slotProvenance = ctx.lastExprProvenance
                let disposition = try resolveInterpolatedSlotDisposition(
                    rawExpr: rawExpr,
                    checkedExpr: checkedExpr,
                    slotType: slotType,
                    isDebug: isDebug,
                    ctx: &ctx
                )
                let rendered: LilaExpr
                switch disposition {
                case .directString(let expr):
                    if !isAddressablePath(rawExpr, ctx: ctx) {
                        try checkLocalValuePureDeinit(
                            slotType,
                            context: "interpolated segment temporary",
                            ctx: &ctx
                        )
                    }
                    rendered = expr
                case .helper(let canonicalName, let typeArg):
                    let (expr, _) = try checkPrecheckedHelperCall(
                        canonicalName: canonicalName,
                        typeArg: typeArg,
                        originalArgExpr: rawExpr,
                        checkedArgExpr: checkedExpr,
                        checkedArgType: slotType,
                        checkedArgIsolation: slotIso,
                        checkedArgProvenance: slotProvenance,
                        ctx: &ctx
                    )
                    rendered = expr
                }
                renderedParts.append(rendered)
            }
        }
        flushLiteral()

        guard let first = renderedParts.first else {
            return (.string(""), .string, nil)
        }
        if renderedParts.count == 1 {
            if parts.count == 1, case .literal(let text) = parts[0] {
                return (.string(text), .string, nil)
            }
            return (first, .string, nil)
        }
        var combined = first
        for next in renderedParts.dropFirst() {
            combined = .binary(op: .concat, lhs: combined, rhs: next)
        }
        return (combined, .string, nil)
    }
}
