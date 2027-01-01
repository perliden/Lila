// LilaLoweredProgramCacheDTO.swift
//
// Dedicated persisted DTOs for strictly lowered programs and checked program
// snapshots. Lowered AST types are intentionally not Codable themselves; this
// explicit wire format is versioned through `LilaCacheDTOFormat`.

import Foundation

struct LilaCacheLoweredCallArgDTO: Codable, Equatable, Hashable, Sendable {
    let label: String?
    let marker: LilaCacheLilaArgMarkerDTO
    let expr: LilaCacheLoweredExprDTO
    let isDefault: Bool
}

struct LilaCacheLoweredFieldInitDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let expr: LilaCacheLoweredExprDTO
}

struct LilaCacheLoweredClosureCaptureDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let initExpr: LilaCacheLoweredExprDTO
    let isOwnedMove: Bool
    let isMutable: Bool
}

struct LilaCacheLoweredMatchArmDTO: Codable, Equatable, Hashable, Sendable {
    let pattern: LilaCacheLilaPatternDTO
    let guardExpr: LilaCacheLoweredExprDTO?
    let body: [LilaCacheLoweredStmtDTO]
    let borrowedBindings: [String: LilaCacheLilaTypeDTO]
}

struct LilaCacheLoweredObjectFieldDTO: Codable, Equatable, Hashable, Sendable {
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutable: Bool
    let name: String
    let type: LilaCacheLilaTypeDTO
    let defaultValue: LilaCacheLoweredExprDTO?
    let docComment: String?
}

struct LilaCacheLoweredObjectInitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let params: [LilaCacheLilaParamDTO]
    let body: [LilaCacheLoweredStmtDTO]
    let docComment: String?
}

struct LilaCacheLoweredObjectDeinitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let body: [LilaCacheLoweredStmtDTO]
}

struct LilaCacheLoweredObjectMethodDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutating: Bool
    let isConsuming: Bool
    let isStatic: Bool
    let isStaticConstant: Bool
    let name: String
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let body: [LilaCacheLoweredStmtDTO]
    let docComment: String?
}

struct LilaCacheLoweredExprDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let kind: LilaCacheLoweredExprKindDTO
}

indirect enum LilaCacheLoweredExprKindDTO: Codable, Equatable, Hashable, Sendable {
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
    case numericConvert(target: LilaCacheLilaTypeDTO, expr: LilaCacheLoweredExprDTO)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaCacheLilaUnaryOpDTO, expr: LilaCacheLoweredExprDTO)
    case binary(op: LilaCacheLilaBinaryOpDTO, lhs: LilaCacheLoweredExprDTO, rhs: LilaCacheLoweredExprDTO)
    case call(name: String, args: [LilaCacheLoweredCallArgDTO])
    case memberAccess(target: LilaCacheLoweredExprDTO, member: String)
    case methodCall(target: LilaCacheLoweredExprDTO, method: String, args: [LilaCacheLoweredCallArgDTO])
    case callValue(callee: LilaCacheLoweredExprDTO, args: [LilaCacheLoweredCallArgDTO])
    case functionRef(String)
    case methodReference(String)
    case constructUnion(typeName: String, variant: String, args: [LilaCacheLoweredCallArgDTO])
    case intrinsicCall(name: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLoweredExprDTO])
    case constructBuffer(elements: [LilaCacheLoweredExprDTO], capacity: Int)
    case constructObjectDirect(typeName: String, fields: [LilaCacheLoweredFieldInitDTO])
    case constructTuple(type: LilaCacheLilaTypeDTO, elements: [LilaCacheLoweredExprDTO])
    case comptimeExpr(LilaCacheLoweredExprDTO)
    case compileError(LilaCacheLoweredExprDTO)
    case reflectCall(method: String, targetType: LilaCacheLilaTypeDTO?, args: [LilaCacheLoweredExprDTO])
    case take(LilaCacheLoweredExprDTO)
    case mutBorrow(LilaCacheLoweredExprDTO)
    case allocPointer(kind: LilaCacheLilaPointerKindDTO, value: LilaCacheLoweredExprDTO)
    case convertPointer(kind: LilaCacheLilaPointerKindDTO, expr: LilaCacheLoweredExprDTO)
    case createInvocation(
        functionName: String,
        args: [LilaCacheLoweredExprDTO],
        movedVars: [LilaCacheLilaMovedArgInfoDTO],
        defaultArgIndices: [Int]
    )
    case tryExpr(LilaCacheLoweredExprDTO, targetResultType: String?)
    case loweredClosure(
        name: String,
        annotations: LilaCacheLilaAnnotationsDTO,
        captures: [LilaCacheLoweredClosureCaptureDTO],
        params: [LilaCacheLilaParamDTO],
        returnType: LilaCacheLilaTypeDTO,
        body: [LilaCacheLoweredStmtDTO]
    )
    case optionalTake(target: LilaCacheLoweredExprDTO, unionType: LilaCacheLilaTypeDTO)
}

indirect enum LilaCacheLoweredStmtDTO: Codable, Equatable, Hashable, Sendable {
    case letDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, type: LilaCacheLilaTypeDTO, value: LilaCacheLoweredExprDTO)
    case letDestructure(
        visibility: LilaCacheLilaVisibilityDTO,
        pattern: LilaCacheLilaPatternDTO,
        type: LilaCacheLilaTypeDTO,
        value: LilaCacheLoweredExprDTO,
        bindingTypes: [String: LilaCacheLilaTypeDTO]
    )
    case varDecl(name: String, type: LilaCacheLilaTypeDTO, value: LilaCacheLoweredExprDTO)
    case assignment(name: String, value: LilaCacheLoweredExprDTO)
    case memberAssignment(target: LilaCacheLoweredExprDTO, member: String, value: LilaCacheLoweredExprDTO)
    case ifElse(cond: LilaCacheLoweredExprDTO, thenBranch: [LilaCacheLoweredStmtDTO], elseBranch: [LilaCacheLoweredStmtDTO]?)
    case whileLoop(cond: LilaCacheLoweredExprDTO, body: [LilaCacheLoweredStmtDTO])
    case forRangeLoop(varName: String, start: LilaCacheLoweredExprDTO, end: LilaCacheLoweredExprDTO, isInclusive: Bool, body: [LilaCacheLoweredStmtDTO])
    case breakStmt
    case continueStmt
    case funcDecl(
        visibility: LilaCacheLilaVisibilityDTO,
        annotations: LilaCacheLilaAnnotationsDTO,
        isComptime: Bool,
        name: String,
        params: [LilaCacheLilaParamDTO],
        returnType: LilaCacheLilaTypeDTO,
        body: [LilaCacheLoweredStmtDTO]
    )
    case returnStmt(LilaCacheLoweredExprDTO?)
    case block([LilaCacheLoweredStmtDTO])
    case structDecl(
        visibility: LilaCacheLilaVisibilityDTO,
        isLocal: Bool,
        name: String,
        fields: [LilaCacheLilaStructFieldDTO],
        deinitBody: [LilaCacheLoweredStmtDTO]?
    )
    case unionDecl(
        visibility: LilaCacheLilaVisibilityDTO,
        annotations: LilaCacheLilaAnnotationsDTO,
        name: String,
        variants: [LilaCacheLilaUnionVariantDTO],
        methods: [LilaCacheLoweredObjectMethodDTO]
    )
    case matchStmt(subject: LilaCacheLoweredExprDTO, arms: [LilaCacheLoweredMatchArmDTO])
    case objectDecl(
        visibility: LilaCacheLilaVisibilityDTO,
        annotations: LilaCacheLilaAnnotationsDTO,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        name: String,
        fields: [LilaCacheLoweredObjectFieldDTO],
        initializer: LilaCacheLoweredObjectInitDTO?,
        deinitDecl: LilaCacheLoweredObjectDeinitDTO?,
        methods: [LilaCacheLoweredObjectMethodDTO]
    )
    case comptimeBlock([LilaCacheLoweredStmtDTO])
    case expr(LilaCacheLoweredExprDTO)
}

struct LilaCacheLoweredStatementOriginDTO: Codable, Equatable, Hashable, Sendable {
    let name: String?
    let kind: String
    let isStdlib: Bool
    let isStdlibSpecialization: Bool
}

struct LilaCacheCheckedExprTypeTableDTO: Codable, Equatable, Hashable, Sendable {
    let types: [Int: LilaCacheLilaTypeDTO]
    let maxID: Int
}

struct LilaCacheCheckedExprSpanTableDTO: Codable, Equatable, Hashable, Sendable {
    let spans: [Int: LilaCacheSourceSpanDTO]
    let maxID: Int
}

struct LilaCacheLoweredCallableStructTargetDTO: Codable, Equatable, Hashable, Sendable {
    let funcName: String
    let takesSelf: Bool
    let tier: CallableTier
}

struct LilaCacheLoweredProgramDTO: Codable, Equatable, Hashable, Sendable {
    let statements: [LilaCacheLoweredStmtDTO]
    let exprTypes: LilaCacheCheckedExprTypeTableDTO
    let exprSpans: LilaCacheCheckedExprSpanTableDTO
    let mainName: String?
    let mainReturnType: LilaCacheLilaTypeDTO
    let cacheKey: String?
    let cacheIdentity: String?
    let declarationOrigins: [LilaCacheLoweredStatementOriginDTO]
    let stdlibSnapshotID: String
    let buildKey: String
    let callableStructTargets: [String: LilaCacheLoweredCallableStructTargetDTO]
}

struct LilaCacheCheckedProgramDTO: Codable, Equatable, Hashable, Sendable {
    let lowered: LilaCacheLoweredProgramDTO
    let statements: [LilaCacheLilaStmtDTO]
    let mainName: String?
    let mainReturnType: LilaCacheLilaTypeDTO
    let warnings: [LilaCacheLilaCompileWarningDTO]
}

// MARK: - Model -> DTO

extension LoweredCallArg {
    func toCacheDTO() -> LilaCacheLoweredCallArgDTO {
        LilaCacheLoweredCallArgDTO(
            label: label,
            marker: marker.toCacheDTO(),
            expr: expr.toCacheDTO(),
            isDefault: isDefault
        )
    }
}

extension LoweredFieldInit {
    func toCacheDTO() -> LilaCacheLoweredFieldInitDTO {
        LilaCacheLoweredFieldInitDTO(name: name, expr: expr.toCacheDTO())
    }
}

extension LoweredClosureCapture {
    func toCacheDTO() -> LilaCacheLoweredClosureCaptureDTO {
        LilaCacheLoweredClosureCaptureDTO(
            name: name,
            type: type.toCacheDTO(),
            initExpr: initExpr.toCacheDTO(),
            isOwnedMove: isOwnedMove,
            isMutable: isMutable
        )
    }
}

extension LoweredMatchArm {
    func toCacheDTO() -> LilaCacheLoweredMatchArmDTO {
        LilaCacheLoweredMatchArmDTO(
            pattern: pattern.toCacheDTO(),
            guardExpr: guardExpr?.toCacheDTO(),
            body: body.map { $0.toCacheDTO() },
            borrowedBindings: borrowedBindings.mapValues { $0.toCacheDTO() }
        )
    }
}

extension LoweredObjectField {
    func toCacheDTO() -> LilaCacheLoweredObjectFieldDTO {
        LilaCacheLoweredObjectFieldDTO(
            visibility: visibility.toCacheDTO(),
            isMutable: isMutable,
            name: name,
            type: type.toCacheDTO(),
            defaultValue: defaultValue?.toCacheDTO(),
            docComment: docComment
        )
    }
}

extension LoweredObjectInit {
    func toCacheDTO() -> LilaCacheLoweredObjectInitDTO {
        LilaCacheLoweredObjectInitDTO(
            annotations: annotations.toCacheDTO(),
            visibility: visibility.toCacheDTO(),
            params: params.map { $0.toCacheDTO() },
            body: body.map { $0.toCacheDTO() },
            docComment: docComment
        )
    }
}

extension LoweredObjectDeinit {
    func toCacheDTO() -> LilaCacheLoweredObjectDeinitDTO {
        LilaCacheLoweredObjectDeinitDTO(
            annotations: annotations.toCacheDTO(),
            body: body.map { $0.toCacheDTO() }
        )
    }
}

extension LoweredObjectMethod {
    func toCacheDTO() -> LilaCacheLoweredObjectMethodDTO {
        LilaCacheLoweredObjectMethodDTO(
            annotations: annotations.toCacheDTO(),
            visibility: visibility.toCacheDTO(),
            isMutating: isMutating,
            isConsuming: isConsuming,
            isStatic: isStatic,
            isStaticConstant: isStaticConstant,
            name: name,
            params: params.map { $0.toCacheDTO() },
            returnType: returnType.toCacheDTO(),
            body: body.map { $0.toCacheDTO() },
            docComment: docComment
        )
    }
}

extension LoweredExpr {
    func toCacheDTO() -> LilaCacheLoweredExprDTO {
        LilaCacheLoweredExprDTO(id: id.rawValue, kind: kind.toCacheDTO())
    }
}

extension LoweredExprKind {
    func toCacheDTO() -> LilaCacheLoweredExprKindDTO {
        switch self {
        case .intLiteral(let value): return .intLiteral(value)
        case .floatLiteral(let value): return .floatLiteral(value)
        case .int8(let value): return .int8(value)
        case .int16(let value): return .int16(value)
        case .int32(let value): return .int32(value)
        case .int64(let value): return .int64(value)
        case .uint8(let value): return .uint8(value)
        case .uint16(let value): return .uint16(value)
        case .uint32(let value): return .uint32(value)
        case .uint64(let value): return .uint64(value)
        case .float32(let value): return .float32(value)
        case .float64(let value): return .float64(value)
        case .numericConvert(let target, let expr):
            return .numericConvert(target: target.toCacheDTO(), expr: expr.toCacheDTO())
        case .string(let value): return .string(value)
        case .boolean(let value): return .boolean(value)
        case .variable(let name): return .variable(name)
        case .selfRef: return .selfRef
        case .unary(let op, let expr):
            return .unary(op: op.toCacheDTO(), expr: expr.toCacheDTO())
        case .binary(let op, let lhs, let rhs):
            return .binary(op: op.toCacheDTO(), lhs: lhs.toCacheDTO(), rhs: rhs.toCacheDTO())
        case .call(let name, let args):
            return .call(name: name, args: args.map { $0.toCacheDTO() })
        case .memberAccess(let target, let member):
            return .memberAccess(target: target.toCacheDTO(), member: member)
        case .methodCall(let target, let method, let args):
            return .methodCall(target: target.toCacheDTO(), method: method, args: args.map { $0.toCacheDTO() })
        case .callValue(let callee, let args):
            return .callValue(callee: callee.toCacheDTO(), args: args.map { $0.toCacheDTO() })
        case .functionRef(let name): return .functionRef(name)
        case .methodReference(let key): return .methodReference(key)
        case .constructUnion(let typeName, let variant, let args):
            return .constructUnion(typeName: typeName, variant: variant, args: args.map { $0.toCacheDTO() })
        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: typeArgs.map { $0.toCacheDTO() },
                args: args.map { $0.toCacheDTO() }
            )
        case .constructBuffer(let elements, let capacity):
            return .constructBuffer(elements: elements.map { $0.toCacheDTO() }, capacity: capacity)
        case .constructObjectDirect(let typeName, let fields):
            return .constructObjectDirect(typeName: typeName, fields: fields.map { $0.toCacheDTO() })
        case .constructTuple(let type, let elements):
            return .constructTuple(type: type.toCacheDTO(), elements: elements.map { $0.toCacheDTO() })
        case .comptimeExpr(let inner): return .comptimeExpr(inner.toCacheDTO())
        case .compileError(let message): return .compileError(message.toCacheDTO())
        case .reflectCall(let method, let targetType, let args):
            return .reflectCall(
                method: method,
                targetType: targetType?.toCacheDTO(),
                args: args.map { $0.toCacheDTO() }
            )
        case .take(let inner): return .take(inner.toCacheDTO())
        case .mutBorrow(let inner): return .mutBorrow(inner.toCacheDTO())
        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind.toCacheDTO(), value: value.toCacheDTO())
        case .convertPointer(let kind, let expr):
            return .convertPointer(kind: kind.toCacheDTO(), expr: expr.toCacheDTO())
        case .createInvocation(let functionName, let args, let movedVars, let defaultArgIndices):
            return .createInvocation(
                functionName: functionName,
                args: args.map { $0.toCacheDTO() },
                movedVars: movedVars.map { $0.toCacheDTO() },
                defaultArgIndices: defaultArgIndices
            )
        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(inner.toCacheDTO(), targetResultType: targetResultType)
        case .loweredClosure(let name, let annotations, let captures, let params, let returnType, let body):
            return .loweredClosure(
                name: name,
                annotations: annotations.toCacheDTO(),
                captures: captures.map { $0.toCacheDTO() },
                params: params.map { $0.toCacheDTO() },
                returnType: returnType.toCacheDTO(),
                body: body.map { $0.toCacheDTO() }
            )
        case .optionalTake(let target, let unionType):
            return .optionalTake(target: target.toCacheDTO(), unionType: unionType.toCacheDTO())
        }
    }
}

extension LoweredStmt {
    func toCacheDTO() -> LilaCacheLoweredStmtDTO {
        switch self {
        case .letDecl(let visibility, let name, let type, let value):
            return .letDecl(
                visibility: visibility.toCacheDTO(),
                name: name,
                type: type.toCacheDTO(),
                value: value.toCacheDTO()
            )
        case .letDestructure(let visibility, let pattern, let type, let value, let bindingTypes):
            return .letDestructure(
                visibility: visibility.toCacheDTO(),
                pattern: pattern.toCacheDTO(),
                type: type.toCacheDTO(),
                value: value.toCacheDTO(),
                bindingTypes: bindingTypes.mapValues { $0.toCacheDTO() }
            )
        case .varDecl(let name, let type, let value):
            return .varDecl(name: name, type: type.toCacheDTO(), value: value.toCacheDTO())
        case .assignment(let name, let value):
            return .assignment(name: name, value: value.toCacheDTO())
        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: target.toCacheDTO(),
                member: member,
                value: value.toCacheDTO()
            )
        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: cond.toCacheDTO(),
                thenBranch: thenBranch.map { $0.toCacheDTO() },
                elseBranch: elseBranch?.map { $0.toCacheDTO() }
            )
        case .whileLoop(let cond, let body):
            return .whileLoop(cond: cond.toCacheDTO(), body: body.map { $0.toCacheDTO() })
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return .forRangeLoop(
                varName: varName,
                start: start.toCacheDTO(),
                end: end.toCacheDTO(),
                isInclusive: isInclusive,
                body: body.map { $0.toCacheDTO() }
            )
        case .breakStmt: return .breakStmt
        case .continueStmt: return .continueStmt
        case .funcDecl(let visibility, let annotations, let isComptime, let name, let params, let returnType, let body):
            return .funcDecl(
                visibility: visibility.toCacheDTO(),
                annotations: annotations.toCacheDTO(),
                isComptime: isComptime,
                name: name,
                params: params.map { $0.toCacheDTO() },
                returnType: returnType.toCacheDTO(),
                body: body.map { $0.toCacheDTO() }
            )
        case .returnStmt(let expr):
            return .returnStmt(expr?.toCacheDTO())
        case .block(let body):
            return .block(body.map { $0.toCacheDTO() })
        case .structDecl(let visibility, let isLocal, let name, let fields, let deinitBody):
            return .structDecl(
                visibility: visibility.toCacheDTO(),
                isLocal: isLocal,
                name: name,
                fields: fields.map { $0.toCacheDTO() },
                deinitBody: deinitBody?.map { $0.toCacheDTO() }
            )
        case .unionDecl(let visibility, let annotations, let name, let variants, let methods):
            return .unionDecl(
                visibility: visibility.toCacheDTO(),
                annotations: annotations.toCacheDTO(),
                name: name,
                variants: variants.map { $0.toCacheDTO() },
                methods: methods.map { $0.toCacheDTO() }
            )
        case .matchStmt(let subject, let arms):
            return .matchStmt(subject: subject.toCacheDTO(), arms: arms.map { $0.toCacheDTO() })
        case .objectDecl(
            let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
            let name, let fields, let initializer, let deinitDecl, let methods
        ):
            return .objectDecl(
                visibility: visibility.toCacheDTO(),
                annotations: annotations.toCacheDTO(),
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                fields: fields.map { $0.toCacheDTO() },
                initializer: initializer?.toCacheDTO(),
                deinitDecl: deinitDecl?.toCacheDTO(),
                methods: methods.map { $0.toCacheDTO() }
            )
        case .comptimeBlock(let body):
            return .comptimeBlock(body.map { $0.toCacheDTO() })
        case .expr(let expr):
            return .expr(expr.toCacheDTO())
        }
    }
}

extension LilaLoweredStatementOrigin {
    func toCacheDTO() -> LilaCacheLoweredStatementOriginDTO {
        LilaCacheLoweredStatementOriginDTO(
            name: name,
            kind: kind,
            isStdlib: isStdlib,
            isStdlibSpecialization: isStdlibSpecialization
        )
    }
}

extension CheckedExprTypeTable {
    func toCacheDTO() -> LilaCacheCheckedExprTypeTableDTO {
        LilaCacheCheckedExprTypeTableDTO(
            types: Dictionary(uniqueKeysWithValues: types.map { ($0.key.rawValue, $0.value.toCacheDTO()) }),
            maxID: maxID
        )
    }
}

extension CheckedExprSpanTable {
    func toCacheDTO() -> LilaCacheCheckedExprSpanTableDTO {
        LilaCacheCheckedExprSpanTableDTO(
            spans: Dictionary(uniqueKeysWithValues: spans.map { ($0.key.rawValue, $0.value.toCacheDTO()) }),
            maxID: maxID
        )
    }
}

extension LoweredProgram {
    func toCacheDTO() -> LilaCacheLoweredProgramDTO {
        LilaCacheLoweredProgramDTO(
            statements: statements.map { $0.toCacheDTO() },
            exprTypes: exprTypes.toCacheDTO(),
            exprSpans: exprSpans.toCacheDTO(),
            mainName: mainName,
            mainReturnType: mainReturnType.toCacheDTO(),
            cacheKey: cacheKey,
            cacheIdentity: cacheIdentity,
            declarationOrigins: declarationOrigins.map { $0.toCacheDTO() },
            stdlibSnapshotID: stdlibSnapshotID,
            buildKey: buildKey,
            callableStructTargets: callableStructTargets.mapValues {
                LilaCacheLoweredCallableStructTargetDTO(funcName: $0.funcName, takesSelf: $0.takesSelf, tier: $0.tier)
            }
        )
    }
}

extension LilaTypeChecker.CheckedProgram {
    func toCacheDTO() -> LilaCacheCheckedProgramDTO {
        LilaCacheCheckedProgramDTO(
            lowered: lowered.toCacheDTO(),
            statements: statements.map { $0.toCacheDTO() },
            mainName: mainName,
            mainReturnType: mainReturnType.toCacheDTO(),
            warnings: warnings.map { $0.toCacheDTO() }
        )
    }
}

// MARK: - DTO -> Model

extension LilaCacheLoweredCallArgDTO {
    func toModel() -> LoweredCallArg {
        LoweredCallArg(
            label: label,
            marker: marker.toModel(),
            expr: expr.toModel(),
            isDefault: isDefault
        )
    }
}

extension LilaCacheLoweredFieldInitDTO {
    func toModel() -> LoweredFieldInit {
        LoweredFieldInit(name: name, expr: expr.toModel())
    }
}

extension LilaCacheLoweredClosureCaptureDTO {
    func toModel() -> LoweredClosureCapture {
        LoweredClosureCapture(
            name: name,
            type: type.toModel(),
            initExpr: initExpr.toModel(),
            isOwnedMove: isOwnedMove,
            isMutable: isMutable
        )
    }
}

extension LilaCacheLoweredMatchArmDTO {
    func toModel() -> LoweredMatchArm {
        LoweredMatchArm(
            pattern: pattern.toModel(),
            guardExpr: guardExpr?.toModel(),
            body: body.map { $0.toModel() },
            borrowedBindings: borrowedBindings.mapValues { $0.toModel() }
        )
    }
}

extension LilaCacheLoweredObjectFieldDTO {
    func toModel() -> LoweredObjectField {
        LoweredObjectField(
            visibility: visibility.toModel(),
            isMutable: isMutable,
            name: name,
            type: type.toModel(),
            defaultValue: defaultValue?.toModel(),
            docComment: docComment
        )
    }
}

extension LilaCacheLoweredObjectInitDTO {
    func toModel() -> LoweredObjectInit {
        LoweredObjectInit(
            annotations: annotations.toModel(),
            visibility: visibility.toModel(),
            params: params.map { $0.toModel() },
            body: body.map { $0.toModel() },
            docComment: docComment
        )
    }
}

extension LilaCacheLoweredObjectDeinitDTO {
    func toModel() -> LoweredObjectDeinit {
        LoweredObjectDeinit(
            annotations: annotations.toModel(),
            body: body.map { $0.toModel() }
        )
    }
}

extension LilaCacheLoweredObjectMethodDTO {
    func toModel() -> LoweredObjectMethod {
        LoweredObjectMethod(
            annotations: annotations.toModel(),
            visibility: visibility.toModel(),
            isMutating: isMutating,
            isConsuming: isConsuming,
            isStatic: isStatic,
            isStaticConstant: isStaticConstant,
            name: name,
            params: params.map { $0.toModel() },
            returnType: returnType.toModel(),
            body: body.map { $0.toModel() },
            docComment: docComment
        )
    }
}

extension LilaCacheLoweredExprDTO {
    func toModel() -> LoweredExpr {
        LoweredExpr(id: LoweredExprID(id), kind: kind.toModel())
    }
}

extension LilaCacheLoweredExprKindDTO {
    func toModel() -> LoweredExprKind {
        switch self {
        case .intLiteral(let value): return .intLiteral(value)
        case .floatLiteral(let value): return .floatLiteral(value)
        case .int8(let value): return .int8(value)
        case .int16(let value): return .int16(value)
        case .int32(let value): return .int32(value)
        case .int64(let value): return .int64(value)
        case .uint8(let value): return .uint8(value)
        case .uint16(let value): return .uint16(value)
        case .uint32(let value): return .uint32(value)
        case .uint64(let value): return .uint64(value)
        case .float32(let value): return .float32(value)
        case .float64(let value): return .float64(value)
        case .numericConvert(let target, let expr):
            return .numericConvert(target: target.toModel(), expr: expr.toModel())
        case .string(let value): return .string(value)
        case .boolean(let value): return .boolean(value)
        case .variable(let name): return .variable(name)
        case .selfRef: return .selfRef
        case .unary(let op, let expr):
            return .unary(op: op.toModel(), expr: expr.toModel())
        case .binary(let op, let lhs, let rhs):
            return .binary(op: op.toModel(), lhs: lhs.toModel(), rhs: rhs.toModel())
        case .call(let name, let args):
            return .call(name: name, args: args.map { $0.toModel() })
        case .memberAccess(let target, let member):
            return .memberAccess(target: target.toModel(), member: member)
        case .methodCall(let target, let method, let args):
            return .methodCall(target: target.toModel(), method: method, args: args.map { $0.toModel() })
        case .callValue(let callee, let args):
            return .callValue(callee: callee.toModel(), args: args.map { $0.toModel() })
        case .functionRef(let name): return .functionRef(name)
        case .methodReference(let key): return .methodReference(key)
        case .constructUnion(let typeName, let variant, let args):
            return .constructUnion(typeName: typeName, variant: variant, args: args.map { $0.toModel() })
        case .intrinsicCall(let name, let typeArgs, let args):
            return .intrinsicCall(
                name: name,
                typeArgs: typeArgs.map { $0.toModel() },
                args: args.map { $0.toModel() }
            )
        case .constructBuffer(let elements, let capacity):
            return .constructBuffer(elements: elements.map { $0.toModel() }, capacity: capacity)
        case .constructObjectDirect(let typeName, let fields):
            return .constructObjectDirect(typeName: typeName, fields: fields.map { $0.toModel() })
        case .constructTuple(let type, let elements):
            return .constructTuple(type: type.toModel(), elements: elements.map { $0.toModel() })
        case .comptimeExpr(let inner): return .comptimeExpr(inner.toModel())
        case .compileError(let message): return .compileError(message.toModel())
        case .reflectCall(let method, let targetType, let args):
            return .reflectCall(
                method: method,
                targetType: targetType?.toModel(),
                args: args.map { $0.toModel() }
            )
        case .take(let inner): return .take(inner.toModel())
        case .mutBorrow(let inner): return .mutBorrow(inner.toModel())
        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind.toModel(), value: value.toModel())
        case .convertPointer(let kind, let expr):
            return .convertPointer(kind: kind.toModel(), expr: expr.toModel())
        case .createInvocation(let functionName, let args, let movedVars, let defaultArgIndices):
            return .createInvocation(
                functionName: functionName,
                args: args.map { $0.toModel() },
                movedVars: movedVars.map { $0.toModel() },
                defaultArgIndices: defaultArgIndices
            )
        case .tryExpr(let inner, let targetResultType):
            return .tryExpr(inner.toModel(), targetResultType: targetResultType)
        case .loweredClosure(let name, let annotations, let captures, let params, let returnType, let body):
            return .loweredClosure(
                name: name,
                annotations: annotations.toModel(),
                captures: captures.map { $0.toModel() },
                params: params.map { $0.toModel() },
                returnType: returnType.toModel(),
                body: body.map { $0.toModel() }
            )
        case .optionalTake(let target, let unionType):
            return .optionalTake(target: target.toModel(), unionType: unionType.toModel())
        }
    }
}

extension LilaCacheLoweredStmtDTO {
    func toModel() -> LoweredStmt {
        switch self {
        case .letDecl(let visibility, let name, let type, let value):
            return .letDecl(
                visibility: visibility.toModel(),
                name: name,
                type: type.toModel(),
                value: value.toModel()
            )
        case .letDestructure(let visibility, let pattern, let type, let value, let bindingTypes):
            return .letDestructure(
                visibility: visibility.toModel(),
                pattern: pattern.toModel(),
                type: type.toModel(),
                value: value.toModel(),
                bindingTypes: bindingTypes.mapValues { $0.toModel() }
            )
        case .varDecl(let name, let type, let value):
            return .varDecl(name: name, type: type.toModel(), value: value.toModel())
        case .assignment(let name, let value):
            return .assignment(name: name, value: value.toModel())
        case .memberAssignment(let target, let member, let value):
            return .memberAssignment(
                target: target.toModel(),
                member: member,
                value: value.toModel()
            )
        case .ifElse(let cond, let thenBranch, let elseBranch):
            return .ifElse(
                cond: cond.toModel(),
                thenBranch: thenBranch.map { $0.toModel() },
                elseBranch: elseBranch?.map { $0.toModel() }
            )
        case .whileLoop(let cond, let body):
            return .whileLoop(cond: cond.toModel(), body: body.map { $0.toModel() })
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            return .forRangeLoop(
                varName: varName,
                start: start.toModel(),
                end: end.toModel(),
                isInclusive: isInclusive,
                body: body.map { $0.toModel() }
            )
        case .breakStmt: return .breakStmt
        case .continueStmt: return .continueStmt
        case .funcDecl(let visibility, let annotations, let isComptime, let name, let params, let returnType, let body):
            return .funcDecl(
                visibility: visibility.toModel(),
                annotations: annotations.toModel(),
                isComptime: isComptime,
                name: name,
                params: params.map { $0.toModel() },
                returnType: returnType.toModel(),
                body: body.map { $0.toModel() }
            )
        case .returnStmt(let expr):
            return .returnStmt(expr?.toModel())
        case .block(let body):
            return .block(body.map { $0.toModel() })
        case .structDecl(let visibility, let isLocal, let name, let fields, let deinitBody):
            return .structDecl(
                visibility: visibility.toModel(),
                isLocal: isLocal,
                name: name,
                fields: fields.map { $0.toModel() },
                deinitBody: deinitBody?.map { $0.toModel() }
            )
        case .unionDecl(let visibility, let annotations, let name, let variants, let methods):
            return .unionDecl(
                visibility: visibility.toModel(),
                annotations: annotations.toModel(),
                name: name,
                variants: variants.map { $0.toModel() },
                methods: methods.map { $0.toModel() }
            )
        case .matchStmt(let subject, let arms):
            return .matchStmt(subject: subject.toModel(), arms: arms.map { $0.toModel() })
        case .objectDecl(
            let visibility, let annotations, let isSynchronized, let isIsolated, let isLocal,
            let name, let fields, let initializer, let deinitDecl, let methods
        ):
            return .objectDecl(
                visibility: visibility.toModel(),
                annotations: annotations.toModel(),
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: name,
                fields: fields.map { $0.toModel() },
                initializer: initializer?.toModel(),
                deinitDecl: deinitDecl?.toModel(),
                methods: methods.map { $0.toModel() }
            )
        case .comptimeBlock(let body):
            return .comptimeBlock(body.map { $0.toModel() })
        case .expr(let expr):
            return .expr(expr.toModel())
        }
    }
}

extension LilaCacheLoweredStatementOriginDTO {
    func toModel() -> LilaLoweredStatementOrigin {
        LilaLoweredStatementOrigin(
            name: name,
            kind: kind,
            isStdlib: isStdlib,
            isStdlibSpecialization: isStdlibSpecialization
        )
    }
}

extension LilaCacheCheckedExprTypeTableDTO {
    func toModel() -> CheckedExprTypeTable {
        var table = CheckedExprTypeTable()
        for (id, type) in types {
            table.record(type.toModel(), for: LoweredExprID(id))
        }
        return table
    }
}

extension LilaCacheCheckedExprSpanTableDTO {
    func toModel() -> CheckedExprSpanTable {
        var table = CheckedExprSpanTable()
        for (id, span) in spans {
            table.record(span.toModel(), for: LoweredExprID(id))
        }
        return table
    }
}

extension LilaCacheLoweredProgramDTO {
    func toModel() -> LoweredProgram {
        var program = LoweredProgram(
            statements: statements.map { $0.toModel() },
            exprTypes: exprTypes.toModel(),
            exprSpans: exprSpans.toModel(),
            mainName: mainName,
            mainReturnType: mainReturnType.toModel(),
            cacheKey: cacheKey,
            callableStructTargets: callableStructTargets.mapValues {
                LoweredCallableStructTarget(funcName: $0.funcName, takesSelf: $0.takesSelf, tier: $0.tier)
            }
        )
        program.cacheIdentity = cacheIdentity
        program.declarationOrigins = declarationOrigins.map { $0.toModel() }
        program.stdlibSnapshotID = stdlibSnapshotID
        program.buildKey = buildKey
        return program
    }
}

extension LilaCacheCheckedProgramDTO {
    func toModel() -> LilaTypeChecker.CheckedProgram {
        LilaTypeChecker.CheckedProgram(
            lowered: lowered.toModel(),
            statements: statements.map { $0.toModel() },
            mainName: mainName,
            mainReturnType: mainReturnType.toModel(),
            warnings: warnings.map { $0.toModel() }
        )
    }
}
