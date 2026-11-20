// LilaTypeChecker.swift
//
// Compile-time type checker, alias/newtype resolver, and AST lowerer for LILA.
// Runs before LilaInterpreter so that type errors, numeric literal range checks,
// mixed-type arithmetic, newtype nominal distinctions, and alias resolution/cycle
// errors are caught statically, while aliases and newtypes are erased before runtime.

import Foundation

// MARK: - Compile-Time Errors

public enum LilaCompileError: Error, Equatable, Sendable, CustomStringConvertible {
    case undefinedVariable(String)
    case duplicateVariable(String)
    case duplicateDeclaration(String)
    case duplicateMember(type: String, member: String)
    case duplicateParameter(String)
    case duplicateArgumentLabel(type: String, label: String)
    case cannotAssignToImmutableVariable(String)
    case undefinedFunction(String)
    case undefinedType(String)
    case undefinedMember(type: String, member: String)
    case argumentCountMismatch(expected: Int, actual: Int)
    case missingStructField(structName: String, fieldName: String)
    case unknownStructField(structName: String, fieldName: String)
    case missingObjectField(objectName: String, fieldName: String)
    case unknownObjectField(objectName: String, fieldName: String)
    case typeMismatch(expected: String, actual: String)
    case mixedTypeArithmetic(op: String, lhs: String, rhs: String)
    case integerLiteralOutOfRange(literal: String, type: String)
    case invalidFloatLiteral(String)
    case invalidConversion(from: String, to: String)
    case circularNewtype(String)
    case circularAlias(String)
    case unresolvedAliasTarget(alias: String, target: String)
    case invalidAliasTarget(alias: String, target: String, reason: String)
    case cannotRedefineBuiltInType(String)
    case invalidControlFlow(String)
    case returnOutsideFunction
    case missingEntryPoint(String)
    case invalidEntryPoint(String)
    case invalidTopLevelStatement(String)
    case selfOutsideObject
    case inaccessibleMember(type: String, member: String)
    case cannotAssignToImmutableField(type: String, field: String)
    case mutatingInNonMutatingMethod(member: String)
    case cannotMutateTemporary(method: String)
    case voidVariable(String)

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "compile error: undefined variable '\(name)'"
        case .duplicateVariable(let name):
            return "compile error: variable '\(name)' has already been declared in this scope"
        case .duplicateDeclaration(let name):
            return "compile error: '\(name)' has already been declared in this scope"
        case .duplicateMember(let type, let member):
            return "compile error: duplicate member '\(member)' in '\(type)'"
        case .duplicateParameter(let name):
            return "compile error: duplicate parameter name '\(name)'"
        case .duplicateArgumentLabel(let type, let label):
            return "compile error: duplicate argument label '\(label)' in constructor for '\(type)'"
        case .cannotAssignToImmutableVariable(let name):
            return "compile error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            return "compile error: undefined function '\(name)'"
        case .undefinedType(let name):
            return "compile error: undefined type '\(name)'"
        case .undefinedMember(let type, let member):
            return "compile error: type '\(type)' has no member '\(member)'"
        case .argumentCountMismatch(let expected, let actual):
            return "compile error: argument count mismatch: expected \(expected), found \(actual)"
        case .missingStructField(let structName, let fieldName):
            return "compile error: missing field '\(fieldName)' for struct '\(structName)'"
        case .unknownStructField(let structName, let fieldName):
            return "compile error: unknown field '\(fieldName)' for struct '\(structName)'"
        case .missingObjectField(let objectName, let fieldName):
            return "compile error: missing field '\(fieldName)' for object '\(objectName)'"
        case .unknownObjectField(let objectName, let fieldName):
            return "compile error: unknown field '\(fieldName)' for object '\(objectName)'"
        case .typeMismatch(let expected, let actual):
            return "compile error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .mixedTypeArithmetic(let op, let lhs, let rhs):
            return "compile error: mixed-type arithmetic with '\(op)' is not allowed between '\(lhs)' and '\(rhs)'; use an explicit conversion"
        case .integerLiteralOutOfRange(let literal, let type):
            return "compile error: integer literal '\(literal)' is out of range for type '\(type)'"
        case .invalidFloatLiteral(let literal):
            return "compile error: invalid floating-point literal '\(literal)'"
        case .invalidConversion(let from, let to):
            return "compile error: cannot convert value of type '\(from)' to '\(to)'"
        case .circularNewtype(let name):
            return "compile error: circular newtype definition involving '\(name)'"
        case .circularAlias(let name):
            return "compile error: circular alias definition involving '\(name)'"
        case .unresolvedAliasTarget(let alias, let target):
            return "compile error: alias '\(alias)' refers to unresolved symbol '\(target)'"
        case .invalidAliasTarget(let alias, let target, let reason):
            return "compile error: invalid target '\(target)' for alias '\(alias)': \(reason)"
        case .cannotRedefineBuiltInType(let name):
            return "compile error: cannot redefine built-in type '\(name)'"
        case .invalidControlFlow(let msg):
            return "compile error: \(msg)"
        case .returnOutsideFunction:
            return "compile error: return outside of function"
        case .missingEntryPoint(let name):
            return "compile error: missing entry point '\(name)'"
        case .invalidEntryPoint(let msg):
            return "compile error: invalid entry point: \(msg)"
        case .invalidTopLevelStatement(let msg):
            return "compile error: executable statement '\(msg)' is not allowed at the top level; code must be placed inside a function such as 'main'"
        case .selfOutsideObject:
            return "compile error: 'self' can only be used inside an object method or initializer"
        case .inaccessibleMember(let type, let member):
            return "compile error: member '\(member)' of object '\(type)' is private"
        case .cannotAssignToImmutableField(let type, let field):
            return "compile error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .mutatingInNonMutatingMethod(let member):
            return "compile error: cannot mutate 'self' via '\(member)' inside a non-mutating method"
        case .cannotMutateTemporary(let method):
            return "compile error: cannot call mutating method '\(method)' on a temporary value"
        case .voidVariable(let name):
            return "compile error: variable '\(name)' cannot have type 'Void'"
        }
    }
}

// MARK: - Type Checker Symbol Tables

public struct CheckedVarBinding: Equatable, Sendable {
    public let type: LilaType
    public let isMutable: Bool
}

public struct CheckedFunctionSig: Equatable, Sendable {
    public let canonicalName: String
    public let params: [LilaParam]
    public let returnType: LilaType
}

public struct CheckedStructDef: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]
}

public struct CheckedObjectDef: Equatable, Sendable {
    public let name: String
    public let fields: [LilaObjectField]
    public let initializer: LilaObjectInit?
    public let methods: [String: LilaObjectMethod]
}

public struct CheckedNewtypeDef: Equatable, Sendable {
    public let name: String
    public let immediateUnderlying: LilaType
    public let baseRuntimeType: LilaType
}

public struct LilaTypeScope: Equatable, Sendable {
    public var variables: [String: CheckedVarBinding] = [:]
    public var functions: [String: CheckedFunctionSig] = [:]
    public var functionAliases: [String: CheckedFunctionSig] = [:]
    public var structs: [String: CheckedStructDef] = [:]
    public var objects: [String: CheckedObjectDef] = [:]
    public var newtypes: [String: CheckedNewtypeDef] = [:]
    public var typeAliases: [String: LilaType] = [:]

    public init() {}

    func hasDeclarationNamed(_ name: String) -> Bool {
        functions[name] != nil ||
        functionAliases[name] != nil ||
        structs[name] != nil ||
        objects[name] != nil ||
        newtypes[name] != nil ||
        typeAliases[name] != nil
    }
}

/// Persistent type-checking environment supporting nested lexical scopes and REPL state.
public struct LilaTypeEnv: Equatable, Sendable {
    public var scopes: [LilaTypeScope]
    public var nextUniqueID: Int

    public init() {
        self.scopes = [LilaTypeScope()]
        self.nextUniqueID = 1
    }

    mutating func pushScope() {
        scopes.append(LilaTypeScope())
    }

    mutating func popScope() {
        if scopes.count > 1 {
            scopes.removeLast()
        }
    }

    mutating func freshCanonicalName(for name: String) -> String {
        let id = nextUniqueID
        nextUniqueID += 1
        return "\(name)#\(id)"
    }

    var currentDepth: Int {
        scopes.count - 1
    }

    func lookupVariable(_ name: String) -> CheckedVarBinding? {
        for scope in scopes.reversed() {
            if let v = scope.variables[name] {
                return v
            }
        }
        return nil
    }

    func lookupFunctionOrAlias(_ name: String) -> CheckedFunctionSig? {
        for scope in scopes.reversed() {
            if let fn = scope.functions[name] { return fn }
            if let alias = scope.functionAliases[name] { return alias }
        }
        return nil
    }

    func lookupStruct(_ name: String) -> CheckedStructDef? {
        for scope in scopes.reversed() {
            if let s = scope.structs[name] { return s }
        }
        return nil
    }

    func lookupObject(_ name: String) -> CheckedObjectDef? {
        for scope in scopes.reversed() {
            if let o = scope.objects[name] { return o }
        }
        return nil
    }

    func lookupNewtype(_ name: String) -> CheckedNewtypeDef? {
        for scope in scopes.reversed() {
            if let n = scope.newtypes[name] { return n }
        }
        return nil
    }

    func lookupTypeAlias(_ name: String) -> LilaType? {
        for scope in scopes.reversed() {
            if let t = scope.typeAliases[name] { return t }
        }
        return nil
    }

    func hasFunctionInAnyOuterScope(_ name: String) -> Bool {
        guard scopes.count > 1 else { return false }
        for scope in scopes.dropLast().reversed() {
            if scope.functions[name] != nil || scope.functionAliases[name] != nil {
                return true
            }
        }
        return false
    }

    /// Resolves type aliases to their canonical nominal type (`Int`/`Float` are already normalized by `LilaType.init(name:)`),
    /// validating that the referenced type exists and is not a function or variable.
    func resolveType(_ type: LilaType) throws -> LilaType {
        switch type {
        case .int16, .int32, .int64, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void:
            return type
        case .custom(let name):
            for scope in scopes.reversed() {
                if let resolvedAlias = scope.typeAliases[name] {
                    return resolvedAlias
                }
                if scope.newtypes[name] != nil || scope.structs[name] != nil || scope.objects[name] != nil {
                    return .custom(name)
                }
                if scope.functions[name] != nil || scope.functionAliases[name] != nil || scope.variables[name] != nil {
                    throw LilaCompileError.undefinedType(name)
                }
            }
            throw LilaCompileError.undefinedType(name)
        }
    }

    /// Erases a resolved nominal type (specifically newtypes) down to its runtime representation.
    func eraseToRuntimeType(_ type: LilaType) -> LilaType {
        if case .custom(let name) = type, let nt = lookupNewtype(name) {
            return nt.baseRuntimeType
        }
        return type
    }

    /// Returns `true` if `candidate` is a newtype whose underlying chain contains `ancestor`.
    func isNewtypeDescendant(_ candidate: LilaType, of ancestor: LilaType) -> Bool {
        var current = candidate
        var visited = Set<String>()
        while case .custom(let name) = current, let nt = lookupNewtype(name) {
            if visited.contains(name) { break }
            visited.insert(name)
            if nt.immediateUnderlying == ancestor {
                return true
            }
            current = nt.immediateUnderlying
        }
        return false
    }
}

// MARK: - Type Checker & Lowerer

public enum LilaTypeChecker {
    private enum VisitingKind {
        case newtype
        case alias
    }

    private enum ResolvedScopeSymbol {
        case type(LilaType)
        case localRawFunction(name: String)
        case existingFunction(CheckedFunctionSig)
    }

    private struct RawScopeDecls {
        var structs: [String: [LilaStructField]] = [:]
        var objects: [String: (fields: [LilaObjectField], initializer: LilaObjectInit?, methods: [LilaObjectMethod])] = [:]
        var funcs: [String: (params: [LilaParam], returnType: LilaType)] = [:]
        var newtypes: [String: LilaType] = [:]
        var aliases: [String: String] = [:]
        var varNames: Set<String> = []
        var newtypeOrder: [String] = []
        var aliasOrder: [String] = []
        var structOrder: [String] = []
        var objectOrder: [String] = []
        var funcOrder: [String] = []
    }

    private struct CheckContext {
        var env: LilaTypeEnv
        var currentReturnType: LilaType? = nil
        var currentObjectType: String? = nil
        var selfMode: LilaSelfMode? = nil
        var loopDepth: Int = 0
    }

    private struct LValueInfo {
        let type: LilaType
        let canAssignLetField: Bool
    }

    // MARK: Public Entry Points

    /// Type-checks and lowers a complete LILA program, validating top-level declarations and `main()`.
    public static func checkProgram(
        _ statements: [LilaStmt]
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType) {
        // 1. Validate top-level statements: only declarations are allowed in files.
        for stmt in statements {
            switch stmt {
            case .letDecl, .varDecl, .funcDecl, .structDecl, .objectDecl, .newtypeDecl, .aliasDecl:
                continue
            case .ifElse:
                throw LilaCompileError.invalidTopLevelStatement("if")
            case .whileLoop:
                throw LilaCompileError.invalidTopLevelStatement("while")
            case .forLoop:
                throw LilaCompileError.invalidTopLevelStatement("for")
            case .breakStmt:
                throw LilaCompileError.invalidTopLevelStatement("break")
            case .continueStmt:
                throw LilaCompileError.invalidTopLevelStatement("continue")
            case .returnStmt:
                throw LilaCompileError.invalidTopLevelStatement("return")
            case .assignment(let name, _):
                throw LilaCompileError.invalidTopLevelStatement("assignment to '\(name)'")
            case .memberAssignment:
                throw LilaCompileError.invalidTopLevelStatement("member assignment")
            case .builtInCall(let name, _):
                throw LilaCompileError.invalidTopLevelStatement("call to '\(name)'")
            case .expr:
                throw LilaCompileError.invalidTopLevelStatement("expression statement")
            }
        }

        var ctx = CheckContext(env: LilaTypeEnv())
        let lowered = try checkStatementList(statements, isTopLevelProgram: true, ctx: &ctx)

        // 2. Ensure `main` entry point exists (either directly or via function alias).
        guard let mainSig = ctx.env.lookupFunctionOrAlias("main") else {
            throw LilaCompileError.missingEntryPoint("main")
        }

        // 3. Validate `main` parameters.
        guard mainSig.params.isEmpty else {
            throw LilaCompileError.invalidEntryPoint("entry point 'main' must take no parameters")
        }

        // 4. Validate `main` return type (`Void`, `Int32`, or `Int`/`Int64`).
        guard mainSig.returnType == .void || mainSig.returnType == .int32 || mainSig.returnType == .int64 else {
            throw LilaCompileError.invalidEntryPoint(
                "entry point 'main' must return 'Void', 'Int32', or 'Int', found '\(mainSig.returnType.descriptionName)'"
            )
        }

        return (lowered, mainSig.canonicalName, mainSig.returnType)
    }

    /// Type-checks and lowers interactive REPL statements against an existing `LilaTypeEnv`.
    public static func checkInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv) {
        var ctx = CheckContext(env: typeEnv)
        let lowered = try checkStatementList(statements, ctx: &ctx)
        return (lowered, ctx.env)
    }

    // MARK: Multi-Pass Scope Resolution

    private static func checkStatementList(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        // Pass 1: Collect raw declarations in the current scope.
        var raw = RawScopeDecls()
        var declaredSymbols = Set<String>()
        let currentScope = ctx.env.scopes[ctx.env.scopes.count - 1]

        func registerSymbol(_ name: String) throws {
            if LilaType.builtInTypeNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInType(name)
            }
            if declaredSymbols.contains(name) || raw.varNames.contains(name) || currentScope.hasDeclarationNamed(name) || currentScope.variables[name] != nil {
                throw LilaCompileError.duplicateDeclaration(name)
            }
            declaredSymbols.insert(name)
        }

        for stmt in statements {
            switch stmt {
            case .structDecl(let name, let fields):
                try registerSymbol(name)
                raw.structs[name] = fields
                raw.structOrder.append(name)
            case .objectDecl(let name, let fields, let initializer, let methods):
                try registerSymbol(name)
                raw.objects[name] = (fields, initializer, methods)
                raw.objectOrder.append(name)
            case .funcDecl(let name, let params, let returnType, _):
                try registerSymbol(name)
                raw.funcs[name] = (params, returnType)
                raw.funcOrder.append(name)
            case .newtypeDecl(let name, let underlyingType):
                try registerSymbol(name)
                raw.newtypes[name] = underlyingType
                raw.newtypeOrder.append(name)
            case .aliasDecl(let name, let target):
                try registerSymbol(name)
                raw.aliases[name] = target
                raw.aliasOrder.append(name)
            case .letDecl(let name, _, _), .varDecl(let name, _, _):
                if declaredSymbols.contains(name) || currentScope.hasDeclarationNamed(name) {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                raw.varNames.insert(name)
            default:
                break
            }
        }

        // Pass 2: Resolve newtypes and aliases with cycle detection.
        var resolvedAliases: [String: ResolvedScopeSymbol] = [:]
        var resolvedNewtypes: [String: CheckedNewtypeDef] = [:]
        var visiting: [(name: String, kind: VisitingKind)] = []

        func resolveTypeInRaw(_ type: LilaType) throws -> LilaType {
            switch type {
            case .int16, .int32, .int64, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void:
                return type
            case .custom(let targetName):
                let sym = try resolveSymbolName(targetName, originatingAlias: nil)
                switch sym {
                case .type(let t):
                    return t
                case .localRawFunction, .existingFunction:
                    throw LilaCompileError.undefinedType(targetName)
                }
            }
        }

        func resolveSymbolName(_ name: String, originatingAlias: String?) throws -> ResolvedScopeSymbol {
            if let hit = visiting.first(where: { $0.name == name }) {
                switch hit.kind {
                case .newtype:
                    throw LilaCompileError.circularNewtype(name)
                case .alias:
                    throw LilaCompileError.circularAlias(name)
                }
            }

            // 1. Check current scope's raw declarations.
            if let aliasTarget = raw.aliases[name] {
                if let cached = resolvedAliases[name] {
                    return cached
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveSymbolName(aliasTarget, originatingAlias: name)
                resolvedAliases[name] = resolved
                return resolved
            }

            if let underlying = raw.newtypes[name] {
                if resolvedNewtypes[name] != nil {
                    return .type(.custom(name))
                }
                visiting.append((name, .newtype))
                defer { visiting.removeLast() }
                let resolvedUnderlying: LilaType
                do {
                    resolvedUnderlying = try resolveTypeInRaw(underlying)
                } catch LilaCompileError.unresolvedAliasTarget(_, let target) {
                    throw LilaCompileError.undefinedType(target)
                } catch LilaCompileError.invalidAliasTarget(_, let target, _) {
                    throw LilaCompileError.undefinedType(target)
                }
                let baseRuntime: LilaType
                if case .custom(let uName) = resolvedUnderlying {
                    if let innerNt = resolvedNewtypes[uName] {
                        baseRuntime = innerNt.baseRuntimeType
                    } else if let outerNt = ctx.env.lookupNewtype(uName) {
                        baseRuntime = outerNt.baseRuntimeType
                    } else {
                        baseRuntime = resolvedUnderlying
                    }
                } else {
                    baseRuntime = resolvedUnderlying
                }
                resolvedNewtypes[name] = CheckedNewtypeDef(
                    name: name,
                    immediateUnderlying: resolvedUnderlying,
                    baseRuntimeType: baseRuntime
                )
                return .type(.custom(name))
            }

            if raw.structs[name] != nil || raw.objects[name] != nil {
                return .type(.custom(name))
            }

            if raw.funcs[name] != nil {
                return .localRawFunction(name: name)
            }

            if raw.varNames.contains(name) {
                if let aliasName = originatingAlias {
                    throw LilaCompileError.invalidAliasTarget(
                        alias: aliasName,
                        target: name,
                        reason: "variables and constants cannot be aliased"
                    )
                }
                throw LilaCompileError.undefinedType(name)
            }

            // 2. Check existing current scope and enclosing scopes from innermost to outermost.
            for scope in ctx.env.scopes.reversed() {
                if scope.variables[name] != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                if let typeAlias = scope.typeAliases[name] {
                    return .type(typeAlias)
                }
                if scope.newtypes[name] != nil || scope.structs[name] != nil || scope.objects[name] != nil {
                    return .type(.custom(name))
                }
                if let fn = scope.functions[name] {
                    return .existingFunction(fn)
                }
                if let fnAlias = scope.functionAliases[name] {
                    return .existingFunction(fnAlias)
                }
            }

            // 3. Check built-in primitive/alias type names.
            if LilaType.builtInTypeNames.contains(name) {
                return .type(LilaType(name: name))
            }

            if let aliasName = originatingAlias {
                throw LilaCompileError.unresolvedAliasTarget(alias: aliasName, target: name)
            }
            throw LilaCompileError.undefinedType(name)
        }

        for ntName in raw.newtypeOrder {
            _ = try resolveSymbolName(ntName, originatingAlias: nil)
        }
        for aliasName in raw.aliasOrder {
            _ = try resolveSymbolName(aliasName, originatingAlias: aliasName)
        }

        // Commit resolved newtypes and type aliases into current scope before resolving struct/object/func types.
        let scopeIdx = ctx.env.scopes.count - 1
        for (name, ntDef) in resolvedNewtypes {
            ctx.env.scopes[scopeIdx].newtypes[name] = ntDef
        }
        var pendingLocalFunctionAliases: [(aliasName: String, targetName: String)] = []
        for aliasName in raw.aliasOrder {
            guard let resolved = resolvedAliases[aliasName] else { continue }
            switch resolved {
            case .type(let resolvedType):
                ctx.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
            case .localRawFunction(let targetName):
                pendingLocalFunctionAliases.append((aliasName, targetName))
            case .existingFunction(let sig):
                ctx.env.scopes[scopeIdx].functionAliases[aliasName] = sig
            }
        }

        // Pass 3: Resolve struct, object, and function signatures, plus local function aliases.
        for structName in raw.structOrder {
            let rawFields = raw.structs[structName]!
            var seenFields = Set<String>()
            let resolvedFields = try rawFields.map { field in
                if seenFields.contains(field.name) {
                    throw LilaCompileError.duplicateMember(type: structName, member: field.name)
                }
                seenFields.insert(field.name)
                let t = try resolveTypeInRaw(field.type)
                if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(field.name)
                }
                return LilaStructField(name: field.name, type: t)
            }
            ctx.env.scopes[scopeIdx].structs[structName] = CheckedStructDef(name: structName, fields: resolvedFields)
        }

        for objectName in raw.objectOrder {
            let rawObj = raw.objects[objectName]!
            var seenMembers = Set<String>()
            let resolvedFields = try rawObj.fields.map { field in
                if seenMembers.contains(field.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: field.name)
                }
                seenMembers.insert(field.name)
                let t = try resolveTypeInRaw(field.type)
                if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(field.name)
                }
                return LilaObjectField(
                    visibility: field.visibility,
                    isMutable: field.isMutable,
                    name: field.name,
                    type: t,
                    defaultValue: field.defaultValue
                )
            }
            let resolvedInit: LilaObjectInit?
            if let initDef = rawObj.initializer {
                var seenParams = Set<String>()
                let resolvedParams = try initDef.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try resolveTypeInRaw(param.type)
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    return LilaParam(name: param.name, type: t)
                }
                resolvedInit = LilaObjectInit(visibility: initDef.visibility, params: resolvedParams, body: initDef.body)
            } else {
                resolvedInit = nil
            }
            var methodMap: [String: LilaObjectMethod] = [:]
            for method in rawObj.methods {
                if seenMembers.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: method.name)
                }
                seenMembers.insert(method.name)
                var seenParams = Set<String>()
                let resolvedParams = try method.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try resolveTypeInRaw(param.type)
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    return LilaParam(name: param.name, type: t)
                }
                let resolvedRet = try resolveTypeInRaw(method.returnType)
                methodMap[method.name] = LilaObjectMethod(
                    visibility: method.visibility,
                    isMutating: method.isMutating,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body
                )
            }
            ctx.env.scopes[scopeIdx].objects[objectName] = CheckedObjectDef(
                name: objectName,
                fields: resolvedFields,
                initializer: resolvedInit,
                methods: methodMap
            )
        }

        for funcName in raw.funcOrder {
            let rawFn = raw.funcs[funcName]!
            var seenParams = Set<String>()
            let resolvedParams = try rawFn.params.map { param in
                if seenParams.contains(param.name) {
                    throw LilaCompileError.duplicateParameter(param.name)
                }
                seenParams.insert(param.name)
                let t = try resolveTypeInRaw(param.type)
                if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(param.name)
                }
                return LilaParam(name: param.name, type: t)
            }
            let resolvedRet = try resolveTypeInRaw(rawFn.returnType)
            let canonicalName: String
            if ctx.env.currentDepth > 0 && ctx.env.hasFunctionInAnyOuterScope(funcName) {
                canonicalName = ctx.env.freshCanonicalName(for: funcName)
            } else {
                canonicalName = funcName
            }
            ctx.env.scopes[scopeIdx].functions[funcName] = CheckedFunctionSig(
                canonicalName: canonicalName,
                params: resolvedParams,
                returnType: resolvedRet
            )
        }

        for entry in pendingLocalFunctionAliases {
            guard let sig = ctx.env.scopes[scopeIdx].functions[entry.targetName] else {
                throw LilaCompileError.unresolvedAliasTarget(alias: entry.aliasName, target: entry.targetName)
            }
            ctx.env.scopes[scopeIdx].functionAliases[entry.aliasName] = sig
        }

        // Pass 4: Type-check and lower statements.
        // At top level in a program file, check & register global bindings in declaration order first
        // so all functions and object methods can reference globals declared anywhere in the file,
        // while emitting type/function declarations before globals so global initializers run cleanly in order.
        if isTopLevelProgram {
            var loweredGlobals: [LilaStmt] = []
            for stmt in statements {
                switch stmt {
                case .letDecl, .varDecl:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredGlobals.append(lowered)
                    }
                default:
                    break
                }
            }
            var loweredDecls: [LilaStmt] = []
            for stmt in statements {
                switch stmt {
                case .letDecl, .varDecl:
                    continue
                default:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredDecls.append(lowered)
                    }
                }
            }
            return loweredDecls + loweredGlobals
        }

        var loweredStatements: [LilaStmt] = []
        for stmt in statements {
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                loweredStatements.append(lowered)
            }
        }
        return loweredStatements
    }

    // MARK: Statement Checking & Lowering

    private static func checkStatement(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        switch stmt {
        case .letDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            guard let binding = ctx.env.lookupVariable(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            let (loweredVal, valType) = try checkExpr(valueExpr, expectedType: binding.type, ctx: &ctx)
            guard valType == binding.type else {
                throw LilaCompileError.typeMismatch(expected: binding.type.descriptionName, actual: valType.descriptionName)
            }
            return .assignment(name: name, value: loweredVal)

        case .memberAssignment(let target, let member, let valueExpr):
            let lvalue = try checkMutableLValue(target, operation: .fieldAssignment(member), ctx: &ctx)
            let targetType = lvalue.type
            guard case .custom(let typeName) = targetType else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }
            if let structDef = ctx.env.lookupStruct(typeName) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                let (loweredVal, valType) = try checkExpr(valueExpr, expectedType: fieldDef.type, ctx: &ctx)
                guard valType == fieldDef.type else {
                    throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                }
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
            } else if let objDef = ctx.env.lookupObject(typeName) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != typeName {
                    throw LilaCompileError.inaccessibleMember(type: typeName, member: member)
                }
                if !fieldDef.isMutable && !lvalue.canAssignLetField {
                    throw LilaCompileError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                let (loweredVal, valType) = try checkExpr(valueExpr, expectedType: fieldDef.type, ctx: &ctx)
                guard valType == fieldDef.type else {
                    throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                }
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: typeName)
            }

        case .builtInCall(let name, let argExpr):
            let (loweredArg, argType) = try checkExpr(argExpr, expectedType: nil, ctx: &ctx)
            guard argType != .void && ctx.env.eraseToRuntimeType(argType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            return .builtInCall(name: name, arg: loweredArg)

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            guard condType == .bool else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: condType.descriptionName)
            }
            ctx.env.pushScope()
            let loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
            ctx.env.popScope()

            var loweredElse: [LilaStmt]? = nil
            if let elseBranch = elseBranch {
                ctx.env.pushScope()
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
                ctx.env.popScope()
            }
            return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

        case .whileLoop(let condExpr, let body):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            guard condType == .bool else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: condType.descriptionName)
            }
            ctx.env.pushScope()
            ctx.loopDepth += 1
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.loopDepth -= 1
            ctx.env.popScope()
            return .whileLoop(cond: loweredCond, body: loweredBody)

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            let (loweredStart, startType, loweredEnd, endType) = try checkNumericPair(startExpr, endExpr, expectedHint: nil, ctx: &ctx)
            guard startType.isInteger else {
                throw LilaCompileError.typeMismatch(expected: "integer", actual: startType.descriptionName)
            }
            guard startType == endType else {
                throw LilaCompileError.typeMismatch(expected: startType.descriptionName, actual: endType.descriptionName)
            }
            ctx.env.pushScope()
            let scopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.loopDepth += 1
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.loopDepth -= 1
            ctx.env.popScope()
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .breakStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            return .breakStmt

        case .continueStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            return .continueStmt

        case .returnStmt(let expr):
            guard let expectedRet = ctx.currentReturnType else {
                throw LilaCompileError.returnOutsideFunction
            }
            if let expr = expr {
                let (loweredExpr, exprType) = try checkExpr(expr, expectedType: expectedRet, ctx: &ctx)
                guard exprType == expectedRet else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: exprType.descriptionName)
                }
                return .returnStmt(loweredExpr)
            } else {
                guard expectedRet == .void else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
                }
                return .returnStmt(nil)
            }

        case .funcDecl(let name, _, _, let body):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let sig = ctx.env.scopes[scopeIdx].functions[name] else {
                throw LilaCompileError.undefinedFunction(name)
            }
            let savedRet = ctx.currentReturnType
            let savedObj = ctx.currentObjectType
            let savedSelf = ctx.selfMode
            let savedLoop = ctx.loopDepth
            ctx.currentReturnType = sig.returnType
            ctx.currentObjectType = nil
            ctx.selfMode = nil
            ctx.loopDepth = 0
            ctx.env.pushScope()
            let bodyScopeIdx = ctx.env.scopes.count - 1
            for param in sig.params {
                ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
            }
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.env.popScope()
            ctx.currentReturnType = savedRet
            ctx.currentObjectType = savedObj
            ctx.selfMode = savedSelf
            ctx.loopDepth = savedLoop

            let erasedParams = sig.params.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            let erasedRet = ctx.env.eraseToRuntimeType(sig.returnType)
            return .funcDecl(name: sig.canonicalName, params: erasedParams, returnType: erasedRet, body: loweredBody)

        case .structDecl(let name, _):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].structs[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            let erasedFields = def.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            return .structDecl(name: name, fields: erasedFields)

        case .objectDecl(let name, _, _, let originalMethods):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].objects[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            var loweredFields: [LilaObjectField] = []
            for field in def.fields {
                var loweredDefault: LilaExpr? = nil
                if let defaultExpr = field.defaultValue {
                    // Field default initializers execute in the enclosing scope without `self`.
                    let savedObj = ctx.currentObjectType
                    let savedSelf = ctx.selfMode
                    ctx.currentObjectType = nil
                    ctx.selfMode = nil
                    let (checkedDefault, defaultType) = try checkExpr(defaultExpr, expectedType: field.type, ctx: &ctx)
                    ctx.currentObjectType = savedObj
                    ctx.selfMode = savedSelf
                    guard defaultType == field.type else {
                        throw LilaCompileError.typeMismatch(expected: field.type.descriptionName, actual: defaultType.descriptionName)
                    }
                    loweredDefault = checkedDefault
                }
                loweredFields.append(LilaObjectField(
                    visibility: field.visibility,
                    isMutable: field.isMutable,
                    name: field.name,
                    type: ctx.env.eraseToRuntimeType(field.type),
                    defaultValue: loweredDefault
                ))
            }

            let savedRet = ctx.currentReturnType
            let savedObj = ctx.currentObjectType
            let savedSelf = ctx.selfMode
            let savedLoop = ctx.loopDepth

            var loweredInit: LilaObjectInit? = nil
            if let initDef = def.initializer {
                ctx.currentReturnType = .void
                ctx.currentObjectType = name
                ctx.selfMode = .initializing
                ctx.loopDepth = 0
                ctx.env.pushScope()
                let initScopeIdx = ctx.env.scopes.count - 1
                for param in initDef.params {
                    ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                }
                let loweredInitBody = try checkStatementList(initDef.body, ctx: &ctx)
                ctx.env.popScope()
                let erasedInitParams = initDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                }
                loweredInit = LilaObjectInit(visibility: initDef.visibility, params: erasedInitParams, body: loweredInitBody)
            }

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                ctx.currentReturnType = methodDef.returnType
                ctx.currentObjectType = name
                ctx.selfMode = methodDef.isMutating ? .mutating : .readOnly
                ctx.loopDepth = 0
                ctx.env.pushScope()
                let mScopeIdx = ctx.env.scopes.count - 1
                for param in methodDef.params {
                    ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                }
                let loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                ctx.env.popScope()
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                }
                loweredMethods.append(LilaObjectMethod(
                    visibility: methodDef.visibility,
                    isMutating: methodDef.isMutating,
                    name: methodDef.name,
                    params: erasedParams,
                    returnType: ctx.env.eraseToRuntimeType(methodDef.returnType),
                    body: loweredBody
                ))
            }

            ctx.currentReturnType = savedRet
            ctx.currentObjectType = savedObj
            ctx.selfMode = savedSelf
            ctx.loopDepth = savedLoop

            return .objectDecl(name: name, fields: loweredFields, initializer: loweredInit, methods: loweredMethods)

        case .newtypeDecl, .aliasDecl:
            // Newtype and alias declarations are purely compile-time constructs.
            return nil

        case .expr(let expr):
            let (loweredExpr, _) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            return .expr(loweredExpr)
        }
    }

    private static func checkVarBinding(
        name: String,
        rawType: LilaType?,
        valueExpr: LilaExpr,
        isMutable: Bool,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.env.scopes.count - 1
        if ctx.env.scopes[scopeIdx].variables[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }
        let resolvedAnnotation = try rawType.map { try ctx.env.resolveType($0) }
        if let t = resolvedAnnotation, t == .void || ctx.env.eraseToRuntimeType(t) == .void {
            throw LilaCompileError.voidVariable(name)
        }
        let (loweredVal, inferredType) = try checkExpr(valueExpr, expectedType: resolvedAnnotation, ctx: &ctx)
        let finalType: LilaType
        if let annotated = resolvedAnnotation {
            guard inferredType == annotated else {
                throw LilaCompileError.typeMismatch(expected: annotated.descriptionName, actual: inferredType.descriptionName)
            }
            finalType = annotated
        } else {
            if inferredType == .void || ctx.env.eraseToRuntimeType(inferredType) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            finalType = inferredType
        }

        ctx.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(type: finalType, isMutable: isMutable)
        let erasedType = ctx.env.eraseToRuntimeType(finalType)
        return isMutable
            ? .varDecl(name: name, type: erasedType, value: loweredVal)
            : .letDecl(name: name, type: erasedType, value: loweredVal)
    }

    // MARK: Mutability Verification

    private enum LValueOperation {
        case fieldAssignment(String)
        case mutatingMethod(String)
    }

    private static func checkMutableLValue(
        _ target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        switch target {
        case .selfRef:
            guard let selfMode = ctx.selfMode, let objType = ctx.currentObjectType else {
                throw LilaCompileError.selfOutsideObject
            }
            switch operation {
            case .fieldAssignment(let member):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: member)
                }
                return LValueInfo(type: .custom(objType), canAssignLetField: selfMode == .initializing)
            case .mutatingMethod(let method):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
                }
                return LValueInfo(type: .custom(objType), canAssignLetField: false)
            }

        case .variable(let name):
            guard let binding = ctx.env.lookupVariable(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            return LValueInfo(type: binding.type, canAssignLetField: false)

        case .memberAccess(let innerTarget, let member):
            let innerInfo = try checkMutableLValue(innerTarget, operation: operation, ctx: &ctx)
            guard case .custom(let typeName) = innerInfo.type else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: innerInfo.type.descriptionName)
            }
            if let structDef = ctx.env.lookupStruct(typeName) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else if let objDef = ctx.env.lookupObject(typeName) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != typeName {
                    throw LilaCompileError.inaccessibleMember(type: typeName, member: member)
                }
                guard fieldDef.isMutable || innerInfo.canAssignLetField else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: typeName)
            }

        default:
            switch operation {
            case .fieldAssignment:
                throw LilaCompileError.cannotMutateTemporary(method: "assignment")
            case .mutatingMethod(let method):
                throw LilaCompileError.cannotMutateTemporary(method: method)
            }
        }
    }

    // MARK: Expression Checking & Lowering

    private static func isUntypedNumericExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .intLiteral, .floatLiteral:
            return true
        case .unary(.negate, let inner):
            return isUntypedNumericExpr(inner)
        case .binary(let op, let lhs, let rhs):
            switch op {
            case .add, .subtract, .multiply, .divide:
                return isUntypedNumericExpr(lhs) && isUntypedNumericExpr(rhs)
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func checkNumericPair(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, LilaExpr, LilaType) {
        let lhsUntyped = isUntypedNumericExpr(lhsExpr)
        let rhsUntyped = isUntypedNumericExpr(rhsExpr)

        if !lhsUntyped && rhsUntyped {
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
            let hint = lType.isNumeric ? lType : expectedHint
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else if lhsUntyped && !rhsUntyped {
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
            let hint = rType.isNumeric ? rType : expectedHint
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else if lhsUntyped && rhsUntyped {
            let hint = (expectedHint?.isNumeric == true) ? expectedHint : nil
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: hint, ctx: &ctx)
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else {
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        }
    }

    private static func checkExpr(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        switch expr {
        case .intLiteral(let raw):
            let targetType = (expectedType?.isInteger == true) ? expectedType! : .int64
            switch targetType {
            case .int16:
                guard let v = Int16(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int16(v), .int16)
            case .int32:
                guard let v = Int32(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int32(v), .int32)
            case .int64:
                guard let v = Int64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int64(v), .int64)
            case .uint16:
                guard let v = UInt16(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint16(v), .uint16)
            case .uint32:
                guard let v = UInt32(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint32(v), .uint32)
            case .uint64:
                guard let v = UInt64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint64(v), .uint64)
            default:
                guard let v = Int64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "Int64")
                }
                return (.int64(v), .int64)
            }

        case .floatLiteral(let raw):
            if expectedType == .float32 {
                guard let f = Float(raw), f.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float32(f), .float32)
            } else {
                guard let d = Double(raw), d.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float64(d), .float64)
            }

        case .int16(let v): return (.int16(v), .int16)
        case .int32(let v): return (.int32(v), .int32)
        case .int64(let v): return (.int64(v), .int64)
        case .uint16(let v): return (.uint16(v), .uint16)
        case .uint32(let v): return (.uint32(v), .uint32)
        case .uint64(let v): return (.uint64(v), .uint64)
        case .float32(let v): return (.float32(v), .float32)
        case .float64(let v): return (.float64(v), .float64)

        case .numericConvert(let target, let inner):
            let (checkedInner, _) = try checkExpr(inner, expectedType: nil, ctx: &ctx)
            return (.numericConvert(target: target, expr: checkedInner), target)

        case .string(let s):
            return (.string(s), .string)

        case .boolean(let b):
            return (.boolean(b), .bool)

        case .variable(let name):
            guard let binding = ctx.env.lookupVariable(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            return (.variable(name), binding.type)

        case .selfRef:
            guard let objType = ctx.currentObjectType else {
                throw LilaCompileError.selfOutsideObject
            }
            return (.selfRef, .custom(objType))

        case .unary(let op, let operandExpr):
            switch op {
            case .not:
                let (loweredOperand, operandType) = try checkExpr(operandExpr, expectedType: .bool, ctx: &ctx)
                guard operandType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: operandType.descriptionName)
                }
                return (.unary(op: .not, expr: loweredOperand), .bool)

            case .negate:
                if case .intLiteral(let raw) = operandExpr, !raw.hasPrefix("-") {
                    if expectedType == nil || expectedType!.isSignedInteger {
                        return try checkExpr(.intLiteral("-" + raw), expectedType: expectedType, ctx: &ctx)
                    } else if expectedType!.isUnsignedInteger {
                        return try checkExpr(.intLiteral("-" + raw), expectedType: expectedType, ctx: &ctx)
                    }
                }
                let (loweredOperand, operandType) = try checkExpr(operandExpr, expectedType: expectedType, ctx: &ctx)
                guard operandType.isSignedInteger || operandType.isFloat else {
                    throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: operandType.descriptionName)
                }
                return (.unary(op: .negate, expr: loweredOperand), operandType)
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            switch op {
            case .add, .subtract, .multiply, .divide:
                let (lExpr, lType, rExpr, rType) = try checkNumericPair(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
                guard lType.isNumeric && rType.isNumeric else {
                    if !lType.isNumeric {
                        throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
                    } else {
                        throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                    }
                }
                guard lType == rType else {
                    throw LilaCompileError.mixedTypeArithmetic(
                        op: op.symbol,
                        lhs: lType.descriptionName,
                        rhs: rType.descriptionName
                    )
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType)

            case .concat:
                let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .string, ctx: &ctx)
                guard lType == .string else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: lType.descriptionName)
                }
                let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .string, ctx: &ctx)
                guard rType == .string else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: rType.descriptionName)
                }
                return (.binary(op: .concat, lhs: lExpr, rhs: rExpr), .string)

            case .equal, .notEqual:
                let (lExpr, lType, rExpr, rType) = try checkNumericPair(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
                guard lType != .void && ctx.env.eraseToRuntimeType(lType) != .void else {
                    throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
                }
                guard lType == rType else {
                    throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)

            case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
                let (lExpr, lType, rExpr, rType) = try checkNumericPair(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
                guard lType.isNumeric else {
                    throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
                }
                guard lType == rType else {
                    throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)

            case .logicalAnd, .logicalOr:
                let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .bool, ctx: &ctx)
                guard lType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: lType.descriptionName)
                }
                let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
                guard rType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)
            }

        case .call(let name, let args):
            return try checkCall(name: name, args: args, ctx: &ctx)

        case .memberAccess(let targetExpr, let member):
            let (loweredTarget, targetType) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            guard case .custom(let typeName) = targetType else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }
            if let structDef = ctx.env.lookupStruct(typeName) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                return (.memberAccess(target: loweredTarget, member: member), fieldDef.type)
            } else if let objDef = ctx.env.lookupObject(typeName) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != typeName {
                    throw LilaCompileError.inaccessibleMember(type: typeName, member: member)
                }
                return (.memberAccess(target: loweredTarget, member: member), fieldDef.type)
            } else {
                // Newtypes do not forward member access from their underlying type.
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: typeName)
            }

        case .methodCall(let targetExpr, let methodName, let args):
            let (loweredTarget, targetType) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            guard case .custom(let typeName) = targetType, let objDef = ctx.env.lookupObject(typeName) else {
                if case .custom(let typeName) = targetType, ctx.env.lookupStruct(typeName) != nil {
                    throw LilaCompileError.undefinedMember(type: typeName, member: methodName)
                }
                throw LilaCompileError.typeMismatch(expected: "object", actual: targetType.descriptionName)
            }
            guard let method = objDef.methods[methodName] else {
                throw LilaCompileError.undefinedMember(type: typeName, member: methodName)
            }
            if method.visibility == .private && ctx.currentObjectType != typeName {
                throw LilaCompileError.inaccessibleMember(type: typeName, member: methodName)
            }
            if method.isMutating {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let loweredArgs = try checkCallArguments(args, params: method.params, ctx: &ctx)
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType)
        }
    }

    // MARK: Call / Constructor / Conversion Checking

    private static func checkCall(
        name: String,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        // Resolve type aliases or built-in type names first if present.
        if LilaType.builtInTypeNames.contains(name) {
            return try checkTypeCall(targetType: LilaType(name: name), args: args, ctx: &ctx)
        }

        // Look up scope entries from innermost to outermost so lexical shadowing works properly.
        for scope in ctx.env.scopes.reversed() {
            if let aliasedType = scope.typeAliases[name] {
                return try checkTypeCall(targetType: aliasedType, args: args, ctx: &ctx)
            }
            if scope.newtypes[name] != nil || scope.structs[name] != nil || scope.objects[name] != nil {
                return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
            }
            if let fn = scope.functions[name] {
                let loweredArgs = try checkCallArguments(args, params: fn.params, ctx: &ctx)
                return (.call(name: fn.canonicalName, args: loweredArgs), fn.returnType)
            }
            if let fnAlias = scope.functionAliases[name] {
                let loweredArgs = try checkCallArguments(args, params: fnAlias.params, ctx: &ctx)
                return (.call(name: fnAlias.canonicalName, args: loweredArgs), fnAlias.returnType)
            }
        }

        if name == "print" || name == "println" {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let (loweredArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            guard argType != .void && ctx.env.eraseToRuntimeType(argType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            return (.call(name: name, args: [LilaCallArg(label: nil, expr: loweredArg)]), .void)
        }

        throw LilaCompileError.undefinedFunction(name)
    }

    private static func checkTypeCall(
        targetType: LilaType,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        // 1. Built-in numeric primitive conversion or newtype unwrap
        if targetType.isNumeric {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let argExpr = args[0].expr
            let checkedArg: LilaExpr
            let argType: LilaType

            // For integer literals in explicit conversions (e.g. `Int32(3000000000)` or `UInt64(18446744073709551615)`),
            // parse at full 64-bit width so runtime conversion overflow is triggered instead of compile-time rejection.
            if case .intLiteral(let raw) = argExpr {
                if let v64 = Int64(raw) {
                    checkedArg = .int64(v64)
                    argType = .int64
                } else if let u64 = UInt64(raw) {
                    checkedArg = .uint64(u64)
                    argType = .uint64
                } else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "UInt64")
                }
            } else {
                (checkedArg, argType) = try checkExpr(argExpr, expectedType: nil, ctx: &ctx)
            }

            if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                return (checkedArg, targetType)
            }
            if argType.isNumeric {
                return (.numericConvert(target: targetType, expr: checkedArg), targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        // 2. Built-in non-numeric types (`String`, `Bool`, `Void`): only newtype unwrapping is supported.
        if targetType == .string || targetType == .bool || targetType == .void {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                return (checkedArg, targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        guard case .custom(let typeName) = targetType else {
            throw LilaCompileError.undefinedType(targetType.descriptionName)
        }

        // 3. Newtype constructor / conversion
        if let ntDef = ctx.env.lookupNewtype(typeName) {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let rawArgExpr = args[0].expr
            let hint: LilaType? = (isUntypedNumericExpr(rawArgExpr) && ntDef.baseRuntimeType.isNumeric)
                ? ntDef.baseRuntimeType
                : nil
            let (checkedArg, argType) = try checkExpr(rawArgExpr, expectedType: hint, ctx: &ctx)

            let valid = (argType == targetType) ||
                        ctx.env.isNewtypeDescendant(targetType, of: argType) ||
                        ctx.env.isNewtypeDescendant(argType, of: targetType)
            guard valid else {
                throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: typeName)
            }
            return (checkedArg, targetType)
        }

        // 4. Struct newtype unwrap or struct constructor
        if let structDef = ctx.env.lookupStruct(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    return (checkedArg, targetType)
                }
            }
            let loweredArgs = try checkStructConstructor(structDef: structDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        // 5. Object newtype unwrap or object constructor
        if let objDef = ctx.env.lookupObject(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    return (checkedArg, targetType)
                }
            }
            let loweredArgs = try checkObjectConstructor(objDef: objDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        throw LilaCompileError.undefinedType(typeName)
    }

    private static func checkCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        guard args.count == params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: params.count, actual: args.count)
        }
        var loweredArgs: [LilaCallArg] = []
        for (i, param) in params.enumerated() {
            let arg = args[i]
            if let label = arg.label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
            let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: param.type, ctx: &ctx)
            guard valType == param.type else {
                throw LilaCompileError.typeMismatch(expected: param.type.descriptionName, actual: valType.descriptionName)
            }
            loweredArgs.append(LilaCallArg(label: arg.label, expr: checkedExpr))
        }
        return loweredArgs
    }

    private static func checkStructConstructor(
        structDef: CheckedStructDef,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = structDef.name
        let hasLabels = args.contains { $0.label != nil }
        var loweredArgs: [LilaCallArg] = []

        if hasLabels {
            var seenFields = Set<String>()
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                }
                if seenFields.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                }
                let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: fieldDef.type, ctx: &ctx)
                guard valType == fieldDef.type else {
                    throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                }
                seenFields.insert(label)
                loweredArgs.append(LilaCallArg(label: label, expr: checkedExpr))
            }
            for fieldDef in structDef.fields {
                if !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            }
        } else {
            guard args.count == structDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
            }
            for (i, fieldDef) in structDef.fields.enumerated() {
                let (checkedExpr, valType) = try checkExpr(args[i].expr, expectedType: fieldDef.type, ctx: &ctx)
                guard valType == fieldDef.type else {
                    throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                }
                loweredArgs.append(LilaCallArg(label: nil, expr: checkedExpr))
            }
        }
        return loweredArgs
    }

    private static func checkObjectConstructor(
        objDef: CheckedObjectDef,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = objDef.name
        if let initDef = objDef.initializer {
            if initDef.visibility == .private && ctx.currentObjectType != name {
                throw LilaCompileError.inaccessibleMember(type: name, member: "init")
            }
            return try checkCallArguments(args, params: initDef.params, ctx: &ctx)
        } else {
            var initialized = Set<String>()
            for field in objDef.fields where field.defaultValue != nil {
                initialized.insert(field.name)
            }
            var loweredArgs: [LilaCallArg] = []
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                var seenLabels = Set<String>()
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    if seenLabels.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenLabels.insert(label)
                    let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: fieldDef.type, ctx: &ctx)
                    guard valType == fieldDef.type else {
                        throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                    }
                    initialized.insert(label)
                    loweredArgs.append(LilaCallArg(label: label, expr: checkedExpr))
                }
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objDef.fields[i]
                    let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: fieldDef.type, ctx: &ctx)
                    guard valType == fieldDef.type else {
                        throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                    }
                    initialized.insert(fieldDef.name)
                    loweredArgs.append(LilaCallArg(label: nil, expr: checkedExpr))
                }
            }
            for fieldDef in objDef.fields {
                if !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            return loweredArgs
        }
    }
}
