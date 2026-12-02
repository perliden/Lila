// LilaComptimeEvaluator.swift
//
// Pass 5 compile-time execution engine and read-only reflection evaluator for LILA.
// Evaluates `comptime { ... }` blocks and folds `comptime <expr>` expressions into
// lowered constant AST nodes before runtime execution, enforcing step and recursion bounds.

import Foundation

enum LilaComptimeEvaluator {
    private static let maxSteps = 100_000
    private static let maxCallDepth = 128

    // MARK: - Compile-Time Values & Environments

    private struct ReflectFieldInfo: Equatable {
        let name: String
        let typeName: String
        let fieldType: LilaType
        let isMutable: Bool
        let isPublic: Bool
        let isIsolated: Bool
    }

    private struct ReflectVariantInfo: Equatable {
        let name: String
        let fields: [(name: String, typeName: String, type: LilaType)]

        static func == (lhs: ReflectVariantInfo, rhs: ReflectVariantInfo) -> Bool {
            lhs.name == rhs.name &&
            lhs.fields.count == rhs.fields.count &&
            zip(lhs.fields, rhs.fields).allSatisfy { $0.0.name == $0.1.name && $0.0.typeName == $0.1.typeName && $0.0.type == $0.1.type }
        }
    }

    private struct ReflectParamInfo: Equatable {
        let name: String
        let typeName: String
        let paramType: LilaType
        let access: String
        let isMutable: Bool
        let isTransferred: Bool
    }

    private struct ComptimeFuncRef {
        let canonicalName: String
        let params: [LilaParam]
        let returnType: LilaType
        let body: [LilaStmt]
        let closureEnv: ComptimeEnv?
        let sig: CheckedFunctionSig?
    }

    private enum ComptimeValue {
        case runtime(LilaValue)
        case function(ComptimeFuncRef)
        case buffer(elements: [ComptimeValue?], capacity: Int)
        case comptimeObject(type: String, fields: [String: ComptimeValue])
        case fieldInfo(ReflectFieldInfo)
        case variantInfo(ReflectVariantInfo)
        case paramInfo(ReflectParamInfo)
        case typeInfo(LilaType)
        case invocationInfo(InvocationDescriptor)

        var runtimeValue: LilaValue? {
            if case .runtime(let v) = self { return v }
            return nil
        }

        var typeName: String {
            switch self {
            case .runtime(let v): return v.typeName
            case .function(let fn): return "(\(fn.params.map { $0.type.descriptionName }.joined(separator: ", "))) -> \(fn.returnType.descriptionName)"
            case .buffer: return "__Buffer"
            case .comptimeObject(let t, _): return t
            case .fieldInfo: return "ReflectFieldInfo"
            case .variantInfo: return "ReflectVariantInfo"
            case .paramInfo: return "ReflectParamInfo"
            case .typeInfo: return "ReflectType"
            case .invocationInfo(let desc): return "Invocation<\(desc.returnType.descriptionName)>"
            }
        }
    }

    private static func toRuntimeValue(_ value: ComptimeValue) -> LilaValue? {
        switch value {
        case .runtime(let v):
            return v
        case .buffer(let elems, let cap):
            var rtElems: [LilaValue?] = []
            rtElems.reserveCapacity(elems.count)
            for elem in elems {
                if let e = elem {
                    guard let rt = toRuntimeValue(e) else { return nil }
                    rtElems.append(rt)
                } else {
                    rtElems.append(nil)
                }
            }
            return .buffer(elements: rtElems, capacity: cap)
        case .comptimeObject(let typeName, let fields):
            var rtFields: [String: LilaValue] = [:]
            for (k, v) in fields {
                guard let rt = toRuntimeValue(v) else { return nil }
                rtFields[k] = rt
            }
            return .objectInstance(type: typeName, fields: rtFields)
        default:
            return nil
        }
    }

    private static func normalizeBuffer(elements: [ComptimeValue?], capacity: Int) -> ComptimeValue {
        let candidate = ComptimeValue.buffer(elements: elements, capacity: capacity)
        if let rt = toRuntimeValue(candidate) {
            return .runtime(rt)
        }
        return candidate
    }

    private static func normalizeObject(type: String, fields: [String: ComptimeValue]) -> ComptimeValue {
        let candidate = ComptimeValue.comptimeObject(type: type, fields: fields)
        if let rt = toRuntimeValue(candidate) {
            return .runtime(rt)
        }
        return candidate
    }

    private struct ComptimeBinding {
        var value: ComptimeValue
        let type: LilaType
        let isMutable: Bool
    }

    private final class ComptimeSelfContext {
        let objectDef: ComptimeObjectDef
        var fields: [String: ComptimeValue]
        var mode: LilaSelfMode

        init(objectDef: ComptimeObjectDef, fields: [String: ComptimeValue], mode: LilaSelfMode) {
            self.objectDef = objectDef
            self.fields = fields
            self.mode = mode
        }

        var asComptimeValue: ComptimeValue {
            normalizeObject(type: objectDef.name, fields: fields)
        }
    }

    private struct ComptimeObjectDef {
        let name: String
        let isSynchronized: Bool
        let fields: [LilaObjectField]
        let fieldsByName: [String: LilaObjectField]
        let initializer: LilaObjectInit?
        let methods: [String: LilaObjectMethod]

        init(
            name: String,
            isSynchronized: Bool = false,
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            methods: [LilaObjectMethod]
        ) {
            self.name = name
            self.isSynchronized = isSynchronized
            self.fields = fields
            self.fieldsByName = Dictionary(fields.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            self.initializer = initializer
            var methodMap: [String: LilaObjectMethod] = [:]
            for m in methods { methodMap[m.name] = m }
            self.methods = methodMap
        }
    }

    private final class ComptimeEnv {
        var bindings: [String: ComptimeBinding] = [:]
        var functions: [String: ComptimeFuncRef] = [:]
        var structs: [String: [LilaStructField]] = [:]
        var unions: [String: [LilaUnionVariant]] = [:]
        var objects: [String: ComptimeObjectDef] = [:]
        let parent: ComptimeEnv?
        let selfContext: ComptimeSelfContext?

        init(parent: ComptimeEnv? = nil, selfContext: ComptimeSelfContext? = nil) {
            self.parent = parent
            self.selfContext = selfContext
        }

        func define(name: String, value: ComptimeValue, type: LilaType, isMutable: Bool) {
            bindings[name] = ComptimeBinding(value: value, type: type, isMutable: isMutable)
        }

        func lookup(_ name: String) -> ComptimeBinding? {
            if let b = bindings[name] { return b }
            return parent?.lookup(name)
        }

        func assign(name: String, value: ComptimeValue) throws {
            if var b = bindings[name] {
                guard b.isMutable else {
                    throw LilaCompileError.cannotAssignToImmutableVariable(name)
                }
                b.value = value
                bindings[name] = b
                return
            }
            guard let parent else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try parent.assign(name: name, value: value)
        }

        func assignMember(variable: String, member: String, value: ComptimeValue) throws {
            if let b = bindings[variable] {
                switch b.value {
                case .runtime(.structInstance(let tName, var fields)):
                    guard let rVal = toRuntimeValue(value) else {
                        throw LilaCompileError.comptimeUnsupportedOperation("cannot store compile-time descriptor into struct field")
                    }
                    fields[member] = rVal
                    bindings[variable] = ComptimeBinding(
                        value: .runtime(.structInstance(type: tName, fields: fields)),
                        type: b.type,
                        isMutable: b.isMutable
                    )
                case .runtime(.objectInstance(let tName, let fields)):
                    var nextFields = fields.mapValues { ComptimeValue.runtime($0) }
                    nextFields[member] = value
                    bindings[variable] = ComptimeBinding(
                        value: normalizeObject(type: tName, fields: nextFields),
                        type: b.type,
                        isMutable: b.isMutable
                    )
                case .comptimeObject(let tName, var fields):
                    fields[member] = value
                    bindings[variable] = ComptimeBinding(
                        value: normalizeObject(type: tName, fields: fields),
                        type: b.type,
                        isMutable: b.isMutable
                    )
                default:
                    throw LilaCompileError.comptimeError("cannot assign member '\(member)' on '\(variable)'")
                }
                return
            }
            guard let parent else {
                throw LilaCompileError.undefinedVariable(variable)
            }
            try parent.assignMember(variable: variable, member: member, value: value)
        }

        func lookupFunction(_ name: String) -> ComptimeFuncRef? {
            if let f = functions[name] { return f }
            return parent?.lookupFunction(name)
        }

        func lookupStruct(_ name: String) -> [LilaStructField]? {
            if let s = structs[name] { return s }
            return parent?.lookupStruct(name)
        }

        func lookupUnion(_ name: String) -> [LilaUnionVariant]? {
            if let u = unions[name] { return u }
            return parent?.lookupUnion(name)
        }

        func lookupObject(_ name: String) -> ComptimeObjectDef? {
            if let o = objects[name] { return o }
            return parent?.lookupObject(name)
        }

        func lookupSelfContext() -> ComptimeSelfContext? {
            selfContext ?? parent?.lookupSelfContext()
        }
    }

    private enum StmtOutcome {
        case next
        case returnValue(ComptimeValue)
        case breakLoop
        case continueLoop
    }

    private final class EvaluatorState {
        let typeEnv: LilaTypeEnv
        let rootEnv: ComptimeEnv
        var mutableGlobalNames: Set<String> = []
        var immutableGlobalInitializers: [String: (type: LilaType?, expr: LilaExpr)] = [:]
        var evaluatedGlobals: Set<String> = []
        var evaluatingGlobals: Set<String> = []
        var remainingSteps: Int = maxSteps
        var callDepth: Int = 0
        var currentCallerEffects: LilaEffectSet = .none

        init(typeEnv: LilaTypeEnv) {
            self.typeEnv = typeEnv
            self.rootEnv = ComptimeEnv()
        }

        func tick() throws {
            remainingSteps -= 1
            if remainingSteps <= 0 {
                throw LilaCompileError.comptimeLimitExceeded(
                    "exceeded \(maxSteps) execution steps"
                )
            }
        }
    }

    // MARK: - Public Entry Point

    /// Evaluates all `comptime { ... }` blocks and `comptime <expr>` nodes in `statements`,
    /// returning lowered runtime statements with compile-time constructs resolved and removed.
    static func evaluatePass(
        statements: [LilaStmt],
        typeEnv: LilaTypeEnv
    ) throws -> [LilaStmt] {
        let state = EvaluatorState(typeEnv: typeEnv)

        // Register all checked comptime functions & lowered declarations so forward calls resolve.
        for (canonical, sig) in typeEnv.comptimeFunctions {
            if let body = sig.comptimeBody {
                state.rootEnv.functions[canonical] = ComptimeFuncRef(
                    canonicalName: canonical,
                    params: sig.params,
                    returnType: sig.returnType,
                    body: body,
                    closureEnv: nil,
                    sig: sig
                )
            }
        }

        indexDeclarations(in: Array(typeEnv.cachedMonoDecls.values), into: state)
        indexDeclarations(in: typeEnv.cachedComptimeDecls, into: state)
        indexDeclarations(in: statements, into: state)

        // Lower all top-level statements (including `let`/`var` globals, functions, objects, REPL stmts).
        // Execution of `comptime` blocks happens right where they appear, and every `.comptimeExpr`
        // inside any statement is folded to a constant expression.
        return try lowerStatements(statements, in: state.rootEnv, state: state, executeComptimeBlocks: true)
    }

    private static func indexDeclarations(in stmts: [LilaStmt], into state: EvaluatorState) {
        for stmt in stmts {
            switch stmt {
            case .structDecl(_, let name, _, _, let fields, _):
                state.rootEnv.structs[name] = fields
            case .unionDecl(_, let name, _, _, let variants):
                state.rootEnv.unions[name] = variants
            case .objectDecl(_, _, let isSync, let name, _, _, _, let fields, let initializer, _, let methods, _):
                state.rootEnv.objects[name] = ComptimeObjectDef(
                    name: name,
                    isSynchronized: isSync,
                    fields: fields,
                    initializer: initializer,
                    methods: methods
                )
            case .funcDecl(_, _, _, let name, _, let params, let returnType, let body, _):
                let sig = state.typeEnv.lookupFunctionByCanonical(name)
                state.rootEnv.functions[name] = ComptimeFuncRef(
                    canonicalName: name,
                    params: params,
                    returnType: returnType,
                    body: body,
                    closureEnv: nil,
                    sig: sig
                )
            case .letDecl(_, let name, let type, let valueExpr):
                state.immutableGlobalInitializers[name] = (type, valueExpr)
            case .varDecl(let name, _, _):
                state.mutableGlobalNames.insert(name)
            default:
                break
            }
        }
    }

    // MARK: - AST Lowering (Folding `comptimeExpr` and Executing `comptimeBlock`)

    private static func lowerStatements(
        _ stmts: [LilaStmt],
        in env: ComptimeEnv,
        state: EvaluatorState,
        executeComptimeBlocks: Bool = true
    ) throws -> [LilaStmt] {
        var out: [LilaStmt] = []
        for stmt in stmts {
            if let lowered = try lowerStatement(stmt, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks) {
                out.append(lowered)
            }
        }
        return out
    }

    private static func lowerStatement(
        _ stmt: LilaStmt,
        in env: ComptimeEnv,
        state: EvaluatorState,
        executeComptimeBlocks: Bool
    ) throws -> LilaStmt? {
        switch stmt {
        case .comptimeBlock(let body):
            if executeComptimeBlocks {
                let blockEnv = ComptimeEnv(parent: env)
                switch try executeStatements(body, in: blockEnv, state: state) {
                case .next:
                    break
                case .returnValue:
                    throw LilaCompileError.comptimeUnsupportedOperation("cannot return from top-level 'comptime' block")
                case .breakLoop, .continueLoop:
                    throw LilaCompileError.invalidControlFlow("break/continue outside of loop")
                }
            }
            return nil

        case .letDecl(let vis, let name, let type, let value):
            let loweredVal = try lowerExpr(value, in: env, state: state)
            if state.immutableGlobalInitializers[name] != nil {
                state.immutableGlobalInitializers[name] = (type, loweredVal)
            }
            return .letDecl(visibility: vis, name: name, type: type, value: loweredVal)

        case .varDecl(let name, let type, let value):
            return .varDecl(name: name, type: type, value: try lowerExpr(value, in: env, state: state))

        case .assignment(let name, let value):
            return .assignment(name: name, value: try lowerExpr(value, in: env, state: state))

        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: try lowerExpr(target, in: env, state: state),
                member: member,
                value: try lowerExpr(value, in: env, state: state)
            )

        case .builtInCall(let name, let arg):
            return .builtInCall(name: name, arg: try lowerExpr(arg, in: env, state: state))

        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: try lowerExpr(cond, in: env, state: state),
                thenBranch: try lowerStatements(thenBranch, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks),
                elseBranch: try elseBranch.map {
                    try lowerStatements($0, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                }
            )

        case .whileLoop(let cond, let body):
            return .whileLoop(
                cond: try lowerExpr(cond, in: env, state: state),
                body: try lowerStatements(body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
            )

        case .forLoop(let varName, let start, let end, let body):
            return .forLoop(
                varName: varName,
                start: try lowerExpr(start, in: env, state: state),
                end: try lowerExpr(end, in: env, state: state),
                body: try lowerStatements(body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
            )

        case .returnStmt(let expr):
            return .returnStmt(try expr.map { try lowerExpr($0, in: env, state: state) })

        case .matchStmt(let subject, let arms):
            let loweredSub = try lowerExpr(subject, in: env, state: state)
            let loweredArms = try arms.map { arm in
                LilaMatchArm(
                    pattern: arm.pattern,
                    body: try lowerStatements(arm.body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                )
            }
            return .matchStmt(subject: loweredSub, arms: loweredArms)

        case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
            if isCt { return nil }
            let savedCallerEffects = state.currentCallerEffects
            state.currentCallerEffects = state.typeEnv.specializedCallerEffects[name]
                ?? ann.effectiveEffects(default: name == "main" ? .all : .none)
            defer { state.currentCallerEffects = savedCallerEffects }
            let bodyEnv: ComptimeEnv
            if let specParams = state.typeEnv.specializedInvocationParams[name], !specParams.isEmpty {
                let child = ComptimeEnv(parent: env)
                for (pName, desc) in specParams {
                    child.define(
                        name: pName,
                        value: .invocationInfo(desc),
                        type: .pointer(.single(isMutable: false), .invocation(returnType: desc.returnType, effects: desc.effectiveEffects, isPure: desc.isPure)),
                        isMutable: false
                    )
                }
                bodyEnv = child
            } else {
                bodyEnv = env
            }
            let loweredBody = try lowerStatements(body, in: bodyEnv, state: state, executeComptimeBlocks: executeComptimeBlocks)
            let loweredWhere = try lowerStatements(whereDecls, in: bodyEnv, state: state, executeComptimeBlocks: executeComptimeBlocks)
            return .funcDecl(visibility: vis, annotations: ann, isComptime: false, name: name, typeParams: tp, params: params, returnType: ret, body: loweredBody, whereDecls: loweredWhere)

        case .objectDecl(let vis, let ann, let isSync, let name, let tp, let conf, let assoc, let fields, let initDef, let deinitDecl, let methods, let ops):
            let hasComptimeOnlyMember = fields.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) }) ||
                methods.contains(where: {
                    LilaTypeChecker.containsComptimeOnlyType($0.returnType) ||
                    $0.params.contains(where: { LilaTypeChecker.containsComptimeOnlyType($0.type) })
                })
            if hasComptimeOnlyMember {
                return nil
            }
            let objDefault = ann.effectiveEffects(default: .none)
            let savedCallerEffects = state.currentCallerEffects
            defer { state.currentCallerEffects = savedCallerEffects }
            let loweredFields = try fields.map { f in
                state.currentCallerEffects = .none
                return LilaObjectField(
                    visibility: f.visibility,
                    isMutable: f.isMutable,
                    name: f.name,
                    type: f.type,
                    defaultValue: try f.defaultValue.map { try lowerExpr($0, in: env, state: state) }
                )
            }
            let loweredInit = try initDef.map { id in
                state.currentCallerEffects = id.annotations.effectiveEffects(default: objDefault)
                return LilaObjectInit(
                    annotations: id.annotations,
                    visibility: id.visibility,
                    params: id.params,
                    body: try lowerStatements(id.body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                )
            }
            let loweredDeinit = try deinitDecl.map { dd in
                state.currentCallerEffects = dd.annotations.effectiveEffects(default: objDefault)
                return LilaObjectDeinit(
                    annotations: dd.annotations,
                    body: try lowerStatements(dd.body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                )
            }
            let loweredMethods = try methods.map { m in
                state.currentCallerEffects = m.annotations.effectiveEffects(default: objDefault)
                return LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: m.params,
                    returnType: m.returnType,
                    body: try lowerStatements(m.body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                )
            }
            let loweredOps = try ops.map { op in
                state.currentCallerEffects = op.annotations.effectiveEffects(default: objDefault)
                return LilaOperatorDecl(
                    annotations: op.annotations,
                    visibility: op.visibility,
                    op: op.op,
                    params: op.params,
                    returnType: op.returnType,
                    body: try lowerStatements(op.body, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
                )
            }
            return .objectDecl(
                visibility: vis,
                annotations: ann,
                isSynchronized: isSync,
                name: name,
                typeParams: tp,
                conformances: conf,
                associatedTypes: assoc,
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods,
                operators: loweredOps
            )

        case .structDecl(let vis, let name, let tp, let conf, let fields, let deinitBody):
            let loweredDeinit = try deinitBody.map {
                try lowerStatements($0, in: env, state: state, executeComptimeBlocks: executeComptimeBlocks)
            }
            return .structDecl(visibility: vis, name: name, typeParams: tp, conformances: conf, fields: fields, deinitBody: loweredDeinit)

        case .expr(let expr):
            if case .comptimeExpr(let inner) = expr {
                let evalEnv = ComptimeEnv(parent: env)
                let val = try evaluate(expr: inner, in: evalEnv, state: state)
                if case .runtime(.void) = val {
                    return nil
                }
                return .expr(try comptimeValueToExpr(val, state: state))
            }
            return .expr(try lowerExpr(expr, in: env, state: state))

        case .breakStmt, .continueStmt, .unionDecl,
             .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
             .moduleHeader, .moduleDecl, .openDecl, .subscriptAssignment, .forEachLoop,
             .strictnessDirective, .documented, .closureDecl, .stmtWithWhere:
            return stmt
        }
    }

    private static func lowerExpr(
        _ expr: LilaExpr,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> LilaExpr {
        switch expr {
        case .comptimeExpr(let inner):
            let evalEnv = ComptimeEnv(parent: env)
            let val = try evaluate(expr: inner, in: evalEnv, state: state)
            return try comptimeValueToExpr(val, state: state)

        case .numericConvert(let target, let inner):
            return .numericConvert(target: target, expr: try lowerExpr(inner, in: env, state: state))

        case .unary(let op, let inner):
            return .unary(op: op, expr: try lowerExpr(inner, in: env, state: state))

        case .binary(let op, let lhs, let rhs):
            return .binary(
                op: op,
                lhs: try lowerExpr(lhs, in: env, state: state),
                rhs: try lowerExpr(rhs, in: env, state: state)
            )

        case .call(let name, let args):
            return .call(
                name: name,
                args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .genericCall(let name, let ta, let args):
            return .genericCall(
                name: name,
                typeArgs: ta,
                args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .callValue(let callee, let args):
            return .callValue(
                callee: try lowerExpr(callee, in: env, state: state),
                args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .memberAccess(let target, let member):
            return .memberAccess(target: try lowerExpr(target, in: env, state: state), member: member)

        case .methodCall(let target, let method, let args):
            return .methodCall(
                target: try lowerExpr(target, in: env, state: state),
                method: method,
                args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .qualifiedVariant(let tn, let ta, let v, let args):
            return .qualifiedVariant(
                typeName: tn,
                typeArgs: ta,
                variant: v,
                args: try args?.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .constructUnion(let tn, let v, let args):
            return .constructUnion(
                typeName: tn,
                variant: v,
                args: try args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .arrayLiteral(let elems):
            return .arrayLiteral(try elems.map { try lowerExpr($0, in: env, state: state) })

        case .unopenedArrayLiteral(let elems):
            return .unopenedArrayLiteral(try elems.map { try lowerExpr($0, in: env, state: state) })

        case .subscriptAccess(let target, let index):
            return .subscriptAccess(
                target: try lowerExpr(target, in: env, state: state),
                index: try lowerExpr(index, in: env, state: state)
            )

        case .intrinsicCall(let name, let ta, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: ta,
                args: try args.map { try lowerExpr($0, in: env, state: state) }
            )

        case .constructBuffer(let elems, let cap):
            return .constructBuffer(
                elements: try elems.map { try lowerExpr($0, in: env, state: state) },
                capacity: cap
            )

        case .constructObjectDirect(let tn, let fields):
            return .constructObjectDirect(
                typeName: tn,
                fields: try fields.map { LilaFieldInit(name: $0.name, expr: try lowerExpr($0.expr, in: env, state: state)) }
            )

        case .compileError(let msgExpr):
            return .compileError(try lowerExpr(msgExpr, in: env, state: state))

        case .reflectCall(let method, let targetType, let args):
            return .reflectCall(
                method: method,
                targetType: targetType,
                args: try args.map { try lowerExpr($0, in: env, state: state) }
            )

        case .takes(let inner):
            return .takes(try lowerExpr(inner, in: env, state: state))

        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: try lowerExpr(value, in: env, state: state))

        case .convertPointer(let kind, let value):
            return .convertPointer(kind: kind, expr: try lowerExpr(value, in: env, state: state))

        case .invocation(let inner):
            return .invocation(try lowerExpr(inner, in: env, state: state))

        case .createInvocation(let fnName, let args, let movedVars):
            return .createInvocation(
                functionName: fnName,
                args: try args.map { try lowerExpr($0, in: env, state: state) },
                movedVars: movedVars
            )

        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(try lowerExpr(inner, in: env, state: state), targetResultType: targetResultType)

        case .loweredClosure(let name, let ann, let captures, let params, let ret, let body):
            let loweredCaps = try captures.map {
                LilaLoweredCapture(
                    name: $0.name,
                    type: $0.type,
                    initExpr: try lowerExpr($0.initExpr, in: env, state: state),
                    isOwnedMove: $0.isOwnedMove
                )
            }
            let loweredBody = try lowerStatements(body, in: env, state: state, executeComptimeBlocks: false)
            return .loweredClosure(
                name: name,
                annotations: ann,
                captures: loweredCaps,
                params: params,
                returnType: ret,
                body: loweredBody
            )

        default:
            return expr
        }
    }

    private static func comptimeValueToExpr(
        _ value: ComptimeValue,
        state: EvaluatorState
    ) throws -> LilaExpr {
        switch value {
        case .function(let fn):
            if fn.sig?.isComptime == true || fn.closureEnv != nil {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "compile-time function '\(fn.canonicalName)' cannot escape to runtime"
                )
            }
            return .functionRef(fn.canonicalName)

        case .fieldInfo, .variantInfo, .paramInfo, .typeInfo, .invocationInfo, .buffer, .comptimeObject:
            throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                "compile-time reflection descriptor '\(value.typeName)' cannot escape 'comptime' expression"
            )

        case .runtime(let runtimeVal):
            return try runtimeValueToExpr(runtimeVal, state: state)
        }
    }

    private static func runtimeValueToExpr(_ value: LilaValue, state: EvaluatorState) throws -> LilaExpr {
        switch value {
        case .int8(let v): return .int8(v)
        case .int16(let v): return .int16(v)
        case .int32(let v): return .int32(v)
        case .int64(let v): return .int64(v)
        case .uint8(let v): return .uint8(v)
        case .uint16(let v): return .uint16(v)
        case .uint32(let v): return .uint32(v)
        case .uint64(let v): return .uint64(v)
        case .float32(let v): return .float32(v)
        case .float64(let v): return .float64(v)
        case .string(let s): return .string(s)
        case .boolean(let b): return .boolean(b)
        case .void:
            throw LilaCompileError.comptimeUnsupportedOperation("compile-time expression cannot produce a 'Void' value")
        case .function(let fn):
            return .functionRef(fn.name)
        case .structInstance(let typeName, let fields):
            guard let fieldDefs = state.rootEnv.lookupStruct(typeName) else {
                throw LilaCompileError.comptimeError("unknown struct '\(typeName)' when lowering comptime value")
            }
            let args = try fieldDefs.map { f -> LilaCallArg in
                guard let fVal = fields[f.name] else {
                    throw LilaCompileError.comptimeError("missing field '\(f.name)' in struct '\(typeName)'")
                }
                return LilaCallArg(label: f.name, expr: try runtimeValueToExpr(fVal, state: state))
            }
            return .call(name: typeName, args: args)

        case .objectInstance(let typeName, let fields):
            guard let objDef = state.rootEnv.lookupObject(typeName) else {
                throw LilaCompileError.comptimeError("unknown object '\(typeName)' when lowering comptime value")
            }
            if objDef.initializer == nil {
                let args = try objDef.fields.map { f -> LilaCallArg in
                    guard let fVal = fields[f.name] else {
                        throw LilaCompileError.comptimeError("missing field '\(f.name)' in object '\(typeName)'")
                    }
                    return LilaCallArg(label: f.name, expr: try runtimeValueToExpr(fVal, state: state))
                }
                return .call(name: typeName, args: args)
            }
            let fieldInits = try objDef.fields.map { f -> LilaFieldInit in
                guard let fVal = fields[f.name] else {
                    throw LilaCompileError.comptimeError("missing field '\(f.name)' in object '\(typeName)'")
                }
                return LilaFieldInit(name: f.name, expr: try runtimeValueToExpr(fVal, state: state))
            }
            return .constructObjectDirect(typeName: typeName, fields: fieldInits)

        case .buffer(let elements, let capacity):
            var elemExprs: [LilaExpr] = []
            var sawNil = false
            for elem in elements {
                if let e = elem {
                    if sawNil {
                        throw LilaCompileError.comptimeError("cannot lower sparse buffer to runtime")
                    }
                    elemExprs.append(try runtimeValueToExpr(e, state: state))
                } else {
                    sawNil = true
                }
            }
            return .constructBuffer(elements: elemExprs, capacity: capacity)

        case .unionInstance(let typeName, let variant, _, let fieldValues):
            let args = try fieldValues.map { fVal -> LilaCallArg in
                LilaCallArg(label: nil, expr: try runtimeValueToExpr(fVal, state: state))
            }
            return .constructUnion(typeName: typeName, variant: variant, args: args)

        case .pointer, .invocation, .threadHandle, .synchronizedObject:
            throw LilaCompileError.comptimeUnsupportedOperation("pointer, handle, or synchronized object value cannot escape compile time")
        }
    }

    // MARK: - Statement & Expression Interpreter

    private static func executeStatements(
        _ statements: [LilaStmt],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> StmtOutcome {
        for stmt in statements {
            let outcome = try executeStatement(stmt, in: env, state: state)
            switch outcome {
            case .next:
                continue
            case .returnValue, .breakLoop, .continueLoop:
                return outcome
            }
        }
        return .next
    }

    private enum ComptimeTryPropagate: Error {
        case propagate(LilaValue)
    }

    private static func executeStatement(
        _ statement: LilaStmt,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> StmtOutcome {
        do {
            return try executeStatementInner(statement, in: env, state: state)
        } catch ComptimeTryPropagate.propagate(let errVal) {
            return .returnValue(.runtime(errVal))
        }
    }

    private static func executeStatementInner(
        _ statement: LilaStmt,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> StmtOutcome {
        try state.tick()

        switch statement {
        case .letDecl(_, let name, let type, let valueExpr):
            let val = try evaluate(expr: valueExpr, in: env, state: state)
            env.define(name: name, value: val, type: type ?? .custom(val.typeName), isMutable: false)
            return .next

        case .varDecl(let name, let type, let valueExpr):
            let val = try evaluate(expr: valueExpr, in: env, state: state)
            env.define(name: name, value: val, type: type ?? .custom(val.typeName), isMutable: true)
            return .next

        case .assignment(let name, let valueExpr):
            let val = try evaluate(expr: valueExpr, in: env, state: state)
            if state.mutableGlobalNames.contains(name) && env.lookup(name) == nil {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "cannot modify mutable global variable '\(name)' at compile time"
                )
            }
            try env.assign(name: name, value: val)
            return .next

        case .memberAssignment(let target, let member, let valueExpr):
            let val = try evaluate(expr: valueExpr, in: env, state: state)
            try assignMemberTarget(target: target, member: member, value: val, in: env, state: state)
            return .next

        case .moduleHeader, .moduleDecl, .openDecl, .subscriptAssignment, .forEachLoop,
             .strictnessDirective, .documented:
            throw LilaCompileError.comptimeUnsupportedOperation("unlowered statement at compile time")

        case .builtInCall(let name, _):
            throw LilaCompileError.comptimeUnsupportedOperation("'\(name)' cannot execute at compile time")

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let condVal = try evaluate(expr: condExpr, in: env, state: state)
            guard case .runtime(.boolean(let met)) = condVal else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: condVal.typeName)
            }
            if met {
                let childEnv = ComptimeEnv(parent: env)
                return try executeStatements(thenBranch, in: childEnv, state: state)
            } else if let elseBranch {
                let childEnv = ComptimeEnv(parent: env)
                return try executeStatements(elseBranch, in: childEnv, state: state)
            }
            return .next

        case .whileLoop(let condExpr, let body):
            while true {
                try state.tick()
                let condVal = try evaluate(expr: condExpr, in: env, state: state)
                guard case .runtime(.boolean(let met)) = condVal else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: condVal.typeName)
                }
                if !met { break }
                let loopEnv = ComptimeEnv(parent: env)
                switch try executeStatements(body, in: loopEnv, state: state) {
                case .next, .continueLoop: continue
                case .breakLoop: return .next
                case .returnValue(let v): return .returnValue(v)
                }
            }
            return .next

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            let startVal = try evaluate(expr: startExpr, in: env, state: state).runtimeValue
            let endVal = try evaluate(expr: endExpr, in: env, state: state).runtimeValue
            guard let startVal, let endVal else {
                throw LilaCompileError.comptimeError("invalid loop bounds at compile time")
            }
            switch (startVal, endVal) {
            case (.int8(let s), .int8(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .int8, wrap: { .int8($0) }, body: body, in: env, state: state)
            case (.int16(let s), .int16(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .int16, wrap: { .int16($0) }, body: body, in: env, state: state)
            case (.int32(let s), .int32(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .int32, wrap: { .int32($0) }, body: body, in: env, state: state)
            case (.int64(let s), .int64(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .int64, wrap: { .int64($0) }, body: body, in: env, state: state)
            case (.uint8(let s), .uint8(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .uint8, wrap: { .uint8($0) }, body: body, in: env, state: state)
            case (.uint16(let s), .uint16(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .uint16, wrap: { .uint16($0) }, body: body, in: env, state: state)
            case (.uint32(let s), .uint32(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .uint32, wrap: { .uint32($0) }, body: body, in: env, state: state)
            case (.uint64(let s), .uint64(let e)):
                return try executeForLoop(varName: varName, start: s, end: e, type: .uint64, wrap: { .uint64($0) }, body: body, in: env, state: state)
            default:
                throw LilaCompileError.typeMismatch(expected: startVal.typeName, actual: endVal.typeName)
            }

        case .breakStmt:
            return .breakLoop

        case .continueStmt:
            return .continueLoop

        case .returnStmt(let expr):
            if let expr {
                return .returnValue(try evaluate(expr: expr, in: env, state: state))
            }
            return .returnValue(.runtime(.void))

        case .funcDecl(_, _, _, let name, _, let params, let returnType, let body, _):
            let sig = state.typeEnv.lookupFunctionByCanonical(name)
            env.functions[name] = ComptimeFuncRef(
                canonicalName: name,
                params: params,
                returnType: returnType,
                body: body,
                closureEnv: env,
                sig: sig
            )
            return .next

        case .structDecl(_, let name, _, _, let fields, _):
            env.structs[name] = fields
            return .next

        case .unionDecl(_, let name, _, _, let variants):
            env.unions[name] = variants
            return .next

        case .objectDecl(_, _, let isSync, let name, _, _, _, let fields, let initializer, _, let methods, _):
            env.objects[name] = ComptimeObjectDef(name: name, isSynchronized: isSync, fields: fields, initializer: initializer, methods: methods)
            return .next

        case .matchStmt(let subjectExpr, let arms):
            let subVal = try evaluate(expr: subjectExpr, in: env, state: state)
            guard let runtimeSub = subVal.runtimeValue else {
                throw LilaCompileError.comptimeError("cannot match on non-runtime value")
            }
            for arm in arms {
                if let bindings = matchPattern(arm.pattern, value: runtimeSub) {
                    let armEnv = ComptimeEnv(parent: env)
                    for (bName, bVal) in bindings {
                        armEnv.define(name: bName, value: .runtime(bVal), type: bVal.lilaType, isMutable: false)
                    }
                    return try executeStatements(arm.body, in: armEnv, state: state)
                }
            }
            throw LilaCompileError.comptimeError("non-exhaustive match at compile time")

        case .comptimeBlock(let body):
            let childEnv = ComptimeEnv(parent: env)
            return try executeStatements(body, in: childEnv, state: state)

        case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
             .closureDecl, .stmtWithWhere:
            return .next

        case .expr(let expr):
            _ = try evaluate(expr: expr, in: env, state: state)
            return .next
        }
    }

    private static func executeForLoop<T: BinaryInteger & Comparable>(
        varName: String,
        start: T,
        end: T,
        type: LilaType,
        wrap: (T) -> LilaValue,
        body: [LilaStmt],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> StmtOutcome {
        guard start <= end else { return .next }
        var current = start
        while true {
            try state.tick()
            let loopEnv = ComptimeEnv(parent: env)
            loopEnv.define(name: varName, value: .runtime(wrap(current)), type: type, isMutable: false)
            switch try executeStatements(body, in: loopEnv, state: state) {
            case .next, .continueLoop:
                break
            case .breakLoop:
                return .next
            case .returnValue(let val):
                return .returnValue(val)
            }
            if current == end { break }
            current += 1
        }
        return .next
    }

    private static func evaluate(
        expr: LilaExpr,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        try state.tick()

        switch expr {
        case .intLiteral(let raw):
            guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "Int64")
            }
            return .runtime(.int64(v))
        case .floatLiteral(let raw):
            guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                throw LilaCompileError.invalidFloatLiteral(raw)
            }
            return .runtime(.float64(d))
        case .int8(let v): return .runtime(.int8(v))
        case .int16(let v): return .runtime(.int16(v))
        case .int32(let v): return .runtime(.int32(v))
        case .int64(let v): return .runtime(.int64(v))
        case .uint8(let v): return .runtime(.uint8(v))
        case .uint16(let v): return .runtime(.uint16(v))
        case .uint32(let v): return .runtime(.uint32(v))
        case .uint64(let v): return .runtime(.uint64(v))
        case .float32(let v): return .runtime(.float32(v))
        case .float64(let v): return .runtime(.float64(v))
        case .string(let s): return .runtime(.string(s))
        case .boolean(let b): return .runtime(.boolean(b))

        case .comptimeExpr(let inner):
            return try evaluate(expr: inner, in: env, state: state)

        case .compileError(let msgExpr):
            let val = try evaluate(expr: msgExpr, in: env, state: state)
            guard case .runtime(.string(let msg)) = val else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: val.typeName)
            }
            throw LilaCompileError.comptimeError(msg)

        case .reflectCall(let method, let targetType, let args):
            return try evaluateReflectCall(method: method, targetType: targetType, args: args, in: env, state: state)

        case .numericConvert(let target, let inner):
            guard let val = try evaluate(expr: inner, in: env, state: state).runtimeValue else {
                throw LilaCompileError.comptimeError("invalid numeric conversion target")
            }
            return .runtime(try convertNumeric(val, to: target))

        case .variable(let name):
            if let b = env.lookup(name) {
                return b.value
            }
            if state.mutableGlobalNames.contains(name) {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "cannot read mutable global variable '\(name)' at compile time"
                )
            }
            if let initSpec = state.immutableGlobalInitializers[name] {
                if state.evaluatingGlobals.contains(name) {
                    throw LilaCompileError.comptimeError("circular global initializer involving '\(name)' during compile-time evaluation")
                }
                state.evaluatingGlobals.insert(name)
                defer { state.evaluatingGlobals.remove(name) }
                let val = try evaluate(expr: initSpec.expr, in: state.rootEnv, state: state)
                state.rootEnv.define(name: name, value: val, type: initSpec.type ?? .custom(val.typeName), isMutable: false)
                state.evaluatedGlobals.insert(name)
                return val
            }
            if let fn = env.lookupFunction(name) {
                return .function(fn)
            }
            throw LilaCompileError.undefinedVariable(name)

        case .functionRef(let canonical):
            guard let fn = env.lookupFunction(canonical) else {
                throw LilaCompileError.undefinedFunction(canonical)
            }
            return .function(fn)

        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaCompileError.selfOutsideObject
            }
            return selfCtx.asComptimeValue

        case .unary(let op, let operandExpr):
            guard let val = try evaluate(expr: operandExpr, in: env, state: state).runtimeValue else {
                throw LilaCompileError.comptimeError("invalid unary operand")
            }
            switch op {
            case .not:
                guard case .boolean(let b) = val else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: val.typeName)
                }
                return .runtime(.boolean(!b))
            case .bitNot:
                switch val {
                case .int8(let n): return .runtime(.int8(~n))
                case .int16(let n): return .runtime(.int16(~n))
                case .int32(let n): return .runtime(.int32(~n))
                case .int64(let n): return .runtime(.int64(~n))
                case .uint8(let n): return .runtime(.uint8(~n))
                case .uint16(let n): return .runtime(.uint16(~n))
                case .uint32(let n): return .runtime(.uint32(~n))
                case .uint64(let n): return .runtime(.uint64(~n))
                default:
                    throw LilaCompileError.typeMismatch(expected: "integer", actual: val.typeName)
                }
            case .negate:
                switch val {
                case .int8(let n):
                    let (res, ov) = (0 as Int8).subtractingReportingOverflow(n)
                    if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
                    return .runtime(.int8(res))
                case .int16(let n):
                    let (res, ov) = (0 as Int16).subtractingReportingOverflow(n)
                    if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
                    return .runtime(.int16(res))
                case .int32(let n):
                    let (res, ov) = (0 as Int32).subtractingReportingOverflow(n)
                    if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
                    return .runtime(.int32(res))
                case .int64(let n):
                    let (res, ov) = (0 as Int64).subtractingReportingOverflow(n)
                    if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
                    return .runtime(.int64(res))
                case .float32(let f): return .runtime(.float32(-f))
                case .float64(let d): return .runtime(.float64(-d))
                default:
                    throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: val.typeName)
                }
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            if op == .logicalAnd {
                guard case .runtime(.boolean(let l)) = try evaluate(expr: lhsExpr, in: env, state: state) else {
                    throw LilaCompileError.comptimeError("expected Bool in logical 'and'")
                }
                if !l { return .runtime(.boolean(false)) }
                guard case .runtime(.boolean(let r)) = try evaluate(expr: rhsExpr, in: env, state: state) else {
                    throw LilaCompileError.comptimeError("expected Bool in logical 'and'")
                }
                return .runtime(.boolean(r))
            }
            if op == .logicalOr {
                guard case .runtime(.boolean(let l)) = try evaluate(expr: lhsExpr, in: env, state: state) else {
                    throw LilaCompileError.comptimeError("expected Bool in logical 'or'")
                }
                if l { return .runtime(.boolean(true)) }
                guard case .runtime(.boolean(let r)) = try evaluate(expr: rhsExpr, in: env, state: state) else {
                    throw LilaCompileError.comptimeError("expected Bool in logical 'or'")
                }
                return .runtime(.boolean(r))
            }
            if op == .equal || op == .notEqual {
                let lhsVal = try evaluate(expr: lhsExpr, in: env, state: state)
                let rhsVal = try evaluate(expr: rhsExpr, in: env, state: state)
                if case .typeInfo(let lt) = lhsVal, case .typeInfo(let rt) = rhsVal {
                    let eq = reflectTypesEqual(lt, rt)
                    return .runtime(.boolean(op == .equal ? eq : !eq))
                }
                guard let l = lhsVal.runtimeValue, let r = rhsVal.runtimeValue else {
                    throw LilaCompileError.comptimeError("binary operation on non-runtime value")
                }
                return .runtime(try evaluateBinary(op: op, lhs: l, rhs: r))
            }
            guard let l = try evaluate(expr: lhsExpr, in: env, state: state).runtimeValue,
                  let r = try evaluate(expr: rhsExpr, in: env, state: state).runtimeValue else {
                throw LilaCompileError.comptimeError("binary operation on non-runtime value")
            }
            return .runtime(try evaluateBinary(op: op, lhs: l, rhs: r))

        case .call(let name, let args):
            if name == "print" || name == "println" {
                throw LilaCompileError.comptimeUnsupportedOperation("'\(name)' cannot execute at compile time")
            }
            if let fields = env.lookupStruct(name) {
                var fieldsDict: [String: LilaValue] = [:]
                let hasLabels = args.contains { $0.label != nil }
                if hasLabels {
                    for arg in args {
                        guard let label = arg.label,
                              let val = try evaluate(expr: arg.expr, in: env, state: state).runtimeValue else {
                            throw LilaCompileError.comptimeError("invalid struct field value")
                        }
                        fieldsDict[label] = val
                    }
                } else {
                    for (i, field) in fields.enumerated() {
                        guard let val = try evaluate(expr: args[i].expr, in: env, state: state).runtimeValue else {
                            throw LilaCompileError.comptimeError("invalid struct field value")
                        }
                        fieldsDict[field.name] = val
                    }
                }
                return .runtime(.structInstance(type: name, fields: fieldsDict))
            }
            if let objDef = env.lookupObject(name) {
                return try instantiateObject(objDef, args: args, callerEnv: env, state: state)
            }
            if let fn = env.lookupFunction(name) {
                return try invokeFunction(fn, args: args, callerEnv: env, state: state)
            }
            throw LilaCompileError.undefinedFunction(name)

        case .callValue(let calleeExpr, let args):
            let callee = try evaluate(expr: calleeExpr, in: env, state: state)
            guard case .function(let fn) = callee else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: callee.typeName)
            }
            return try invokeFunction(fn, args: args, callerEnv: env, state: state)

        case .constructUnion(let typeName, let variantName, let args):
            guard let variants = env.lookupUnion(typeName),
                  let vDef = variants.first(where: { $0.name == variantName }) else {
                throw LilaCompileError.undefinedMember(type: typeName, member: variantName)
            }
            let vals = try args.map { arg -> LilaValue in
                guard let v = try evaluate(expr: arg.expr, in: env, state: state).runtimeValue else {
                    throw LilaCompileError.comptimeError("invalid union payload")
                }
                return v
            }
            return .runtime(.unionInstance(
                type: typeName,
                variant: variantName,
                fieldNames: vDef.fields.map(\.name),
                fieldValues: vals
            ))

        case .memberAccess(let targetExpr, let member):
            let targetVal = try evaluate(expr: targetExpr, in: env, state: state)
            switch targetVal {
            case .runtime(.structInstance(let typeName, let fields)),
                 .runtime(.objectInstance(let typeName, let fields)):
                guard let mVal = fields[member] else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                return .runtime(mVal)
            case .comptimeObject(let typeName, let fields):
                guard let mVal = fields[member] else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                return mVal
            default:
                throw LilaCompileError.comptimeError("invalid member access '\(member)' on '\(targetVal.typeName)'")
            }

        case .methodCall(let targetExpr, let methodName, let args):
            let targetVal = try evaluate(expr: targetExpr, in: env, state: state)
            switch targetVal {
            case .fieldInfo, .variantInfo, .paramInfo, .typeInfo:
                return try evaluateDescriptorMethod(targetVal, method: methodName, args: args, in: env, state: state)

            case .runtime(.objectInstance(let typeName, let fields)):
                return try evaluateObjectMethod(
                    targetExpr: targetExpr,
                    typeName: typeName,
                    fields: fields.mapValues { ComptimeValue.runtime($0) },
                    methodName: methodName,
                    args: args,
                    in: env,
                    state: state
                )

            case .comptimeObject(let typeName, let fields):
                return try evaluateObjectMethod(
                    targetExpr: targetExpr,
                    typeName: typeName,
                    fields: fields,
                    methodName: methodName,
                    args: args,
                    in: env,
                    state: state
                )

            default:
                throw LilaCompileError.undefinedMember(type: targetVal.typeName, member: methodName)
            }

        case .constructBuffer(let elemExprs, let capacity):
            let evaluated = try elemExprs.map { Optional(try evaluate(expr: $0, in: env, state: state)) }
            let finalCap = max(capacity, evaluated.count)
            let padded = evaluated + Array(repeating: nil, count: finalCap - evaluated.count)
            return normalizeBuffer(elements: padded, capacity: finalCap)

        case .constructObjectDirect(let typeName, let fieldInits):
            var dict: [String: ComptimeValue] = [:]
            for f in fieldInits {
                dict[f.name] = try evaluate(expr: f.expr, in: env, state: state)
            }
            return normalizeObject(type: typeName, fields: dict)

        case .intrinsicCall(let name, _, let args):
            return try evaluateIntrinsic(name: name, args: args, in: env, state: state)

        case .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess, .variantCandidates:
            throw LilaCompileError.comptimeUnsupportedOperation("unlowered expression at compile time")

        case .genericCall(let name, _, _), .qualifiedVariant(let name, _, _, _):
            throw LilaCompileError.comptimeUnsupportedOperation("unspecialized generic '\(name)' cannot evaluate at compile time")

        case .takes, .allocPointer, .convertPointer, .invocation, .createInvocation:
            throw LilaCompileError.comptimeUnsupportedOperation("pointers, 'takes', and 'invocation' cannot be evaluated at compile time")

        case .loweredClosure(let name, _, let captures, let params, let ret, let body):
            var rootEnv = env
            while let parent = rootEnv.parent {
                rootEnv = parent
            }
            let captureEnv = ComptimeEnv(parent: rootEnv)
            for cap in captures {
                let capVal = try evaluate(expr: cap.initExpr, in: env, state: state)
                captureEnv.define(name: cap.name, value: capVal, type: cap.type, isMutable: false)
            }
            return .function(ComptimeFuncRef(
                canonicalName: name,
                params: params,
                returnType: ret,
                body: body,
                closureEnv: captureEnv,
                sig: nil
            ))

        case .closureExpr:
            throw LilaCompileError.comptimeUnsupportedOperation("unlowered closure expression at compile time")

        case .tryExpr(let inner, let targetResultType):
            let val = try evaluate(expr: inner, in: env, state: state)
            guard case .runtime(.unionInstance(let actualType, let variant, let fieldNames, let fieldValues)) = val else {
                throw LilaCompileError.comptimeError("'try' expected Result value at compile time, found '\(val.typeName)'")
            }
            if variant == "Ok" {
                return .runtime(fieldValues.first ?? .void)
            }
            let propagated: LilaValue = .unionInstance(
                type: targetResultType ?? actualType,
                variant: "Err",
                fieldNames: fieldNames,
                fieldValues: fieldValues
            )
            throw ComptimeTryPropagate.propagate(propagated)
        }
    }

    private static func evaluateObjectMethod(
        targetExpr: LilaExpr,
        typeName: String,
        fields: [String: ComptimeValue],
        methodName: String,
        args: [LilaCallArg],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        guard let objDef = env.lookupObject(typeName),
              let method = objDef.methods[methodName] else {
            throw LilaCompileError.undefinedMember(type: typeName, member: methodName)
        }
        if objDef.isSynchronized {
            throw LilaCompileError.comptimeUnsupportedOperation("synchronized object method '\(typeName).\(methodName)' cannot be called at compile time")
        }
        var activeFields = fields
        if method.isMutating,
           let fresh = try readMutableTarget(targetExpr, in: env, state: state) {
            switch fresh {
            case .runtime(.objectInstance(_, let updated)):
                activeFields = updated.mapValues { ComptimeValue.runtime($0) }
            case .comptimeObject(_, let updated):
                activeFields = updated
            default:
                break
            }
        }
        let evalArgs = try args.map { try evaluate(expr: $0.expr, in: env, state: state) }
        let selfCtx = ComptimeSelfContext(
            objectDef: objDef,
            fields: activeFields,
            mode: method.isMutating ? .mutating : .readOnly
        )
        let callEnv = ComptimeEnv(parent: state.rootEnv, selfContext: selfCtx)
        for (i, p) in method.params.enumerated() {
            callEnv.define(name: p.name, value: evalArgs[i], type: p.type, isMutable: true)
        }
        let ret = try executeCallableBody(method.body, returnType: method.returnType, in: callEnv, state: state)
        if method.isMutating {
            try writeMutableTarget(targetExpr, newValue: selfCtx.asComptimeValue, in: env, state: state)
        }
        return ret
    }

    private static func evaluateIntrinsic(
        name: String,
        args: [LilaExpr],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        func extractBuffer(_ val: ComptimeValue) throws -> ([ComptimeValue?], Int) {
            switch val {
            case .buffer(let elems, let cap):
                return (elems, cap)
            case .runtime(.buffer(let elems, let cap)):
                return (elems.map { $0.map { ComptimeValue.runtime($0) } }, cap)
            default:
                throw LilaCompileError.typeMismatch(expected: "__Buffer", actual: val.typeName)
            }
        }

        switch name {
        case "__trap":
            let msgVal = try evaluate(expr: args[0], in: env, state: state)
            guard case .runtime(.string(let msg)) = msgVal else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: msgVal.typeName)
            }
            throw LilaCompileError.comptimeError(msg)

        case "__bufAlloc":
            let capVal = try evaluate(expr: args[0], in: env, state: state)
            guard case .runtime(.int64(let cap)) = capVal else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: capVal.typeName)
            }
            guard cap >= 0 else {
                throw LilaCompileError.comptimeError("negative buffer capacity \(cap)")
            }
            return .runtime(.buffer(elements: Array(repeating: nil, count: Int(cap)), capacity: Int(cap)))

        case "__bufGet":
            let bufVal = try evaluate(expr: args[0], in: env, state: state)
            let idxVal = try evaluate(expr: args[1], in: env, state: state)
            let (elems, _) = try extractBuffer(bufVal)
            guard case .runtime(.int64(let idx)) = idxVal else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaCompileError.comptimeError("buffer index \(idx) out of bounds")
            }
            guard let val = elems[Int(idx)] else {
                throw LilaCompileError.comptimeError("read of uninitialized buffer element at index \(idx)")
            }
            return val

        case "__bufSet":
            let bufVal = try evaluate(expr: args[0], in: env, state: state)
            let idxVal = try evaluate(expr: args[1], in: env, state: state)
            let newVal = try evaluate(expr: args[2], in: env, state: state)
            var (elems, cap) = try extractBuffer(bufVal)
            guard case .runtime(.int64(let idx)) = idxVal else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaCompileError.comptimeError("buffer index \(idx) out of bounds")
            }
            elems[Int(idx)] = newVal
            return normalizeBuffer(elements: elems, capacity: cap)

        case "__bufClear":
            let bufVal = try evaluate(expr: args[0], in: env, state: state)
            let idxVal = try evaluate(expr: args[1], in: env, state: state)
            var (elems, cap) = try extractBuffer(bufVal)
            guard case .runtime(.int64(let idx)) = idxVal else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxVal.typeName)
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                throw LilaCompileError.comptimeError("buffer index \(idx) out of bounds")
            }
            elems[Int(idx)] = nil
            return normalizeBuffer(elements: elems, capacity: cap)

        case "__bufLen":
            let bufVal = try evaluate(expr: args[0], in: env, state: state)
            let (_, cap) = try extractBuffer(bufVal)
            return .runtime(.int64(Int64(cap)))

        case "__formatValue":
            let val = try evaluate(expr: args[0], in: env, state: state)
            if let rt = toRuntimeValue(val) {
                return .runtime(.string(rt.description))
            }
            return .runtime(.string(val.typeName))

        case "__builtinCompare":
            let lhsVal = try evaluate(expr: args[0], in: env, state: state)
            let rhsVal = try evaluate(expr: args[1], in: env, state: state)
            guard case .runtime(let lhs) = lhsVal, case .runtime(let rhs) = rhsVal,
                  let result = LilaValue.builtInCompare(lhs, rhs) else {
                throw LilaCompileError.comptimeUnsupportedOperation("compare is not supported on '\(lhsVal.typeName)'")
            }
            return .runtime(.int64(result))

        case "__builtinHash":
            let val = try evaluate(expr: args[0], in: env, state: state)
            guard case .runtime(let runtimeVal) = val,
                  let hash = LilaValue.builtInHash(runtimeVal) else {
                throw LilaCompileError.comptimeUnsupportedOperation("hash is not supported on '\(val.typeName)'")
            }
            return .runtime(.uint64(hash))

        default:
            let evalArgs = try args.map { try evaluate(expr: $0, in: env, state: state) }
            let scalarArgs: [LilaStdlibIntrinsics.ScalarValue] = evalArgs.map { val in
                guard case .runtime(let rt) = val else { return .void }
                switch rt {
                case .void: return .void
                case .boolean(let b): return .bool(b)
                case .int64(let n): return .int64(n)
                case .uint64(let u): return .uint64(u)
                case .float64(let d): return .float64(d)
                case .string(let s): return .string(s)
                default: return .void
                }
            }
            do {
                if let res = try LilaStdlibIntrinsics.executePureScalarIntrinsic(name: name, args: scalarArgs) {
                    switch res {
                    case .void: return .runtime(.void)
                    case .bool(let b): return .runtime(.boolean(b))
                    case .int64(let n): return .runtime(.int64(n))
                    case .uint64(let u): return .runtime(.uint64(u))
                    case .float64(let d): return .runtime(.float64(d))
                    case .string(let s): return .runtime(.string(s))
                    case .stringBuffer(let items):
                        return .runtime(.buffer(elements: items.map { LilaValue.string($0) }, capacity: items.count))
                    }
                }
            } catch let trap as LilaIntrinsicTrap {
                if case .trapped(let msg) = trap {
                    throw LilaCompileError.comptimeError(msg)
                }
            }
            if ["__ioWrite", "__ioWriteLine", "__ioWriteErr", "__ioWriteErrLine", "__ioReadLine", "__ioFlush",
                "__fsReadText", "__fsWriteText", "__fsAppendText", "__fsExists", "__fsIsFile", "__fsIsDir",
                "__fsRemoveFile", "__fsRemoveDir", "__fsCreateDirAll", "__fsListDir",
                "__envGet", "__envSet", "__envUnset", "__envArgs", "__envCwd", "__envSetCwd",
                "__timeNowUnixNanos", "__timeMonotonicNanos", "__timeSleepMillis", "__randUInt64"].contains(name) {
                throw LilaCompileError.comptimeUnsupportedOperation("'\(name)' cannot execute at compile time")
            }
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func invokeFunction(
        _ fn: ComptimeFuncRef,
        args: [LilaCallArg],
        callerEnv: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        state.callDepth += 1
        defer { state.callDepth -= 1 }
        guard state.callDepth <= maxCallDepth else {
            throw LilaCompileError.comptimeLimitExceeded(
                "exceeded maximum recursion depth (\(maxCallDepth))"
            )
        }
        let evalArgs = try args.map { try evaluate(expr: $0.expr, in: callerEnv, state: state) }
        let callEnv = ComptimeEnv(parent: fn.closureEnv ?? state.rootEnv)
        for (i, p) in fn.params.enumerated() {
            callEnv.define(name: p.name, value: evalArgs[i], type: p.type, isMutable: true)
        }
        return try executeCallableBody(fn.body, returnType: fn.returnType, in: callEnv, state: state)
    }

    private static func executeCallableBody(
        _ body: [LilaStmt],
        returnType: LilaType,
        in callEnv: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        switch try executeStatements(body, in: callEnv, state: state) {
        case .next:
            return .runtime(.void)
        case .returnValue(let val):
            return val
        case .breakLoop:
            throw LilaCompileError.invalidControlFlow("break outside of loop")
        case .continueLoop:
            throw LilaCompileError.invalidControlFlow("continue outside of loop")
        }
    }

    private static func instantiateObject(
        _ objDef: ComptimeObjectDef,
        args: [LilaCallArg],
        callerEnv: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        if objDef.isSynchronized {
            throw LilaCompileError.comptimeUnsupportedOperation("synchronized object '\(objDef.name)' cannot be constructed at compile time")
        }
        state.callDepth += 1
        defer { state.callDepth -= 1 }
        guard state.callDepth <= maxCallDepth else {
            throw LilaCompileError.comptimeLimitExceeded(
                "exceeded maximum recursion depth (\(maxCallDepth))"
            )
        }
        var initialFields: [String: ComptimeValue] = [:]
        for field in objDef.fields {
            if let defExpr = field.defaultValue {
                initialFields[field.name] = try evaluate(expr: defExpr, in: state.rootEnv, state: state)
            }
        }
        if let initDef = objDef.initializer {
            let evalArgs = try args.map { try evaluate(expr: $0.expr, in: callerEnv, state: state) }
            let selfCtx = ComptimeSelfContext(objectDef: objDef, fields: initialFields, mode: .initializing)
            let initEnv = ComptimeEnv(parent: state.rootEnv, selfContext: selfCtx)
            for (i, p) in initDef.params.enumerated() {
                initEnv.define(name: p.name, value: evalArgs[i], type: p.type, isMutable: true)
            }
            _ = try executeCallableBody(initDef.body, returnType: .void, in: initEnv, state: state)
            return selfCtx.asComptimeValue
        } else {
            var fieldsDict = initialFields
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.comptimeError("invalid field initializer on '\(objDef.name)'")
                    }
                    fieldsDict[label] = try evaluate(expr: arg.expr, in: callerEnv, state: state)
                }
            } else {
                for (i, arg) in args.enumerated() {
                    let f = objDef.fields[i]
                    fieldsDict[f.name] = try evaluate(expr: arg.expr, in: callerEnv, state: state)
                }
            }
            return normalizeObject(type: objDef.name, fields: fieldsDict)
        }
    }

    // MARK: - Reflection Evaluation

    private static func makeStringArrayValue(_ items: [String]) -> ComptimeValue {
        let typeName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.string]))
        let buf = LilaValue.buffer(elements: items.map { .string($0) }, capacity: items.count)
        return .runtime(.objectInstance(type: typeName, fields: [
            "storage": buf,
            "len": .int64(Int64(items.count)),
            "cap": .int64(Int64(items.count)),
        ]))
    }

    private static func makeComptimeArrayValue(_ items: [ComptimeValue], elemType: LilaType) -> ComptimeValue {
        let typeName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [elemType]))
        return .comptimeObject(type: typeName, fields: [
            "storage": .buffer(elements: items.map { Optional($0) }, capacity: items.count),
            "len": .runtime(.int64(Int64(items.count))),
            "cap": .runtime(.int64(Int64(items.count))),
        ])
    }

    private static func reflectTypesEqual(_ a: LilaType, _ b: LilaType) -> Bool {
        if a == b { return true }
        return LilaTypeChecker.mangleType(a) == LilaTypeChecker.mangleType(b)
    }

    private static func evaluateReflectCall(
        method: String,
        targetType: LilaType?,
        args: [LilaExpr],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        func lookupObjectMeta(_ type: LilaType) -> CheckedObjectDef? {
            switch type {
            case .custom(let n): return state.typeEnv.lookupObject(n)
            case .generic: return state.typeEnv.lookupObject(LilaTypeChecker.mangleType(type)) ?? {
                if case .generic(let base, _) = type { return state.typeEnv.lookupObject(base) }
                return nil
            }()
            default: return nil
            }
        }

        func lookupStructMeta(_ type: LilaType) -> CheckedStructDef? {
            switch type {
            case .custom(let n): return state.typeEnv.lookupStruct(n)
            case .generic(let base, _):
                return state.typeEnv.lookupStruct(LilaTypeChecker.mangleType(type)) ?? state.typeEnv.lookupStruct(base)
            default: return nil
            }
        }

        func lookupUnionMeta(_ type: LilaType) -> CheckedUnionDef? {
            switch type {
            case .custom(let n): return state.typeEnv.lookupUnion(n)
            case .generic(let base, _):
                return state.typeEnv.lookupUnion(LilaTypeChecker.mangleType(type)) ?? state.typeEnv.lookupUnion(base)
            default: return nil
            }
        }

        func resolveReflectTypeValue() throws -> LilaType {
            if let t = targetType { return t }
            guard let first = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a type argument")
            }
            let val = try evaluate(expr: first, in: env, state: state)
            guard case .typeInfo(let t) = val else {
                throw LilaCompileError.typeMismatch(expected: "ReflectType", actual: val.typeName)
            }
            return t
        }

        func isArrayLikeType(_ type: LilaType) -> Bool {
            switch type {
            case .buffer: return true
            case .generic(let base, _): return base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray
            case .custom(let n): return n.hasPrefix("\(LilaStdlibNames.array)__mono<") || n.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<")
            default: return false
            }
        }

        func arrayElementType(_ type: LilaType) -> LilaType? {
            switch type {
            case .buffer(let elem):
                return elem
            case .generic(let base, let typeArgs) where (base == LilaStdlibNames.array || base == LilaStdlibNames.fixedArray) && !typeArgs.isEmpty:
                return typeArgs[0]
            case .custom(let n) where n.hasPrefix("\(LilaStdlibNames.array)__mono<") || n.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<"):
                if let obj = state.typeEnv.lookupObject(n),
                   let storageField = obj.fields.first(where: { $0.name == "storage" }),
                   case .buffer(let elem) = storageField.type {
                    return elem
                }
                return nil
            default:
                return nil
            }
        }

        func isConcreteReflectType(_ type: LilaType) -> Bool {
            switch type {
            case .selfType, .associated:
                return false
            case .custom(let n):
                if state.typeEnv.lookupStruct(n) != nil || state.typeEnv.lookupObject(n) != nil ||
                   state.typeEnv.lookupUnion(n) != nil || state.typeEnv.lookupNewtype(n) != nil {
                    return true
                }
                return false
            case .generic(_, let args):
                return args.allSatisfy { arg in
                    if case .constant = arg { return true }
                    return isConcreteReflectType(arg)
                }
            case .buffer(let elem):
                return isConcreteReflectType(elem)
            case .pointer(_, let pointee):
                return isConcreteReflectType(pointee)
            case .function(let params, let ret, _, _):
                return params.allSatisfy(isConcreteReflectType) && isConcreteReflectType(ret)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return isConcreteReflectType(ret)
            default:
                return true
            }
        }

        func makeParamInfo(from p: LilaParam) -> ReflectParamInfo {
            let accessStr: String
            switch p.type.pointerKind {
            case .single?: accessStr = "single"
            case .multiple?: accessStr = "multiple"
            case .local?: accessStr = "local"
            case nil: accessStr = "value"
            }
            return ReflectParamInfo(
                name: p.name,
                typeName: p.type.descriptionName,
                paramType: p.type,
                access: accessStr,
                isMutable: p.type.pointerKind?.isMutable ?? false,
                isTransferred: p.isTakes
            )
        }

        func resolveCallableOrInvocationMetadata(_ expr: LilaExpr) throws -> (params: [ReflectParamInfo], returnType: LilaType, annotations: LilaAnnotations, effectiveEffects: LilaEffectSet) {
            if case .variable(let varName) = expr,
               let desc = state.typeEnv.comptimeInvocationLiterals[varName] {
                let items = desc.args.map {
                    ReflectParamInfo(
                        name: $0.name,
                        typeName: $0.type.descriptionName,
                        paramType: $0.type,
                        access: $0.access,
                        isMutable: $0.isMutable,
                        isTransferred: $0.isTransferred
                    )
                }
                return (items, desc.returnType, desc.annotations, desc.effectiveEffects)
            }
            let val = try evaluate(expr: expr, in: env, state: state)
            switch val {
            case .function(let fn):
                if let sig = fn.sig {
                    return (sig.params.map(makeParamInfo), sig.returnType, sig.annotations, LilaTypeChecker.effectiveEffects(for: sig))
                }
                return (fn.params.map(makeParamInfo), fn.returnType, .empty, .none)
            case .invocationInfo(let desc):
                let items = desc.args.map {
                    ReflectParamInfo(
                        name: $0.name,
                        typeName: $0.type.descriptionName,
                        paramType: $0.type,
                        access: $0.access,
                        isMutable: $0.isMutable,
                        isTransferred: $0.isTransferred
                    )
                }
                return (items, desc.returnType, desc.annotations, desc.effectiveEffects)
            default:
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: val.typeName)
            }
        }

        switch method {
        case "typeOf":
            let t = try resolveReflectTypeValue()
            return .typeInfo(t)

        case "name":
            let t = try resolveReflectTypeValue()
            return .runtime(.string(t.descriptionName))

        case "kind":
            let t = try resolveReflectTypeValue()
            if case .custom(let n) = t {
                if state.typeEnv.lookupNewtype(n) != nil { return .runtime(.string("newtype")) }
                if state.typeEnv.lookupStruct(n) != nil { return .runtime(.string("struct")) }
                if state.typeEnv.lookupObject(n) != nil { return .runtime(.string("object")) }
                if state.typeEnv.lookupUnion(n) != nil { return .runtime(.string("union")) }
            }
            if case .generic(let base, _) = t {
                if state.typeEnv.lookupStruct(base) != nil { return .runtime(.string("struct")) }
                if state.typeEnv.lookupObject(base) != nil { return .runtime(.string("object")) }
                if state.typeEnv.lookupUnion(base) != nil { return .runtime(.string("union")) }
            }
            if case .function = t { return .runtime(.string("function")) }
            if case .pointer = t { return .runtime(.string("pointer")) }
            if case .invocation = t { return .runtime(.string("invocation")) }
            if case .threadHandle = t { return .runtime(.string("threadHandle")) }
            if case .void = t { return .runtime(.string("void")) }
            return .runtime(.string("primitive"))

        case "isStruct":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(lookupStructMeta(t) != nil))

        case "isObject":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(lookupObjectMeta(t) != nil))

        case "isSynchronized":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(lookupObjectMeta(t)?.isSynchronized == true))

        case "isUnion":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(lookupUnionMeta(t) != nil))

        case "isNewtype":
            let t = try resolveReflectTypeValue()
            guard case .custom(let n) = t else { return .runtime(.boolean(false)) }
            return .runtime(.boolean(state.typeEnv.lookupNewtype(n) != nil))

        case "isFunction":
            let t = try resolveReflectTypeValue()
            if case .function = t { return .runtime(.boolean(true)) }
            return .runtime(.boolean(false))

        case "isPointer":
            let t = try resolveReflectTypeValue()
            if case .pointer = t { return .runtime(.boolean(true)) }
            return .runtime(.boolean(false))

        case "isArray":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(isArrayLikeType(t)))

        case "isInvocation":
            let t = try resolveReflectTypeValue()
            if case .invocation = t { return .runtime(.boolean(true)) }
            return .runtime(.boolean(false))

        case "isThreadHandle":
            let t = try resolveReflectTypeValue()
            if case .threadHandle = t { return .runtime(.boolean(true)) }
            return .runtime(.boolean(false))

        case "isVoid":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(t == .void))

        case "isConcrete":
            let t = try resolveReflectTypeValue()
            return .runtime(.boolean(isConcreteReflectType(t)))

        case "pointee":
            let t = try resolveReflectTypeValue()
            guard case .pointer(_, let pointee) = t else {
                throw LilaCompileError.comptimeError("reflect.pointee requires a pointer type, found '\(t.descriptionName)'")
            }
            return .typeInfo(pointee)

        case "pointerAccess":
            let t = try resolveReflectTypeValue()
            guard case .pointer(let kind, _) = t else {
                throw LilaCompileError.comptimeError("reflect.pointerAccess requires a pointer type, found '\(t.descriptionName)'")
            }
            switch kind {
            case .single: return .runtime(.string("single"))
            case .multiple: return .runtime(.string("multiple"))
            case .local: return .runtime(.string("local"))
            }

        case "isPointerMutable":
            let t = try resolveReflectTypeValue()
            guard case .pointer(let kind, _) = t else {
                throw LilaCompileError.comptimeError("reflect.isPointerMutable requires a pointer type, found '\(t.descriptionName)'")
            }
            return .runtime(.boolean(kind.isMutable))

        case "elementType":
            let t = try resolveReflectTypeValue()
            guard let elem = arrayElementType(t) else {
                throw LilaCompileError.comptimeError("reflect.elementType requires an Array, FixedArray, or __Buffer type, found '\(t.descriptionName)'")
            }
            return .typeInfo(elem)

        case "underlyingType":
            let t = try resolveReflectTypeValue()
            guard case .custom(let n) = t, let nt = state.typeEnv.lookupNewtype(n) else {
                throw LilaCompileError.comptimeError("reflect.underlyingType requires a newtype, found '\(t.descriptionName)'")
            }
            return .typeInfo(nt.immediateUnderlying)

        case "fields":
            let t = try resolveReflectTypeValue()
            var items: [ReflectFieldInfo] = []
            if let st = lookupStructMeta(t) {
                let rawFields = st.fields
                if case .generic(_, let typeArgs) = t, state.typeEnv.lookupStruct(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(st.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = rawFields.map {
                        let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                        return ReflectFieldInfo(
                            name: $0.name,
                            typeName: ft.descriptionName,
                            fieldType: ft,
                            isMutable: true,
                            isPublic: true,
                            isIsolated: false
                        )
                    }
                } else {
                    items = rawFields.map {
                        ReflectFieldInfo(name: $0.name, typeName: $0.type.descriptionName, fieldType: $0.type, isMutable: true, isPublic: true, isIsolated: false)
                    }
                }
            } else if let obj = lookupObjectMeta(t) {
                if case .generic(_, let typeArgs) = t, state.typeEnv.lookupObject(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(obj.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = obj.fields.map {
                        let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                        return ReflectFieldInfo(
                            name: $0.name,
                            typeName: ft.descriptionName,
                            fieldType: ft,
                            isMutable: $0.isMutable,
                            isPublic: $0.visibility == .public,
                            isIsolated: $0.visibility == .isolated
                        )
                    }
                } else {
                    items = obj.fields.map {
                        ReflectFieldInfo(name: $0.name, typeName: $0.type.descriptionName, fieldType: $0.type, isMutable: $0.isMutable, isPublic: $0.visibility == .public, isIsolated: $0.visibility == .isolated)
                    }
                }
            }
            return makeComptimeArrayValue(items.map { .fieldInfo($0) }, elemType: .reflectDescriptor(.fieldInfo))

        case "variants":
            let t = try resolveReflectTypeValue()
            var items: [ReflectVariantInfo] = []
            if let u = lookupUnionMeta(t) {
                if case .generic(_, let typeArgs) = t, state.typeEnv.lookupUnion(LilaTypeChecker.mangleType(t)) == nil {
                    let subMap = Dictionary(zip(u.typeParams.map(\.name), typeArgs), uniquingKeysWith: { first, _ in first })
                    items = u.variants.map { v in
                        if u.name == "Result", v.name == "Ok", typeArgs.count >= 1,
                           typeArgs[0] == .void || state.typeEnv.eraseToRuntimeType(typeArgs[0]) == .void {
                            return ReflectVariantInfo(name: v.name, fields: [])
                        }
                        return ReflectVariantInfo(
                            name: v.name,
                            fields: v.fields.map {
                                let ft = LilaTypeChecker.substituteTypeRaw($0.type, map: subMap, selfType: t)
                                return ($0.name, ft.descriptionName, ft)
                            }
                        )
                    }
                } else {
                    items = u.variants.map { v in
                        ReflectVariantInfo(name: v.name, fields: v.fields.map { ($0.name, $0.type.descriptionName, $0.type) })
                    }
                }
            }
            return makeComptimeArrayValue(items.map { .variantInfo($0) }, elemType: .reflectDescriptor(.variantInfo))

        case "params", "args":
            guard let argExpr = args.first else {
                throw LilaCompileError.comptimeError("reflect.\(method) requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(argExpr)
            return makeComptimeArrayValue(meta.params.map { .paramInfo($0) }, elemType: .reflectDescriptor(.paramInfo))

        case "returnType":
            guard let argExpr = args.first else {
                throw LilaCompileError.comptimeError("reflect.returnType requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(argExpr)
            return .typeInfo(meta.returnType)

        case "getFuncSideEffects":
            guard let argExpr = args.first else {
                throw LilaCompileError.comptimeError("reflect.getFuncSideEffects requires a function or invocation argument")
            }
            let meta = try resolveCallableOrInvocationMetadata(argExpr)
            return makeStringArrayValue(meta.effectiveEffects.names)

        case "getObjSideEffects":
            let t = try resolveReflectTypeValue()
            guard let obj = lookupObjectMeta(t) else {
                return makeStringArrayValue([])
            }
            return makeStringArrayValue(obj.annotations.effectiveEffects(default: .none).names)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let ann: LilaAnnotations
            let eff: LilaEffectSet
            let pure: Bool
            var extraStrExpr: LilaExpr? = (method == "hasAnnotation" || method == "hasSideEffect") ? args.last : nil

            func metaForType(_ t: LilaType) -> (LilaAnnotations, LilaEffectSet, Bool) {
                if case .function(_, _, let fnEff, let fnPure) = t {
                    var names: [String] = []
                    if fnPure { names.append("pure") }
                    if fnEff != .none { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: fnEff, isPure: fnPure, rawNames: names), fnEff, fnPure)
                } else if case .invocation(_, let invEff, let invPure) = t {
                    var names: [String] = []
                    if invPure { names.append("pure") }
                    if invEff != .none { names.append("sideEffects") }
                    return (LilaAnnotations(sideEffects: invEff, isPure: invPure, rawNames: names), invEff, invPure)
                } else if let obj = lookupObjectMeta(t) {
                    return (obj.annotations, obj.annotations.effectiveEffects(default: .none), obj.annotations.isPure)
                } else {
                    return (.empty, .none, false)
                }
            }

            if let t = targetType {
                (ann, eff, pure) = metaForType(t)
                extraStrExpr = args.first
            } else {
                guard let firstExpr = args.first else {
                    throw LilaCompileError.comptimeError("reflect.\(method) requires a target")
                }
                if case .variable(let varName) = firstExpr,
                   state.typeEnv.comptimeInvocationLiterals[varName] != nil {
                    let meta = try resolveCallableOrInvocationMetadata(firstExpr)
                    ann = meta.annotations
                    eff = meta.effectiveEffects
                    pure = meta.annotations.isPure
                } else {
                    let firstVal = try evaluate(expr: firstExpr, in: env, state: state)
                    if case .typeInfo(let t) = firstVal {
                        (ann, eff, pure) = metaForType(t)
                    } else {
                        let meta = try resolveCallableOrInvocationMetadata(firstExpr)
                        ann = meta.annotations
                        eff = meta.effectiveEffects
                        pure = meta.annotations.isPure
                    }
                }
                if args.count > 1 { extraStrExpr = args[1] }
            }

            switch method {
            case "annotations":
                return makeStringArrayValue(ann.rawNames)
            case "sideEffects":
                return makeStringArrayValue(eff.names)
            case "isPure":
                return .runtime(.boolean(pure))
            case "hasAnnotation":
                guard let strExpr = extraStrExpr,
                      case .runtime(.string(let needle)) = try evaluate(expr: strExpr, in: env, state: state) else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: "non-String")
                }
                return .runtime(.boolean(ann.rawNames.contains(needle)))
            case "hasSideEffect":
                guard let strExpr = extraStrExpr,
                      case .runtime(.string(let needle)) = try evaluate(expr: strExpr, in: env, state: state) else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: "non-String")
                }
                if let requiredEff = LilaEffect(sourceName: needle) {
                    return .runtime(.boolean(eff.permits(requiredEff)))
                }
                return .runtime(.boolean(false))
            default:
                return .runtime(.void)
            }

        case "callerSideEffects":
            return makeStringArrayValue(state.currentCallerEffects.names)

        case "callerPermitsSideEffect":
            guard let strExpr = args.first,
                  case .runtime(.string(let needle)) = try evaluate(expr: strExpr, in: env, state: state) else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: "non-String")
            }
            if let requiredEff = LilaEffect(sourceName: needle) {
                return .runtime(.boolean(state.currentCallerEffects.permits(requiredEff)))
            }
            return .runtime(.boolean(false))

        default:
            throw LilaCompileError.undefinedMember(type: "reflect", member: method)
        }
    }

    private static func evaluateDescriptorMethod(
        _ target: ComptimeValue,
        method: String,
        args: [LilaCallArg],
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue {
        func evalIndex(_ count: Int) throws -> Int {
            guard args.count == 1,
                  case .runtime(.int64(let idx)) = try evaluate(expr: args[0].expr, in: env, state: state) else {
                throw LilaCompileError.comptimeError("expected Int index argument for '.\(method)'")
            }
            guard idx >= 0 && Int(idx) < count else {
                throw LilaCompileError.comptimeError("reflection index \(idx) out of bounds (count: \(count))")
            }
            return Int(idx)
        }

        switch (target, method) {
        case (.typeInfo(let t), "name"): return .runtime(.string(t.descriptionName))

        case (.fieldInfo(let f), "name"): return .runtime(.string(f.name))
        case (.fieldInfo(let f), "typeName"): return .runtime(.string(f.typeName))
        case (.fieldInfo(let f), "type"): return .typeInfo(f.fieldType)
        case (.fieldInfo(let f), "isMutable"): return .runtime(.boolean(f.isMutable))
        case (.fieldInfo(let f), "isPublic"): return .runtime(.boolean(f.isPublic))
        case (.fieldInfo(let f), "isIsolated"): return .runtime(.boolean(f.isIsolated))

        case (.variantInfo(let v), "name"): return .runtime(.string(v.name))
        case (.variantInfo(let v), "fieldCount"): return .runtime(.int64(Int64(v.fields.count)))
        case (.variantInfo(let v), "fieldName"): return .runtime(.string(v.fields[try evalIndex(v.fields.count)].name))
        case (.variantInfo(let v), "fieldType"): return .runtime(.string(v.fields[try evalIndex(v.fields.count)].typeName))
        case (.variantInfo(let v), "fieldTypeHandle"): return .typeInfo(v.fields[try evalIndex(v.fields.count)].type)

        case (.paramInfo(let p), "name"): return .runtime(.string(p.name))
        case (.paramInfo(let p), "typeName"): return .runtime(.string(p.typeName))
        case (.paramInfo(let p), "type"): return .typeInfo(p.paramType)
        case (.paramInfo(let p), "access"): return .runtime(.string(p.access))
        case (.paramInfo(let p), "isMutable"): return .runtime(.boolean(p.isMutable))
        case (.paramInfo(let p), "isTransferred"): return .runtime(.boolean(p.isTransferred))

        default:
            throw LilaCompileError.undefinedMember(type: target.typeName, member: method)
        }
    }

    // MARK: - Helpers (Mutable Fields, Pattern Match, Numeric Ops)

    private static func readMutableTarget(
        _ expr: LilaExpr,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws -> ComptimeValue? {
        switch expr {
        case .selfRef:
            return env.lookupSelfContext()?.asComptimeValue
        case .variable(let name):
            if state.mutableGlobalNames.contains(name) && env.lookup(name) == nil {
                throw LilaCompileError.comptimeUnsupportedOperation("cannot mutate global variable '\(name)' at compile time")
            }
            return env.lookup(name)?.value
        case .memberAccess(let inner, let member):
            guard let innerVal = try readMutableTarget(inner, in: env, state: state) else { return nil }
            switch innerVal {
            case .runtime(.structInstance(_, let fields)), .runtime(.objectInstance(_, let fields)):
                return fields[member].map { .runtime($0) }
            case .comptimeObject(_, let fields):
                return fields[member]
            default:
                return nil
            }
        default:
            return nil
        }
    }

    private static func writeMutableTarget(
        _ expr: LilaExpr,
        newValue: ComptimeValue,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws {
        switch expr {
        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaCompileError.selfOutsideObject
            }
            switch newValue {
            case .runtime(.objectInstance(_, let updated)):
                selfCtx.fields = updated.mapValues { ComptimeValue.runtime($0) }
            case .comptimeObject(_, let updated):
                selfCtx.fields = updated
            default:
                throw LilaCompileError.selfOutsideObject
            }
        case .variable(let name):
            if state.mutableGlobalNames.contains(name) && env.lookup(name) == nil {
                throw LilaCompileError.comptimeUnsupportedOperation("cannot mutate global variable '\(name)' at compile time")
            }
            try env.assign(name: name, value: newValue)
        case .memberAccess(let inner, let member):
            try assignMemberTarget(target: inner, member: member, value: newValue, in: env, state: state)
        default:
            throw LilaCompileError.cannotMutateTemporary(method: "mutation")
        }
    }

    private static func assignMemberTarget(
        target: LilaExpr,
        member: String,
        value: ComptimeValue,
        in env: ComptimeEnv,
        state: EvaluatorState
    ) throws {
        switch target {
        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else { throw LilaCompileError.selfOutsideObject }
            selfCtx.fields[member] = value
        case .variable(let name):
            if state.mutableGlobalNames.contains(name) && env.lookup(name) == nil {
                throw LilaCompileError.comptimeUnsupportedOperation("cannot mutate global variable '\(name)' at compile time")
            }
            try env.assignMember(variable: name, member: member, value: value)
        case .memberAccess(let inner, let innerMember):
            guard let parentVal = try readMutableTarget(inner, in: env, state: state) else {
                throw LilaCompileError.cannotMutateTemporary(method: member)
            }
            switch parentVal {
            case .runtime(.structInstance(let tName, var fields)):
                guard let rVal = toRuntimeValue(value) else {
                    throw LilaCompileError.comptimeUnsupportedOperation("cannot store compile-time descriptor into struct field")
                }
                fields[member] = rVal
                try assignMemberTarget(target: inner, member: innerMember, value: .runtime(.structInstance(type: tName, fields: fields)), in: env, state: state)
            case .runtime(.objectInstance(let tName, let fields)):
                var nextFields = fields.mapValues { ComptimeValue.runtime($0) }
                nextFields[member] = value
                try assignMemberTarget(target: inner, member: innerMember, value: normalizeObject(type: tName, fields: nextFields), in: env, state: state)
            case .comptimeObject(let tName, var fields):
                fields[member] = value
                try assignMemberTarget(target: inner, member: innerMember, value: normalizeObject(type: tName, fields: fields), in: env, state: state)
            default:
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: parentVal.typeName)
            }
        default:
            throw LilaCompileError.cannotMutateTemporary(method: member)
        }
    }

    private static func matchPattern(_ pattern: LilaPattern, value: LilaValue) -> [(String, LilaValue)]? {
        switch pattern {
        case .wildcard:
            return []
        case .binding(let name), .identifier(let name):
            return [(name, value)]
        case .variant(let expectedType, let expectedVariant, let subpatterns):
            guard case .unionInstance(let actualType, let actualVariant, _, let fieldValues) = value else {
                return nil
            }
            if let expectedType, expectedType != actualType { return nil }
            guard expectedVariant == actualVariant, subpatterns.count == fieldValues.count else { return nil }
            var acc: [(String, LilaValue)] = []
            for (subPat, fVal) in zip(subpatterns, fieldValues) {
                guard let subBindings = matchPattern(subPat, value: fVal) else { return nil }
                acc.append(contentsOf: subBindings)
            }
            return acc
        }
    }

    private static func checkedIntBinary<T: FixedWidthInteger>(_ op: LilaBinaryOp, _ l: T, _ r: T, typeName: String) throws -> T {
        switch op {
        case .add:
            let (res, ov) = l.addingReportingOverflow(r)
            if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
            return res
        case .subtract:
            let (res, ov) = l.subtractingReportingOverflow(r)
            if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
            return res
        case .multiply:
            let (res, ov) = l.multipliedReportingOverflow(by: r)
            if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
            return res
        case .intDivide:
            if r == 0 { throw LilaCompileError.comptimeError("division by zero during compile-time evaluation") }
            let (res, ov) = l.dividedReportingOverflow(by: r)
            if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
            return res
        case .intModulo:
            if r == 0 { throw LilaCompileError.comptimeError("division by zero during compile-time evaluation") }
            let (res, ov) = l.remainderReportingOverflow(dividingBy: r)
            if ov { throw LilaCompileError.comptimeError("integer overflow during compile-time evaluation") }
            return res
        case .bitAnd:
            return l & r
        case .bitOr:
            return l | r
        case .bitXor:
            return l ^ r
        case .shl:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else {
                throw LilaCompileError.comptimeError("shift amount '\(r)' is out of range for '\(typeName)' (valid range: 0..<\(T.bitWidth))")
            }
            return LilaIntegerOps.logicalLeftShift(l, by: shift)
        case .shr:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else {
                throw LilaCompileError.comptimeError("shift amount '\(r)' is out of range for '\(typeName)' (valid range: 0..<\(T.bitWidth))")
            }
            return LilaIntegerOps.logicalRightShift(l, by: shift)
        default:
            throw LilaCompileError.comptimeError("unexpected integer op \(op)")
        }
    }

    private static func floatBinary<T: FloatingPoint>(_ op: LilaBinaryOp, _ l: T, _ r: T) throws -> T {
        switch op {
        case .add: return l + r
        case .subtract: return l - r
        case .multiply: return l * r
        case .divide:
            if r == 0 { throw LilaCompileError.comptimeError("division by zero during compile-time evaluation") }
            return l / r
        default:
            throw LilaCompileError.comptimeError("unexpected float op \(op)")
        }
    }

    private static func evaluateBinary(op: LilaBinaryOp, lhs: LilaValue, rhs: LilaValue) throws -> LilaValue {
        switch op {
        case .add, .subtract, .multiply:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .int8(try checkedIntBinary(op, l, r, typeName: "Int8"))
            case (.int16(let l), .int16(let r)): return .int16(try checkedIntBinary(op, l, r, typeName: "Int16"))
            case (.int32(let l), .int32(let r)): return .int32(try checkedIntBinary(op, l, r, typeName: "Int32"))
            case (.int64(let l), .int64(let r)): return .int64(try checkedIntBinary(op, l, r, typeName: "Int64"))
            case (.uint8(let l), .uint8(let r)): return .uint8(try checkedIntBinary(op, l, r, typeName: "UInt8"))
            case (.uint16(let l), .uint16(let r)): return .uint16(try checkedIntBinary(op, l, r, typeName: "UInt16"))
            case (.uint32(let l), .uint32(let r)): return .uint32(try checkedIntBinary(op, l, r, typeName: "UInt32"))
            case (.uint64(let l), .uint64(let r)): return .uint64(try checkedIntBinary(op, l, r, typeName: "UInt64"))
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaCompileError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
        case .divide:
            switch (lhs, rhs) {
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaCompileError.typeMismatch(expected: "FloatingPoint", actual: lhs.typeName)
            }
        case .intDivide, .intModulo, .bitAnd, .bitOr, .bitXor, .shl, .shr:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .int8(try checkedIntBinary(op, l, r, typeName: "Int8"))
            case (.int16(let l), .int16(let r)): return .int16(try checkedIntBinary(op, l, r, typeName: "Int16"))
            case (.int32(let l), .int32(let r)): return .int32(try checkedIntBinary(op, l, r, typeName: "Int32"))
            case (.int64(let l), .int64(let r)): return .int64(try checkedIntBinary(op, l, r, typeName: "Int64"))
            case (.uint8(let l), .uint8(let r)): return .uint8(try checkedIntBinary(op, l, r, typeName: "UInt8"))
            case (.uint16(let l), .uint16(let r)): return .uint16(try checkedIntBinary(op, l, r, typeName: "UInt16"))
            case (.uint32(let l), .uint32(let r)): return .uint32(try checkedIntBinary(op, l, r, typeName: "UInt32"))
            case (.uint64(let l), .uint64(let r)): return .uint64(try checkedIntBinary(op, l, r, typeName: "UInt64"))
            default:
                throw LilaCompileError.typeMismatch(expected: "integer", actual: lhs.typeName)
            }
        case .logicalXor:
            guard case .boolean(let l) = lhs, case .boolean(let r) = rhs else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: lhs.typeName)
            }
            return .boolean(l != r)
        case .concat:
            guard case .string(let l) = lhs, case .string(let r) = rhs else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: lhs.typeName)
            }
            return .string(l + r)
        case .equal:
            return .boolean(lhs == rhs)
        case .notEqual:
            return .boolean(lhs != rhs)
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            func cmp<T: Comparable>(_ l: T, _ r: T) -> Bool {
                switch op {
                case .lessThan: return l < r
                case .lessThanOrEqual: return l <= r
                case .greaterThan: return l > r
                case .greaterThanOrEqual: return l >= r
                default: return false
                }
            }
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .boolean(cmp(l, r))
            case (.int16(let l), .int16(let r)): return .boolean(cmp(l, r))
            case (.int32(let l), .int32(let r)): return .boolean(cmp(l, r))
            case (.int64(let l), .int64(let r)): return .boolean(cmp(l, r))
            case (.uint8(let l), .uint8(let r)): return .boolean(cmp(l, r))
            case (.uint16(let l), .uint16(let r)): return .boolean(cmp(l, r))
            case (.uint32(let l), .uint32(let r)): return .boolean(cmp(l, r))
            case (.uint64(let l), .uint64(let r)): return .boolean(cmp(l, r))
            case (.float32(let l), .float32(let r)): return .boolean(cmp(l, r))
            case (.float64(let l), .float64(let r)): return .boolean(cmp(l, r))
            default:
                throw LilaCompileError.typeMismatch(expected: "numeric", actual: lhs.typeName)
            }
        case .logicalAnd, .logicalOr:
            throw LilaCompileError.comptimeError("unexpected logical op")
        }
    }

    private static func convertNumeric(_ value: LilaValue, to target: LilaType) throws -> LilaValue {
        func convertToSigned<T: FixedWidthInteger & SignedInteger>(_: T.Type, doubleVal: Double?, int64Val: Int64?, uint64Val: UInt64?) throws -> T {
            if let iv = int64Val {
                guard let converted = T(exactly: iv) else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                return converted
            }
            if let uv = uint64Val {
                guard let converted = T(exactly: uv) else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                return converted
            }
            if let dv = doubleVal {
                guard dv.isFinite else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                let truncated = dv.rounded(.towardZero)
                if T.self == Int64.self {
                    guard truncated >= -9223372036854775808.0 && truncated < 9223372036854775808.0 else {
                        throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                    }
                } else {
                    guard truncated >= Double(T.min) && truncated <= Double(T.max) else {
                        throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                    }
                }
                return T(truncated)
            }
            throw LilaCompileError.comptimeError("invalid numeric conversion")
        }
        func convertToUnsigned<T: FixedWidthInteger & UnsignedInteger>(_: T.Type, doubleVal: Double?, int64Val: Int64?, uint64Val: UInt64?) throws -> T {
            if let iv = int64Val {
                guard let converted = T(exactly: iv) else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                return converted
            }
            if let uv = uint64Val {
                guard let converted = T(exactly: uv) else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                return converted
            }
            if let dv = doubleVal {
                guard dv.isFinite, dv >= 0.0 else {
                    throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                }
                let truncated = dv.rounded(.towardZero)
                if T.self == UInt64.self {
                    guard truncated < 18446744073709551616.0 else {
                        throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                    }
                } else {
                    guard truncated <= Double(T.max) else {
                        throw LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'")
                    }
                }
                return T(truncated)
            }
            throw LilaCompileError.comptimeError("invalid numeric conversion")
        }

        let i64: Int64?
        let u64: UInt64?
        let dbl: Double?
        switch value {
        case .int8(let v): (i64, u64, dbl) = (Int64(v), nil, nil)
        case .int16(let v): (i64, u64, dbl) = (Int64(v), nil, nil)
        case .int32(let v): (i64, u64, dbl) = (Int64(v), nil, nil)
        case .int64(let v): (i64, u64, dbl) = (v, nil, nil)
        case .uint8(let v): (i64, u64, dbl) = (nil, UInt64(v), nil)
        case .uint16(let v): (i64, u64, dbl) = (nil, UInt64(v), nil)
        case .uint32(let v): (i64, u64, dbl) = (nil, UInt64(v), nil)
        case .uint64(let v): (i64, u64, dbl) = (nil, v, nil)
        case .float32(let v): (i64, u64, dbl) = (nil, nil, Double(v))
        case .float64(let v): (i64, u64, dbl) = (nil, nil, v)
        default:
            throw LilaCompileError.invalidConversion(from: value.typeName, to: target.descriptionName)
        }

        switch target {
        case .int8: return .int8(try convertToSigned(Int8.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .int16: return .int16(try convertToSigned(Int16.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .int32: return .int32(try convertToSigned(Int32.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .int64: return .int64(try convertToSigned(Int64.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .uint8: return .uint8(try convertToUnsigned(UInt8.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .uint16: return .uint16(try convertToUnsigned(UInt16.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .uint32: return .uint32(try convertToUnsigned(UInt32.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .uint64: return .uint64(try convertToUnsigned(UInt64.self, doubleVal: dbl, int64Val: i64, uint64Val: u64))
        case .float32:
            if let iv = i64 { return .float32(Float(iv)) }
            if let uv = u64 { return .float32(Float(uv)) }
            return .float32(Float(dbl!))
        case .float64:
            if let iv = i64 { return .float64(Double(iv)) }
            if let uv = u64 { return .float64(Double(uv)) }
            return .float64(dbl!)
        default:
            throw LilaCompileError.invalidConversion(from: value.typeName, to: target.descriptionName)
        }
    }
}
