// WherePrefixRewriting.swift
//
// Generic specialization prefix rewriting (`rewriteWherePrefix`) for
// canonical `where`-scoped identifiers and types in statements and expressions.

import Foundation

extension LilaTypeChecker {
    // MARK: - Generic Specialization Prefix Rewriting

    private struct WherePrefixRewriter: LilaASTRewriter {
        let oldPrefix: String
        let newPrefix: String

        func rename(_ name: String) -> String {
            LilaTypeChecker.rewriteWhereName(name, from: oldPrefix, to: newPrefix)
        }

        mutating func rewriteType(_ type: LilaType) throws -> LilaType {
            switch type {
            case .custom(let n):
                return .custom(rename(n))
            case .generic(let n, let args):
                return .generic(name: rename(n), args: try args.map { try rewriteType($0) })
            case .constant(.function(let fn)):
                return .constant(.function(rename(fn)))
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
                return type
            case .buffer, .moveRoot, .channelHandle, .pointer, .function, .erasedClosure, .invocation,
                 .threadHandle, .associated, .localComposite, .tuple:
                return try type.mapChildren { try rewriteType($0) }
            }
        }

        mutating func rewriteTypespecRef(_ ref: LilaTypespecRef) throws -> LilaTypespecRef {
            LilaTypespecRef(
                name: rename(ref.name),
                typeArgs: try ref.typeArgs.map { try rewriteType($0) }
            )
        }

        mutating func rewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
            if case .named(let n, let args) = expr {
                return .named(name: rename(n), typeArgs: try args.map { try rewriteType($0) })
            }
            return try defaultRewriteTypespecExpr(expr)
        }

        mutating func rewritePattern(_ pattern: LilaPattern) throws -> LilaPattern {
            switch pattern {
            case .wildcard, .identifier, .binding, .mutableBinding, .intLiteral, .boolLiteral, .stringLiteral:
                return pattern
            case .variant(let tn, let name, let subs):
                return .variant(
                    typeName: tn.map(rename),
                    name: name,
                    subpatterns: try subs.map { try rewritePattern($0) }
                )
            case .tuple(let subs):
                return .tuple(try subs.map { try rewritePattern($0) })
            }
        }

        mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            switch stmt {
            case .comptimeIf(let payload):
                return .comptimeIf(payload.addingWherePrefixRewrite(from: oldPrefix, to: newPrefix))
            case .comptimeMatch(let payload):
                return .comptimeMatch(payload.addingWherePrefixRewrite(from: oldPrefix, to: newPrefix))
            default:
                let mapped = try stmt.mapChildren(&self)
                return renameDecl(mapped)
            }
        }

        /// Renames declaration names after children have been rewritten. Only
        /// `where`-scope declarations carry the `oldPrefix.` qualifier; inline
        /// declarations from function bodies are left unchanged by `rename`.
        private func renameDecl(_ stmt: LilaStmt) -> LilaStmt {
            switch stmt {
            case .letDecl(let vis, let name, let t, let v):
                return .letDecl(visibility: vis, name: rename(name), type: t, value: v)
            case .funcDecl(let vis, let ann, let isCt, let name, let tp, let ps, let ret, let isSingleExprBody, let body, let w):
                return .funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: rename(name), typeParams: tp, params: ps, returnType: ret, isSingleExprBody: isSingleExprBody, body: body, whereDecls: w)
            case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                return .structDecl(visibility: vis, isLocal: isLocal, name: rename(name), typeParams: tp, conformances: conf, fields: fields, deinitBody: deinitBody)
            case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                return .unionDecl(visibility: vis, annotations: ann, name: rename(name), typeParams: tp, conformances: conf, variants: variants, associatedTypes: assoc, methods: methods, operators: ops)
            case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                return .objectDecl(visibility: vis, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, name: rename(name), typeParams: tp, conformances: conf, associatedTypes: assoc, fields: fields, initializer: initDecl, deinitDecl: deinitDecl, methods: methods, operators: ops, whereDecls: whereDecls)
            case .newtypeDecl(let vis, let name, let underlying, let conf):
                return .newtypeDecl(visibility: vis, name: rename(name), underlyingType: underlying, conformances: conf)
            case .aliasDecl(let vis, let name, let target):
                return .aliasDecl(visibility: vis, name: rename(name), target: rename(target))
            case .aliasTypeDecl(let vis, let name, let targetType):
                return .aliasTypeDecl(visibility: vis, name: rename(name), targetType: targetType)
            case .genericAliasDecl(let vis, let name, let tp, let targetType):
                return .genericAliasDecl(visibility: vis, name: rename(name), typeParams: tp, targetType: targetType)
            case .typespecDecl(let vis, let name, let isSealed, let tp, let perm, let body):
                return .typespecDecl(visibility: vis, name: rename(name), isSealed: isSealed, typeParams: tp, permittedTypes: perm?.map(rename), body: body)
            // Remaining statements carry no `where`-scope declaration name of
            // their own; all child references were rewritten by `mapChildren`.
            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl,
                 .openDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop,
                 .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
                 .returnStmt, .block, .matchStmt, .comptimeBlock,
                 .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                return stmt
            }
        }

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            let mapped = try expr.mapChildren(&self)
            return renameReferences(mapped)
        }

        /// Renames `where`-scoped references after child expressions and types
        /// have been rewritten. Extracted from `rewriteExpr` to keep the
        /// recursive dispatcher frame small under `-Onone`.
        private func renameReferences(_ expr: LilaExpr) -> LilaExpr {
            switch expr {
            case .variable(let name):
                return .variable(rename(name))
            case .functionRef(let name):
                return .functionRef(rename(name))
            case .methodReference(let key):
                return .methodReference(key)
            case .call(let name, let args):
                return .call(name: rename(name), args: args)
            case .genericCall(let name, let tArgs, let args):
                return .genericCall(name: rename(name), typeArgs: tArgs, args: args)
            case .qualifiedVariant(let tn, let tArgs, let v, let args):
                return .qualifiedVariant(typeName: rename(tn), typeArgs: tArgs, variant: v, args: args)
            case .variantCandidates(let uNames, let v, let args):
                return .variantCandidates(unionNames: uNames.map(rename), variant: v, args: args)
            case .constructUnion(let tn, let v, let args):
                return .constructUnion(typeName: rename(tn), variant: v, args: args)
            case .constructObjectDirect(let tn, let fields):
                return .constructObjectDirect(typeName: rename(tn), fields: fields)
            case .createInvocation(let fnName, let args, let moved, let defaultArgIndices):
                return .createInvocation(
                    functionName: rename(fnName),
                    args: args,
                    movedVars: moved,
                    defaultArgIndices: defaultArgIndices
                )
            case .tryExpr(let inner, let target):
                return .tryExpr(inner, targetResultType: target.map(rename))
            // All other expressions carry no `where`-prefixed name of their
            // own; child expressions/types were rewritten by `mapChildren`.
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64,
                 .numericConvert, .string, .boolean, .selfRef, .unary,
                 .binary, .memberAccess, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue,
                 .arrayLiteral, .unopenedArrayLiteral, .subscriptAccess,
                 .rangeExpr, .rangeSlice, .intrinsicCall, .constructBuffer,
                 .comptimeExpr, .compileError, .reflectCall, .take,
                 .mutBorrow, .allocPointer, .convertPointer, .invocation,
                 .closureExpr, .loweredClosure, .optionalTake, .tupleLiteral,
                 .interpolatedString:
                return expr
            }
        }
    }

    /// Rewrites canonical `where`-scoped identifiers/types from `oldPrefix.*` to `newPrefix.*`
    /// when specializing generic functions or generic objects.
    static func rewriteWherePrefix(
        in stmts: [LilaStmt],
        from oldPrefix: String,
        to newPrefix: String
    ) -> [LilaStmt] {
        guard !stmts.isEmpty, oldPrefix != newPrefix else { return stmts }
        var rewriter = WherePrefixRewriter(oldPrefix: oldPrefix, newPrefix: newPrefix)
        // Invariant: `WherePrefixRewriter` conforms to `LilaASTRewriter` (whose methods throw)
        // but never throws an error itself, so `try!` cannot fail.
        return try! rewriter.rewriteStmts(stmts)
    }

    private static func rewriteWhereName(_ name: String, from oldPrefix: String, to newPrefix: String) -> String {
        let dotOld = oldPrefix + "."
        if name.hasPrefix(dotOld) {
            return newPrefix + "." + name.dropFirst(dotOld.count)
        }
        return name
    }
}
