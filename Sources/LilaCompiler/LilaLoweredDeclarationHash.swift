// LilaLoweredDeclarationHash.swift
//
// Direct streaming structural hash for lowered declarations. Replaces the
// intermediate string-building encoder when computing stdlib declaration
// digests for IR chunk planning and lowered-program identities.

import Foundation

private struct LilaLoweredDeclarationHasher {
    var hasher: LilaSHA256Hasher

    mutating func writeString(_ value: String) {
        hasher.update(String(value.utf8.count))
        hasher.update(":")
        hasher.update(value)
        hasher.update(";")
    }

    mutating func writeInt(_ value: Int) {
        hasher.update(String(value))
        hasher.update(";")
    }

    mutating func writeBool(_ value: Bool) {
        hasher.update(value ? "1" : "0")
    }

    mutating func writeStable(_ value: Any) {
        LilaStableFingerprint.update(value, into: &hasher)
        hasher.update(";")
    }

    mutating func writeType(_ type: LilaType) {
        writeString(type.mangledName)
    }

    mutating func writeOptionalType(_ type: LilaType?) {
        if let type {
            writeBool(true)
            writeType(type)
        } else {
            writeBool(false)
        }
    }

    mutating func writeStrings(_ values: [String]) {
        writeInt(values.count)
        for value in values { writeString(value) }
    }

    mutating func writeTypeMap(_ values: [String: LilaType]) {
        let keys = values.keys.sorted()
        writeInt(keys.count)
        for key in keys {
            writeString(key)
            if let value = values[key] {
                writeType(value)
            } else {
                writeString("<missing>")
            }
        }
    }

    mutating func writeParam(_ param: LilaParam) {
        writeString("p")
        writeString(param.name)
        writeType(param.type)
        writeBool(param.isMutable)
        writeBool(param.isTake)
        writeBool(param.isComptime)
    }

    mutating func writeMethod(_ method: LoweredObjectMethod) {
        writeString("method")
        writeString(method.name)
        writeStable(method.visibility)
        writeBool(method.isMutating)
        writeBool(method.isConsuming)
        writeBool(method.isStatic)
        writeBool(method.isStaticConstant)
        writeInt(method.params.count)
        for param in method.params { writeParam(param) }
        writeType(method.returnType)
        writeStable(method.annotations)
        writeStatements(method.body)
    }

    mutating func writeStatements(_ statements: [LoweredStmt]) {
        writeInt(statements.count)
        for statement in statements {
            writeStatement(statement)
        }
    }

    mutating func writeArgMarker(_ marker: LilaArgMarker) {
        switch marker {
        case .none: writeString("none")
        case .mut: writeString("mut")
        case .take: writeString("take")
        }
    }

    mutating func writeUnaryOp(_ op: LilaUnaryOp) {
        switch op {
        case .negate: writeString("negate")
        case .not: writeString("not")
        case .bitNot: writeString("bitNot")
        }
    }

    mutating func writeStatement(_ stmt: LoweredStmt) {
        switch stmt {
        case .letDecl(let visibility, let name, let type, let value):
            writeString("letDecl")
            writeStable(visibility)
            writeString(name)
            writeType(type)
            writeExpr(value)
        case .letDestructure(let visibility, let pattern, let type, let value, let bindingTypes):
            writeString("letDestructure")
            writeStable(visibility)
            writeStable(pattern)
            writeType(type)
            writeExpr(value)
            writeTypeMap(bindingTypes)
        case .varDecl(let name, let type, let value):
            writeString("varDecl")
            writeString(name)
            writeType(type)
            writeExpr(value)
        case .assignment(let name, let value):
            writeString("assignment")
            writeString(name)
            writeExpr(value)
        case .memberAssignment(let target, let member, let value):
            writeString("memberAssignment")
            writeExpr(target)
            writeString(member)
            writeExpr(value)
        case .ifElse(let cond, let thenBranch, let elseBranch):
            writeString("ifElse")
            writeExpr(cond)
            writeStatements(thenBranch)
            if let elseBranch {
                writeBool(true)
                writeStatements(elseBranch)
            } else {
                writeBool(false)
            }
        case .whileLoop(let cond, let body):
            writeString("whileLoop")
            writeExpr(cond)
            writeStatements(body)
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            writeString("forRangeLoop")
            writeString(varName)
            writeExpr(start)
            writeExpr(end)
            writeBool(isInclusive)
            writeStatements(body)
        case .breakStmt:
            writeString("breakStmt")
        case .continueStmt:
            writeString("continueStmt")
        case .funcDecl(let visibility, let annotations, let isComptime, let name, let params, let returnType, let body):
            writeString("funcDecl")
            writeStable(visibility)
            writeStable(annotations)
            writeBool(isComptime)
            writeString(name)
            writeInt(params.count)
            for param in params { writeParam(param) }
            writeType(returnType)
            writeStatements(body)
        case .returnStmt(let expr):
            writeString("returnStmt")
            if let expr {
                writeBool(true)
                writeExpr(expr)
            } else {
                writeBool(false)
            }
        case .block(let body):
            writeString("block")
            writeStatements(body)
        case .structDecl(let visibility, let isLocal, let name, let fields, let deinitBody):
            writeString("structDecl")
            writeStable(visibility)
            writeBool(isLocal)
            writeString(name)
            writeInt(fields.count)
            for field in fields {
                writeString(field.name)
                writeType(field.type)
            }
            if let deinitBody {
                writeBool(true)
                writeStatements(deinitBody)
            } else {
                writeBool(false)
            }
        case .unionDecl(let visibility, let annotations, let name, let variants, let methods):
            writeString("unionDecl")
            writeStable(visibility)
            writeStable(annotations)
            writeString(name)
            writeInt(variants.count)
            for variant in variants {
                writeString(variant.name)
                writeInt(variant.fields.count)
                for field in variant.fields {
                    writeString(field.name)
                    writeType(field.type)
                }
            }
            writeInt(methods.count)
            for method in methods { writeMethod(method) }
        case .matchStmt(let subject, let arms):
            writeString("matchStmt")
            writeExpr(subject)
            writeInt(arms.count)
            for arm in arms {
                writeString("arm")
                writeStable(arm.pattern)
                if let guardExpr = arm.guardExpr {
                    writeBool(true)
                    writeExpr(guardExpr)
                } else {
                    writeBool(false)
                }
                writeStatements(arm.body)
                writeTypeMap(arm.borrowedBindings)
            }
        case .objectDecl(
            let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
            let name, let fields, let initializer, let deinitDecl, let methods
        ):
            writeString("objectDecl")
            writeStable(visibility)
            writeStable(annotations)
            writeBool(isSynchronized)
            writeBool(isIsolated)
            writeBool(isLocal)
            writeString(name)
            writeInt(fields.count)
            for field in fields {
                writeString(field.name)
                writeStable(field.visibility)
                writeBool(field.isMutable)
                writeType(field.type)
                if let defaultValue = field.defaultValue {
                    writeBool(true)
                    writeExpr(defaultValue)
                } else {
                    writeBool(false)
                }
            }
            if let initializer {
                writeBool(true)
                writeString("init")
                writeStable(initializer.visibility)
                writeStable(initializer.annotations)
                writeInt(initializer.params.count)
                for param in initializer.params { writeParam(param) }
                writeStatements(initializer.body)
            } else {
                writeBool(false)
            }
            if let deinitDecl {
                writeBool(true)
                writeString("deinit")
                writeStable(deinitDecl.annotations)
                writeStatements(deinitDecl.body)
            } else {
                writeBool(false)
            }
            writeInt(methods.count)
            for method in methods { writeMethod(method) }
        case .comptimeBlock(let body):
            writeString("comptimeBlock")
            writeStatements(body)
        case .expr(let expr):
            writeString("expr")
            writeExpr(expr)
        }
    }

    mutating func writeExpr(_ expr: LoweredExpr) {
        writeString("expr")
        writeOptionalType(typeTable?[expr.id])
        writeExprKind(expr.kind)
    }

    mutating func writeArgs(_ args: [LoweredCallArg]) {
        writeInt(args.count)
        for arg in args {
            if let label = arg.label {
                writeBool(true)
                writeString(label)
            } else {
                writeBool(false)
            }
            writeArgMarker(arg.marker)
            writeBool(arg.isDefault)
            writeExpr(arg.expr)
        }
    }

    mutating func writeExprKind(_ kind: LoweredExprKind) {
        switch kind {
        case .intLiteral(let value): writeString("intLiteral"); writeString(value)
        case .floatLiteral(let value): writeString("floatLiteral"); writeString(value)
        case .int8(let value): writeString("int8"); writeInt(Int(value))
        case .int16(let value): writeString("int16"); writeInt(Int(value))
        case .int32(let value): writeString("int32"); writeInt(Int(value))
        case .int64(let value): writeString("int64"); writeString(String(value))
        case .uint8(let value): writeString("uint8"); writeInt(Int(value))
        case .uint16(let value): writeString("uint16"); writeInt(Int(value))
        case .uint32(let value): writeString("uint32"); writeString(String(value))
        case .uint64(let value): writeString("uint64"); writeString(String(value))
        case .float32(let value): writeString("float32"); writeString(String(value.bitPattern))
        case .float64(let value): writeString("float64"); writeString(String(value.bitPattern))
        case .numericConvert(let target, let expr):
            writeString("numericConvert")
            writeType(target)
            writeExpr(expr)
        case .string(let value): writeString("string"); writeString(value)
        case .boolean(let value): writeString("boolean"); writeBool(value)
        case .variable(let name): writeString("variable"); writeString(name)
        case .selfRef: writeString("selfRef")
        case .unary(let op, let expr):
            writeString("unary")
            writeUnaryOp(op)
            writeExpr(expr)
        case .binary(let op, let lhs, let rhs):
            writeString("binary")
            writeString(op.symbol)
            writeExpr(lhs)
            writeExpr(rhs)
        case .call(let name, let args):
            writeString("call")
            writeString(name)
            writeArgs(args)
        case .memberAccess(let target, let member):
            writeString("memberAccess")
            writeExpr(target)
            writeString(member)
        case .methodCall(let target, let method, let args):
            writeString("methodCall")
            writeExpr(target)
            writeString(method)
            writeArgs(args)
        case .callValue(let callee, let args):
            writeString("callValue")
            writeExpr(callee)
            writeArgs(args)
        case .functionRef(let name): writeString("functionRef"); writeString(name)
        case .methodReference(let key): writeString("methodReference"); writeString(key)
        case .constructUnion(let typeName, let variant, let args):
            writeString("constructUnion")
            writeString(typeName)
            writeString(variant)
            writeArgs(args)
        case .intrinsicCall(let name, let typeArgs, let args):
            writeString("intrinsicCall")
            writeString(name)
            writeInt(typeArgs.count)
            for type in typeArgs { writeType(type) }
            writeInt(args.count)
            for arg in args { writeExpr(arg) }
        case .constructBuffer(let elements, let capacity):
            writeString("constructBuffer")
            writeInt(elements.count)
            for element in elements { writeExpr(element) }
            writeInt(capacity)
        case .constructObjectDirect(let typeName, let fields):
            writeString("constructObjectDirect")
            writeString(typeName)
            writeInt(fields.count)
            for field in fields {
                writeString(field.name)
                writeExpr(field.expr)
            }
        case .constructTuple(let type, let elements):
            writeString("constructTuple")
            writeType(type)
            writeInt(elements.count)
            for element in elements { writeExpr(element) }
        case .comptimeExpr(let inner):
            writeString("comptimeExpr")
            writeExpr(inner)
        case .compileError(let msg):
            writeString("compileError")
            writeExpr(msg)
        case .reflectCall(let method, let targetType, let args):
            writeString("reflectCall")
            writeString(method)
            writeOptionalType(targetType)
            writeInt(args.count)
            for arg in args { writeExpr(arg) }
        case .take(let inner):
            writeString("take")
            writeExpr(inner)
        case .mutBorrow(let inner):
            writeString("mutBorrow")
            writeExpr(inner)
        case .allocPointer(let kind, let value):
            writeString("allocPointer")
            writeStable(kind)
            writeExpr(value)
        case .convertPointer(let kind, let expr):
            writeString("convertPointer")
            writeStable(kind)
            writeExpr(expr)
        case .createInvocation(let functionName, let args, let movedVars, let defaultArgIndices):
            writeString("createInvocation")
            writeString(functionName)
            writeInt(args.count)
            for arg in args { writeExpr(arg) }
            writeStable(movedVars)
            writeInt(defaultArgIndices.count)
            for idx in defaultArgIndices { writeInt(idx) }
        case .tryExpr(let inner, let targetResultType):
            writeString("tryExpr")
            writeExpr(inner)
            if let targetResultType {
                writeBool(true)
                writeString(targetResultType)
            } else {
                writeBool(false)
            }
        case .loweredClosure(let name, let annotations, let captures, let params, let returnType, let body):
            writeString("loweredClosure")
            writeString(name)
            writeStable(annotations)
            writeInt(captures.count)
            for capture in captures {
                writeString(capture.name)
                writeType(capture.type)
                writeExpr(capture.initExpr)
                writeBool(capture.isOwnedMove)
            }
            writeInt(params.count)
            for param in params { writeParam(param) }
            writeType(returnType)
            writeStatements(body)
        case .optionalTake(let target, let unionType):
            writeString("optionalTake")
            writeExpr(target)
            writeType(unionType)
        }
    }

    let typeTable: CheckedExprTypeTable?
}

extension LilaLoweredDeclarationFingerprint {
    static func hashStatement(_ stmt: LoweredStmt, exprTypes: CheckedExprTypeTable? = nil) -> String {
        var hasher = LilaSHA256Hasher()
        hasher.update("lowered-decl-v2\0")
        var writer = LilaLoweredDeclarationHasher(hasher: hasher, typeTable: exprTypes)
        writer.writeStatement(stmt)
        hasher = writer.hasher
        return hasher.finalizeHex()
    }
}
