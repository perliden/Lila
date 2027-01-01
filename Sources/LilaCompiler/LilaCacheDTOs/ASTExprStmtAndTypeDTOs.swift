// ASTExprStmtAndTypeDTOs.swift
//
// AST expression, statement, operator, effect, type, and source span DTOs.

import Foundation

// MARK: - DTO Records

indirect enum LilaCacheLilaExprDTO: Codable, Equatable, Hashable, Sendable {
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
    case numericConvert(target: LilaCacheLilaTypeDTO, expr: LilaCacheLilaExprDTO)
    case string(String)
    case interpolatedString([LilaCacheLilaInterpolatedPartDTO])
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaCacheLilaUnaryOpDTO, expr: LilaCacheLilaExprDTO)
    case binary(op: LilaCacheLilaBinaryOpDTO, lhs: LilaCacheLilaExprDTO, rhs: LilaCacheLilaExprDTO)
    case call(name: String, args: [LilaCacheLilaCallArgDTO])
    case genericCall(name: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaCallArgDTO])
    case memberAccess(target: LilaCacheLilaExprDTO, member: String)
    case methodCall(target: LilaCacheLilaExprDTO, method: String, args: [LilaCacheLilaCallArgDTO])
    case genericMethodCall(target: LilaCacheLilaExprDTO, method: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaCallArgDTO])
    case qualifiedGenericCall(typeName: String, typeArgs: [LilaCacheLilaTypeDTO], method: String, methodTypeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaCallArgDTO])
    case callValue(callee: LilaCacheLilaExprDTO, args: [LilaCacheLilaCallArgDTO])
    case functionRef(String)
    case methodReference(String)
    case qualifiedVariant(typeName: String, typeArgs: [LilaCacheLilaTypeDTO], variant: String, args: [LilaCacheLilaCallArgDTO]?)
    case variantCandidates(unionNames: [String], variant: String, args: [LilaCacheLilaCallArgDTO]?)
    case constructUnion(typeName: String, variant: String, args: [LilaCacheLilaCallArgDTO])
    case tupleLiteral([LilaCacheLilaExprDTO])
    case arrayLiteral([LilaCacheLilaExprDTO])
    case unopenedArrayLiteral([LilaCacheLilaExprDTO])
    case subscriptAccess(target: LilaCacheLilaExprDTO, index: LilaCacheLilaExprDTO)
    case rangeExpr(start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, isInclusive: Bool)
    case rangeSlice(target: LilaCacheLilaExprDTO, start: LilaCacheLilaExprDTO?, end: LilaCacheLilaExprDTO?, isInclusive: Bool)
    case intrinsicCall(name: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaExprDTO])
    case constructBuffer(elements: [LilaCacheLilaExprDTO], capacity: Int)
    case constructObjectDirect(typeName: String, fields: [LilaCacheLilaFieldInitDTO])
    case comptimeExpr(LilaCacheLilaExprDTO)
    case compileError(LilaCacheLilaExprDTO)
    case reflectCall(method: String, targetType: LilaCacheLilaTypeDTO?, args: [LilaCacheLilaExprDTO])
    case take(LilaCacheLilaExprDTO)
    case mutBorrow(LilaCacheLilaExprDTO)
    case allocPointer(kind: LilaCacheLilaPointerKindDTO, value: LilaCacheLilaExprDTO)
    case convertPointer(kind: LilaCacheLilaPointerKindDTO, expr: LilaCacheLilaExprDTO)
    case invocation(LilaCacheLilaExprDTO)
    case createInvocation(functionName: String, args: [LilaCacheLilaExprDTO], movedVars: [LilaCacheLilaMovedArgInfoDTO], defaultArgIndices: [Int])
    case tryExpr(LilaCacheLilaExprDTO, targetResultType: String?)
    case closureExpr(annotations: LilaCacheLilaAnnotationsDTO, captures: [LilaCacheLilaCaptureSpecDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO?, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO])
    case loweredClosure(name: String, annotations: LilaCacheLilaAnnotationsDTO, captures: [LilaCacheLilaLoweredCaptureDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, body: [LilaCacheLilaStmtDTO])
    case optionalTake(target: LilaCacheLilaExprDTO, unionType: LilaCacheLilaTypeDTO)
}

indirect enum LilaCacheLilaInterpolatedPartDTO: Codable, Equatable, Hashable, Sendable {
    case literal(String)
    case expression(expr: LilaCacheLilaExprDTO, isDebug: Bool)
}

struct LilaCacheComptimeIfBranchDTO: Codable, Equatable, Hashable, Sendable {
    let condition: LilaCacheLilaExprDTO
    let body: [LilaCacheLilaStmtDTO]
    let conditionSpan: LilaCacheSourceSpanDTO?
}

struct LilaCacheWherePrefixRewriteDTO: Codable, Equatable, Hashable, Sendable {
    let from: String
    let to: String
}

struct LilaCacheComptimeIfPayloadDTO: Codable, Equatable, Hashable, Sendable {
    let branches: [LilaCacheComptimeIfBranchDTO]
    let elseBranch: [LilaCacheLilaStmtDTO]?
    let stmtSpan: LilaCacheSourceSpanDTO?
    let resolutionContextID: Int?
    let typeSubstitutions: [String: LilaCacheLilaTypeDTO]
    let selfTypeSubstitution: LilaCacheLilaTypeDTO?
    let wherePrefixRewrites: [LilaCacheWherePrefixRewriteDTO]
    let localNominalMonoPrefix: String?
}

struct LilaCacheComptimeMatchPayloadDTO: Codable, Equatable, Hashable, Sendable {
    let subject: LilaCacheLilaExprDTO
    let arms: [LilaCacheLilaMatchArmDTO]
    let stmtSpan: LilaCacheSourceSpanDTO?
    let subjectSpan: LilaCacheSourceSpanDTO?
    let armPatternSpans: [LilaCacheSourceSpanDTO?]
    let armGuardSpans: [LilaCacheSourceSpanDTO?]
    let resolutionContextID: Int?
    let typeSubstitutions: [String: LilaCacheLilaTypeDTO]
    let selfTypeSubstitution: LilaCacheLilaTypeDTO?
    let wherePrefixRewrites: [LilaCacheWherePrefixRewriteDTO]
    let localNominalMonoPrefix: String?
}

indirect enum LilaCacheLilaStmtDTO: Codable, Equatable, Hashable, Sendable {
    case strictnessDirective(LilaCacheLilaStrictnessLevelDTO)
    case documented(doc: String, stmt: LilaCacheLilaStmtDTO)
    case moduleHeader(visibility: LilaCacheLilaVisibilityDTO?, path: [String])
    case moduleDecl(visibility: LilaCacheLilaVisibilityDTO, path: [String], body: [LilaCacheLilaStmtDTO], strictness: LilaCacheLilaStrictnessLevelDTO?)
    case openDecl(isPublic: Bool, path: [String], kind: LilaCacheLilaOpenKindDTO)
    case letDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case letDestructure(visibility: LilaCacheLilaVisibilityDTO, pattern: LilaCacheLilaPatternDTO, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case varDecl(name: String, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case assignment(name: String, value: LilaCacheLilaExprDTO)
    case memberAssignment(target: LilaCacheLilaExprDTO, member: String, value: LilaCacheLilaExprDTO)
    case subscriptAssignment(target: LilaCacheLilaExprDTO, index: LilaCacheLilaExprDTO, value: LilaCacheLilaExprDTO)
    case ifElse(cond: LilaCacheLilaExprDTO, thenBranch: [LilaCacheLilaStmtDTO], elseBranch: [LilaCacheLilaStmtDTO]?, isElseIf: Bool)
    case whileLoop(cond: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forLoop(varName: String, start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forRangeLoop(varName: String, start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, isInclusive: Bool, body: [LilaCacheLilaStmtDTO])
    case forEachLoop(varName: String, mode: LilaCacheLilaForEachModeDTO, collection: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forEachPatternLoop(pattern: LilaCacheLilaPatternDTO, mode: LilaCacheLilaForEachModeDTO, collection: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case breakStmt
    case continueStmt
    case funcDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, isComptime: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case returnStmt(LilaCacheLilaExprDTO?)
    case block([LilaCacheLilaStmtDTO])
    case structDecl(visibility: LilaCacheLilaVisibilityDTO, isLocal: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], fields: [LilaCacheLilaStructFieldDTO], deinitBody: [LilaCacheLilaStmtDTO]?)
    case unionDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], variants: [LilaCacheLilaUnionVariantDTO], associatedTypes: [LilaCacheLilaAssociatedTypeBindingDTO], methods: [LilaCacheLilaObjectMethodDTO], operators: [LilaCacheLilaOperatorDeclDTO])
    case matchStmt(subject: LilaCacheLilaExprDTO, arms: [LilaCacheLilaMatchArmDTO])
    case objectDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, isSynchronized: Bool, isIsolated: Bool, isLocal: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], associatedTypes: [LilaCacheLilaAssociatedTypeBindingDTO], fields: [LilaCacheLilaObjectFieldDTO], initializer: LilaCacheLilaObjectInitDTO?, deinitDecl: LilaCacheLilaObjectDeinitDTO?, methods: [LilaCacheLilaObjectMethodDTO], operators: [LilaCacheLilaOperatorDeclDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case newtypeDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, underlyingType: LilaCacheLilaTypeDTO, conformances: [LilaCacheLilaTypespecRefDTO])
    case aliasDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, target: String)
    case aliasTypeDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, targetType: LilaCacheLilaTypeDTO)
    case genericAliasDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, typeParams: [LilaCacheLilaTypeParamDTO], targetType: LilaCacheLilaTypeDTO)
    case typespecDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, isSealed: Bool, typeParams: [LilaCacheLilaTypeParamDTO], permittedTypes: [String]?, body: LilaCacheLilaTypespecExprDTO?)
    case comptimeBlock([LilaCacheLilaStmtDTO])
    case comptimeIf(LilaCacheComptimeIfPayloadDTO)
    case comptimeMatch(LilaCacheComptimeMatchPayloadDTO)
    case closureDecl(annotations: LilaCacheLilaAnnotationsDTO, name: String, captures: [LilaCacheLilaCaptureSpecDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO?, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case stmtWithWhere(stmt: LilaCacheLilaStmtDTO, whereDecls: [LilaCacheLilaStmtDTO])
    case allowWarnings(allowedWarnings: UInt32, stmt: LilaCacheLilaStmtDTO)
    case expr(LilaCacheLilaExprDTO)
}

indirect enum LilaCacheLilaUnaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case negate
    case not
    case bitNot
}

indirect enum LilaCacheLilaBinaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case logicalAnd
    case logicalOr
    case logicalXor
    case bitAnd
    case bitOr
    case bitXor
    case shl
    case shr
}

indirect enum LilaCacheLilaOperatorSymbolDTO: Codable, Equatable, Hashable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case not
    case bitAnd
    case bitOr
    case bitXor
    case bitNot
    case shl
    case shr
}

indirect enum LilaCacheLilaEffectDTO: Codable, Equatable, Hashable, Sendable {
    case outside
    case io
    case ioConsole
    case ioFileSystem
    case ioNetwork
    case environment
    case time
    case random
    case concurrency
    case channels
    case channelsSend
    case channelsRecv
    case threads
    case sync
    case syncRead
    case syncWrite
    case blocking
    case globals
    case globalsRead
    case globalsWrite
}

struct LilaCacheLilaEffectSetDTO: Codable, Equatable, Hashable, Sendable {
    let rawValue: UInt16
}

struct LilaCacheLilaLifetimeSourceDTO: Codable, Equatable, Hashable, Sendable {
    let isMutable: Bool
    let isCopy: Bool
    let isImmortal: Bool
    let paramName: String
}

struct LilaCacheLilaAnnotationsDTO: Codable, Equatable, Hashable, Sendable {
    let sideEffects: LilaCacheLilaEffectSetDTO?
    let rawSideEffectTokens: [LilaCacheLilaEffectDTO]?
    let forbiddenSideEffectTokens: [LilaCacheLilaEffectDTO]?
    let duplicateTierTokens: [String]
    let adaptsEffects: Bool
    let adaptsCount: Int
    let lifetime: [LilaCacheLilaLifetimeSourceDTO]?
    let rawNames: [String]
    let allowedWarnings: UInt32
}

indirect enum LilaCacheLilaStrictnessLevelDTO: Codable, Equatable, Hashable, Sendable {
    case easy
    case moderate
    case laborious
}

indirect enum LilaCacheLilaReflectTypeDTO: Codable, Equatable, Hashable, Sendable {
    case fieldInfo
    case variantInfo
    case paramInfo
    case typeInfo
}

indirect enum LilaCacheLilaPointerKindDTO: Codable, Equatable, Hashable, Sendable {
    case single(isMutable: Bool)
    case multiple(isMutable: Bool)
    case sync(isMutable: Bool)
    case local(isMutable: Bool)
}

indirect enum LilaCacheLilaTypeDTO: Codable, Equatable, Hashable, Sendable {
    case int8
    case int16
    case int32
    case int64
    case uint8
    case uint16
    case uint32
    case uint64
    case float32
    case float64
    case string
    case bool
    case void
    case selfType
    case custom(String)
    case generic(name: String, args: [LilaCacheLilaTypeDTO])
    case buffer(LilaCacheLilaTypeDTO)
    case moveRoot(LilaCacheLilaTypeDTO)
    case channelHandle(LilaCacheLilaTypeDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheLilaPointerKindDTO, LilaCacheLilaTypeDTO)
    case associated(base: LilaCacheLilaTypeDTO, member: String)
    case tuple([LilaCacheLilaTypeDTO])
    case function(params: [LilaCacheLilaFunctionParamDTO], returnType: LilaCacheLilaTypeDTO, effects: LilaCacheLilaEffectSetDTO)
    case erasedClosure(params: [LilaCacheLilaFunctionParamDTO], returnType: LilaCacheLilaTypeDTO, effects: LilaCacheLilaEffectSetDTO)
    case invocation(returnType: LilaCacheLilaTypeDTO, effects: LilaCacheLilaEffectSetDTO)
    case threadHandle(returnType: LilaCacheLilaTypeDTO)
    case constant(LilaCacheLilaConstValueDTO)
    case reflectDescriptor(LilaCacheLilaReflectTypeDTO)
    case localComposite(LilaCacheLilaTypeDTO)
    case inferred
}

struct LilaCacheLilaFunctionParamDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCacheLilaTypeDTO
    let isTake: Bool
}

indirect enum LilaCacheLilaConstValueDTO: Codable, Equatable, Hashable, Sendable {
    case int(Int64)
    case bool(Bool)
    case string(String)
    case function(String)
}

struct LilaCacheSourceSpanDTO: Codable, Equatable, Hashable, Sendable {
    let file: String?
    let line: Int
    let column: Int
    let length: Int
    let endLine: Int
    let endColumn: Int
    let utf8Offset: Int
}

// MARK: - Mapping Codecs

extension LilaExpr {
    func toCacheDTO() -> LilaCacheLilaExprDTO {
        switch self {
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .numericConvert(target: let __p0, expr: let __p1):
            return .numericConvert(target: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .string(let __p0):
            return .string(__p0)
        case .interpolatedString(let parts):
            return .interpolatedString(parts.map { part in
                switch part {
                case .literal(let text): return .literal(text)
                case .expression(let expr, let isDebug): return .expression(expr: expr.toCacheDTO(), isDebug: isDebug)
                }
            })
        case .boolean(let __p0):
            return .boolean(__p0)
        case .variable(let __p0):
            return .variable(__p0)
        case .selfRef:
            return .selfRef
        case .unary(op: let __p0, expr: let __p1):
            return .unary(op: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .binary(op: let __p0, lhs: let __p1, rhs: let __p2):
            return .binary(op: (__p0).toCacheDTO(), lhs: (__p1).toCacheDTO(), rhs: (__p2).toCacheDTO())
        case .call(name: let __p0, args: let __p1):
            return .call(name: __p0, args: (__p1).map { __v85 in (__v85).toCacheDTO() })
        case .genericCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .genericCall(name: __p0, typeArgs: (__p1).map { __v86 in (__v86).toCacheDTO() }, args: (__p2).map { __v87 in (__v87).toCacheDTO() })
        case .memberAccess(target: let __p0, member: let __p1):
            return .memberAccess(target: (__p0).toCacheDTO(), member: __p1)
        case .methodCall(target: let __p0, method: let __p1, args: let __p2):
            return .methodCall(target: (__p0).toCacheDTO(), method: __p1, args: (__p2).map { __v88 in (__v88).toCacheDTO() })
        case .genericMethodCall(target: let __p0, method: let __p1, typeArgs: let __p2, args: let __p3):
            return .genericMethodCall(target: (__p0).toCacheDTO(), method: __p1, typeArgs: (__p2).map { (__v0) in (__v0).toCacheDTO() }, args: (__p3).map { (__v1) in (__v1).toCacheDTO() })
        case .qualifiedGenericCall(typeName: let __p0, typeArgs: let __p1, method: let __p2, methodTypeArgs: let __p3, args: let __p4):
            return .qualifiedGenericCall(typeName: __p0, typeArgs: (__p1).map { (__v0) in (__v0).toCacheDTO() }, method: __p2, methodTypeArgs: (__p3).map { (__v1) in (__v1).toCacheDTO() }, args: (__p4).map { (__v2) in (__v2).toCacheDTO() })
        case .callValue(callee: let __p0, args: let __p1):
            return .callValue(callee: (__p0).toCacheDTO(), args: (__p1).map { __v89 in (__v89).toCacheDTO() })
        case .functionRef(let __p0):
            return .functionRef(__p0)
        case .methodReference(let __p0):
            return .methodReference(__p0)
        case .qualifiedVariant(typeName: let __p0, typeArgs: let __p1, variant: let __p2, args: let __p3):
            return .qualifiedVariant(typeName: __p0, typeArgs: (__p1).map { __v90 in (__v90).toCacheDTO() }, variant: __p2, args: (__p3).map { __v91 in (__v91).map { __v92 in (__v92).toCacheDTO() } })
        case .variantCandidates(unionNames: let __p0, variant: let __p1, args: let __p2):
            return .variantCandidates(unionNames: __p0, variant: __p1, args: (__p2).map { __v93 in (__v93).map { __v94 in (__v94).toCacheDTO() } })
        case .constructUnion(typeName: let __p0, variant: let __p1, args: let __p2):
            return .constructUnion(typeName: __p0, variant: __p1, args: (__p2).map { __v95 in (__v95).toCacheDTO() })
        case .tupleLiteral(let __p0):
            return .tupleLiteral((__p0).map { __v96 in (__v96).toCacheDTO() })
        case .arrayLiteral(let __p0):
            return .arrayLiteral((__p0).map { __v97 in (__v97).toCacheDTO() })
        case .unopenedArrayLiteral(let __p0):
            return .unopenedArrayLiteral((__p0).map { __v98 in (__v98).toCacheDTO() })
        case .subscriptAccess(target: let __p0, index: let __p1):
            return .subscriptAccess(target: (__p0).toCacheDTO(), index: (__p1).toCacheDTO())
        case .rangeExpr(start: let __p0, end: let __p1, isInclusive: let __p2):
            return .rangeExpr(start: (__p0).toCacheDTO(), end: (__p1).toCacheDTO(), isInclusive: __p2)
        case .rangeSlice(target: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3):
            return .rangeSlice(target: (__p0).toCacheDTO(), start: (__p1).map { __v99 in (__v99).toCacheDTO() }, end: (__p2).map { __v100 in (__v100).toCacheDTO() }, isInclusive: __p3)
        case .intrinsicCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .intrinsicCall(name: __p0, typeArgs: (__p1).map { __v101 in (__v101).toCacheDTO() }, args: (__p2).map { __v102 in (__v102).toCacheDTO() })
        case .constructBuffer(elements: let __p0, capacity: let __p1):
            return .constructBuffer(elements: (__p0).map { __v103 in (__v103).toCacheDTO() }, capacity: __p1)
        case .constructObjectDirect(typeName: let __p0, fields: let __p1):
            return .constructObjectDirect(typeName: __p0, fields: (__p1).map { __v104 in (__v104).toCacheDTO() })
        case .comptimeExpr(let __p0):
            return .comptimeExpr((__p0).toCacheDTO())
        case .compileError(let __p0):
            return .compileError((__p0).toCacheDTO())
        case .reflectCall(method: let __p0, targetType: let __p1, args: let __p2):
            return .reflectCall(method: __p0, targetType: (__p1).map { __v105 in (__v105).toCacheDTO() }, args: (__p2).map { __v106 in (__v106).toCacheDTO() })
        case .take(let __p0):
            return .take((__p0).toCacheDTO())
        case .mutBorrow(let __p0):
            return .mutBorrow((__p0).toCacheDTO())
        case .allocPointer(kind: let __p0, value: let __p1):
            return .allocPointer(kind: (__p0).toCacheDTO(), value: (__p1).toCacheDTO())
        case .convertPointer(kind: let __p0, expr: let __p1):
            return .convertPointer(kind: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .invocation(let __p0):
            return .invocation((__p0).toCacheDTO())
        case .createInvocation(functionName: let __p0, args: let __p1, movedVars: let __p2, defaultArgIndices: let __p3):
            return .createInvocation(functionName: __p0, args: (__p1).map { __v107 in (__v107).toCacheDTO() }, movedVars: (__p2).map { __v108 in (__v108).toCacheDTO() }, defaultArgIndices: __p3)
        case .tryExpr(let __p0, targetResultType: let __p1):
            return .tryExpr((__p0).toCacheDTO(), targetResultType: __p1)
        case .closureExpr(annotations: let __p0, captures: let __p1, params: let __p2, returnType: let __p3, isSingleExprBody: let __p4, body: let __p5):
            return .closureExpr(annotations: (__p0).toCacheDTO(), captures: (__p1).map { __v109 in (__v109).toCacheDTO() }, params: (__p2).map { __v110 in (__v110).toCacheDTO() }, returnType: (__p3).map { __v111 in (__v111).toCacheDTO() }, isSingleExprBody: __p4, body: (__p5).map { __v112 in (__v112).toCacheDTO() })
        case .loweredClosure(name: let __p0, annotations: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, body: let __p5):
            return .loweredClosure(name: __p0, annotations: (__p1).toCacheDTO(), captures: (__p2).map { __v113 in (__v113).toCacheDTO() }, params: (__p3).map { __v114 in (__v114).toCacheDTO() }, returnType: (__p4).toCacheDTO(), body: (__p5).map { __v115 in (__v115).toCacheDTO() })
        case .optionalTake(target: let __p0, unionType: let __p1):
            return .optionalTake(target: (__p0).toCacheDTO(), unionType: (__p1).toCacheDTO())
        }
    }
}

extension LilaCacheLilaExprDTO {
    func toModel() -> LilaExpr {
        switch self {
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .numericConvert(target: let __p0, expr: let __p1):
            return .numericConvert(target: (__p0).toModel(), expr: (__p1).toModel())
        case .string(let __p0):
            return .string(__p0)
        case .interpolatedString(let parts):
            return .interpolatedString(parts.map { part in
                switch part {
                case .literal(let text): return .literal(text)
                case .expression(let expr, let isDebug): return .expression(expr.toModel(), isDebug: isDebug)
                }
            })
        case .boolean(let __p0):
            return .boolean(__p0)
        case .variable(let __p0):
            return .variable(__p0)
        case .selfRef:
            return .selfRef
        case .unary(op: let __p0, expr: let __p1):
            return .unary(op: (__p0).toModel(), expr: (__p1).toModel())
        case .binary(op: let __p0, lhs: let __p1, rhs: let __p2):
            return .binary(op: (__p0).toModel(), lhs: (__p1).toModel(), rhs: (__p2).toModel())
        case .call(name: let __p0, args: let __p1):
            return .call(name: __p0, args: (__p1).map { __v116 in (__v116).toModel() })
        case .genericCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .genericCall(name: __p0, typeArgs: (__p1).map { __v117 in (__v117).toModel() }, args: (__p2).map { __v118 in (__v118).toModel() })
        case .memberAccess(target: let __p0, member: let __p1):
            return .memberAccess(target: (__p0).toModel(), member: __p1)
        case .methodCall(target: let __p0, method: let __p1, args: let __p2):
            return .methodCall(target: (__p0).toModel(), method: __p1, args: (__p2).map { __v119 in (__v119).toModel() })
        case .genericMethodCall(target: let __p0, method: let __p1, typeArgs: let __p2, args: let __p3):
            return .genericMethodCall(target: (__p0).toModel(), method: __p1, typeArgs: (__p2).map { (__v0) in (__v0).toModel() }, args: (__p3).map { (__v1) in (__v1).toModel() })
        case .qualifiedGenericCall(typeName: let __p0, typeArgs: let __p1, method: let __p2, methodTypeArgs: let __p3, args: let __p4):
            return .qualifiedGenericCall(typeName: __p0, typeArgs: (__p1).map { (__v0) in (__v0).toModel() }, method: __p2, methodTypeArgs: (__p3).map { (__v1) in (__v1).toModel() }, args: (__p4).map { (__v2) in (__v2).toModel() })
        case .callValue(callee: let __p0, args: let __p1):
            return .callValue(callee: (__p0).toModel(), args: (__p1).map { __v120 in (__v120).toModel() })
        case .functionRef(let __p0):
            return .functionRef(__p0)
        case .methodReference(let __p0):
            return .methodReference(__p0)
        case .qualifiedVariant(typeName: let __p0, typeArgs: let __p1, variant: let __p2, args: let __p3):
            return .qualifiedVariant(typeName: __p0, typeArgs: (__p1).map { __v121 in (__v121).toModel() }, variant: __p2, args: (__p3).map { __v122 in (__v122).map { __v123 in (__v123).toModel() } })
        case .variantCandidates(unionNames: let __p0, variant: let __p1, args: let __p2):
            return .variantCandidates(unionNames: __p0, variant: __p1, args: (__p2).map { __v124 in (__v124).map { __v125 in (__v125).toModel() } })
        case .constructUnion(typeName: let __p0, variant: let __p1, args: let __p2):
            return .constructUnion(typeName: __p0, variant: __p1, args: (__p2).map { __v126 in (__v126).toModel() })
        case .tupleLiteral(let __p0):
            return .tupleLiteral((__p0).map { __v127 in (__v127).toModel() })
        case .arrayLiteral(let __p0):
            return .arrayLiteral((__p0).map { __v128 in (__v128).toModel() })
        case .unopenedArrayLiteral(let __p0):
            return .unopenedArrayLiteral((__p0).map { __v129 in (__v129).toModel() })
        case .subscriptAccess(target: let __p0, index: let __p1):
            return .subscriptAccess(target: (__p0).toModel(), index: (__p1).toModel())
        case .rangeExpr(start: let __p0, end: let __p1, isInclusive: let __p2):
            return .rangeExpr(start: (__p0).toModel(), end: (__p1).toModel(), isInclusive: __p2)
        case .rangeSlice(target: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3):
            return .rangeSlice(target: (__p0).toModel(), start: (__p1).map { __v130 in (__v130).toModel() }, end: (__p2).map { __v131 in (__v131).toModel() }, isInclusive: __p3)
        case .intrinsicCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .intrinsicCall(name: __p0, typeArgs: (__p1).map { __v132 in (__v132).toModel() }, args: (__p2).map { __v133 in (__v133).toModel() })
        case .constructBuffer(elements: let __p0, capacity: let __p1):
            return .constructBuffer(elements: (__p0).map { __v134 in (__v134).toModel() }, capacity: __p1)
        case .constructObjectDirect(typeName: let __p0, fields: let __p1):
            return .constructObjectDirect(typeName: __p0, fields: (__p1).map { __v135 in (__v135).toModel() })
        case .comptimeExpr(let __p0):
            return .comptimeExpr((__p0).toModel())
        case .compileError(let __p0):
            return .compileError((__p0).toModel())
        case .reflectCall(method: let __p0, targetType: let __p1, args: let __p2):
            return .reflectCall(method: __p0, targetType: (__p1).map { __v136 in (__v136).toModel() }, args: (__p2).map { __v137 in (__v137).toModel() })
        case .take(let __p0):
            return .take((__p0).toModel())
        case .mutBorrow(let __p0):
            return .mutBorrow((__p0).toModel())
        case .allocPointer(kind: let __p0, value: let __p1):
            return .allocPointer(kind: (__p0).toModel(), value: (__p1).toModel())
        case .convertPointer(kind: let __p0, expr: let __p1):
            return .convertPointer(kind: (__p0).toModel(), expr: (__p1).toModel())
        case .invocation(let __p0):
            return .invocation((__p0).toModel())
        case .createInvocation(functionName: let __p0, args: let __p1, movedVars: let __p2, defaultArgIndices: let __p3):
            return .createInvocation(functionName: __p0, args: (__p1).map { __v138 in (__v138).toModel() }, movedVars: (__p2).map { __v139 in (__v139).toModel() }, defaultArgIndices: __p3)
        case .tryExpr(let __p0, targetResultType: let __p1):
            return .tryExpr((__p0).toModel(), targetResultType: __p1)
        case .closureExpr(annotations: let __p0, captures: let __p1, params: let __p2, returnType: let __p3, isSingleExprBody: let __p4, body: let __p5):
            return .closureExpr(annotations: (__p0).toModel(), captures: (__p1).map { __v140 in (__v140).toModel() }, params: (__p2).map { __v141 in (__v141).toModel() }, returnType: (__p3).map { __v142 in (__v142).toModel() }, isSingleExprBody: __p4, body: (__p5).map { __v143 in (__v143).toModel() })
        case .loweredClosure(name: let __p0, annotations: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, body: let __p5):
            return .loweredClosure(name: __p0, annotations: (__p1).toModel(), captures: (__p2).map { __v144 in (__v144).toModel() }, params: (__p3).map { __v145 in (__v145).toModel() }, returnType: (__p4).toModel(), body: (__p5).map { __v146 in (__v146).toModel() })
        case .optionalTake(target: let __p0, unionType: let __p1):
            return .optionalTake(target: (__p0).toModel(), unionType: (__p1).toModel())
        }
    }
}

extension ComptimeIfBranch {
    func toCacheDTO() -> LilaCacheComptimeIfBranchDTO {
        LilaCacheComptimeIfBranchDTO(
            condition: (self.condition).toCacheDTO(),
            body: (self.body).map { __v147 in (__v147).toCacheDTO() },
            conditionSpan: (self.conditionSpan).map { __v148 in (__v148).toCacheDTO() }
        )
    }
}

extension LilaCacheComptimeIfBranchDTO {
    func toModel() -> ComptimeIfBranch {
        ComptimeIfBranch(
            condition: (self.condition).toModel(),
            body: (self.body).map { __v149 in (__v149).toModel() },
            conditionSpan: (self.conditionSpan).map { __v150 in (__v150).toModel() }
        )
    }
}

extension WherePrefixRewrite {
    func toCacheDTO() -> LilaCacheWherePrefixRewriteDTO {
        LilaCacheWherePrefixRewriteDTO(
            from: self.from,
            to: self.to
        )
    }
}

extension LilaCacheWherePrefixRewriteDTO {
    func toModel() -> WherePrefixRewrite {
        WherePrefixRewrite(
            from: self.from,
            to: self.to
        )
    }
}

extension ComptimeIfPayload {
    func toCacheDTO() -> LilaCacheComptimeIfPayloadDTO {
        LilaCacheComptimeIfPayloadDTO(
            branches: (self.branches).map { __v151 in (__v151).toCacheDTO() },
            elseBranch: (self.elseBranch).map { __v152 in (__v152).map { __v153 in (__v153).toCacheDTO() } },
            stmtSpan: (self.stmtSpan).map { __v154 in (__v154).toCacheDTO() },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v155, __v156) in (__v155, (__v156).toCacheDTO()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v157 in (__v157).toCacheDTO() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v158 in (__v158).toCacheDTO() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaCacheComptimeIfPayloadDTO {
    func toModel() -> ComptimeIfPayload {
        ComptimeIfPayload(
            branches: (self.branches).map { __v159 in (__v159).toModel() },
            elseBranch: (self.elseBranch).map { __v160 in (__v160).map { __v161 in (__v161).toModel() } },
            stmtSpan: (self.stmtSpan).map { __v162 in (__v162).toModel() },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v163, __v164) in (__v163, (__v164).toModel()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v165 in (__v165).toModel() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v166 in (__v166).toModel() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension ComptimeMatchPayload {
    func toCacheDTO() -> LilaCacheComptimeMatchPayloadDTO {
        LilaCacheComptimeMatchPayloadDTO(
            subject: (self.subject).toCacheDTO(),
            arms: (self.arms).map { __v167 in (__v167).toCacheDTO() },
            stmtSpan: (self.stmtSpan).map { __v168 in (__v168).toCacheDTO() },
            subjectSpan: (self.subjectSpan).map { __v169 in (__v169).toCacheDTO() },
            armPatternSpans: (self.armPatternSpans).map { __v170 in (__v170).map { __v171 in (__v171).toCacheDTO() } },
            armGuardSpans: (self.armGuardSpans).map { __v172 in (__v172).map { __v173 in (__v173).toCacheDTO() } },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v174, __v175) in (__v174, (__v175).toCacheDTO()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v176 in (__v176).toCacheDTO() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v177 in (__v177).toCacheDTO() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaCacheComptimeMatchPayloadDTO {
    func toModel() -> ComptimeMatchPayload {
        ComptimeMatchPayload(
            subject: (self.subject).toModel(),
            arms: (self.arms).map { __v178 in (__v178).toModel() },
            stmtSpan: (self.stmtSpan).map { __v179 in (__v179).toModel() },
            subjectSpan: (self.subjectSpan).map { __v180 in (__v180).toModel() },
            armPatternSpans: (self.armPatternSpans).map { __v181 in (__v181).map { __v182 in (__v182).toModel() } },
            armGuardSpans: (self.armGuardSpans).map { __v183 in (__v183).map { __v184 in (__v184).toModel() } },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v185, __v186) in (__v185, (__v186).toModel()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v187 in (__v187).toModel() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v188 in (__v188).toModel() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaStmt {
    func toCacheDTO() -> LilaCacheLilaStmtDTO {
        switch self {
        case .strictnessDirective(let __p0):
            return .strictnessDirective((__p0).toCacheDTO())
        case .documented(doc: let __p0, stmt: let __p1):
            return .documented(doc: __p0, stmt: (__p1).toCacheDTO())
        case .moduleHeader(visibility: let __p0, path: let __p1):
            return .moduleHeader(visibility: (__p0).map { __v189 in (__v189).toCacheDTO() }, path: __p1)
        case .moduleDecl(visibility: let __p0, path: let __p1, body: let __p2, strictness: let __p3):
            return .moduleDecl(visibility: (__p0).toCacheDTO(), path: __p1, body: (__p2).map { __v190 in (__v190).toCacheDTO() }, strictness: (__p3).map { __v191 in (__v191).toCacheDTO() })
        case .openDecl(isPublic: let __p0, path: let __p1, kind: let __p2):
            return .openDecl(isPublic: __p0, path: __p1, kind: (__p2).toCacheDTO())
        case .letDecl(visibility: let __p0, name: let __p1, type: let __p2, value: let __p3):
            return .letDecl(visibility: (__p0).toCacheDTO(), name: __p1, type: (__p2).map { __v192 in (__v192).toCacheDTO() }, value: (__p3).toCacheDTO())
        case .letDestructure(visibility: let __p0, pattern: let __p1, type: let __p2, value: let __p3):
            return .letDestructure(visibility: (__p0).toCacheDTO(), pattern: (__p1).toCacheDTO(), type: (__p2).map { __v193 in (__v193).toCacheDTO() }, value: (__p3).toCacheDTO())
        case .varDecl(name: let __p0, type: let __p1, value: let __p2):
            return .varDecl(name: __p0, type: (__p1).map { __v194 in (__v194).toCacheDTO() }, value: (__p2).toCacheDTO())
        case .assignment(name: let __p0, value: let __p1):
            return .assignment(name: __p0, value: (__p1).toCacheDTO())
        case .memberAssignment(target: let __p0, member: let __p1, value: let __p2):
            return .memberAssignment(target: (__p0).toCacheDTO(), member: __p1, value: (__p2).toCacheDTO())
        case .subscriptAssignment(target: let __p0, index: let __p1, value: let __p2):
            return .subscriptAssignment(target: (__p0).toCacheDTO(), index: (__p1).toCacheDTO(), value: (__p2).toCacheDTO())
        case .ifElse(cond: let __p0, thenBranch: let __p1, elseBranch: let __p2, isElseIf: let __p3):
            return .ifElse(cond: (__p0).toCacheDTO(), thenBranch: (__p1).map { __v195 in (__v195).toCacheDTO() }, elseBranch: (__p2).map { __v196 in (__v196).map { __v197 in (__v197).toCacheDTO() } }, isElseIf: __p3)
        case .whileLoop(cond: let __p0, body: let __p1):
            return .whileLoop(cond: (__p0).toCacheDTO(), body: (__p1).map { __v198 in (__v198).toCacheDTO() })
        case .forLoop(varName: let __p0, start: let __p1, end: let __p2, body: let __p3):
            return .forLoop(varName: __p0, start: (__p1).toCacheDTO(), end: (__p2).toCacheDTO(), body: (__p3).map { __v199 in (__v199).toCacheDTO() })
        case .forRangeLoop(varName: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3, body: let __p4):
            return .forRangeLoop(varName: __p0, start: (__p1).toCacheDTO(), end: (__p2).toCacheDTO(), isInclusive: __p3, body: (__p4).map { __v200 in (__v200).toCacheDTO() })
        case .forEachLoop(varName: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachLoop(varName: __p0, mode: (__p1).toCacheDTO(), collection: (__p2).toCacheDTO(), body: (__p3).map { __v201 in (__v201).toCacheDTO() })
        case .forEachPatternLoop(pattern: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachPatternLoop(pattern: (__p0).toCacheDTO(), mode: (__p1).toCacheDTO(), collection: (__p2).toCacheDTO(), body: (__p3).map { __v202 in (__v202).toCacheDTO() })
        case .breakStmt:
            return .breakStmt
        case .continueStmt:
            return .continueStmt
        case .funcDecl(visibility: let __p0, annotations: let __p1, isComptime: let __p2, name: let __p3, typeParams: let __p4, params: let __p5, returnType: let __p6, isSingleExprBody: let __p7, body: let __p8, whereDecls: let __p9):
            return .funcDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), isComptime: __p2, name: __p3, typeParams: (__p4).map { __v203 in (__v203).toCacheDTO() }, params: (__p5).map { __v204 in (__v204).toCacheDTO() }, returnType: (__p6).toCacheDTO(), isSingleExprBody: __p7, body: (__p8).map { __v205 in (__v205).toCacheDTO() }, whereDecls: (__p9).map { __v206 in (__v206).toCacheDTO() })
        case .returnStmt(let __p0):
            return .returnStmt((__p0).map { __v207 in (__v207).toCacheDTO() })
        case .block(let __p0):
            return .block((__p0).map { __v208 in (__v208).toCacheDTO() })
        case .structDecl(visibility: let __p0, isLocal: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, fields: let __p5, deinitBody: let __p6):
            return .structDecl(visibility: (__p0).toCacheDTO(), isLocal: __p1, name: __p2, typeParams: (__p3).map { __v209 in (__v209).toCacheDTO() }, conformances: (__p4).map { __v210 in (__v210).toCacheDTO() }, fields: (__p5).map { __v211 in (__v211).toCacheDTO() }, deinitBody: (__p6).map { __v212 in (__v212).map { __v213 in (__v213).toCacheDTO() } })
        case .unionDecl(visibility: let __p0, annotations: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, variants: let __p5, associatedTypes: let __p6, methods: let __p7, operators: let __p8):
            return .unionDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), name: __p2, typeParams: (__p3).map { __v214 in (__v214).toCacheDTO() }, conformances: (__p4).map { __v215 in (__v215).toCacheDTO() }, variants: (__p5).map { __v216 in (__v216).toCacheDTO() }, associatedTypes: (__p6).map { __v217 in (__v217).toCacheDTO() }, methods: (__p7).map { __v218 in (__v218).toCacheDTO() }, operators: (__p8).map { __v219 in (__v219).toCacheDTO() })
        case .matchStmt(subject: let __p0, arms: let __p1):
            return .matchStmt(subject: (__p0).toCacheDTO(), arms: (__p1).map { __v220 in (__v220).toCacheDTO() })
        case .objectDecl(visibility: let __p0, annotations: let __p1, isSynchronized: let __p2, isIsolated: let __p3, isLocal: let __p4, name: let __p5, typeParams: let __p6, conformances: let __p7, associatedTypes: let __p8, fields: let __p9, initializer: let __p10, deinitDecl: let __p11, methods: let __p12, operators: let __p13, whereDecls: let __p14):
            return .objectDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), isSynchronized: __p2, isIsolated: __p3, isLocal: __p4, name: __p5, typeParams: (__p6).map { __v221 in (__v221).toCacheDTO() }, conformances: (__p7).map { __v222 in (__v222).toCacheDTO() }, associatedTypes: (__p8).map { __v223 in (__v223).toCacheDTO() }, fields: (__p9).map { __v224 in (__v224).toCacheDTO() }, initializer: (__p10).map { __v225 in (__v225).toCacheDTO() }, deinitDecl: (__p11).map { __v226 in (__v226).toCacheDTO() }, methods: (__p12).map { __v227 in (__v227).toCacheDTO() }, operators: (__p13).map { __v228 in (__v228).toCacheDTO() }, whereDecls: (__p14).map { __v229 in (__v229).toCacheDTO() })
        case .newtypeDecl(visibility: let __p0, name: let __p1, underlyingType: let __p2, conformances: let __p3):
            return .newtypeDecl(visibility: (__p0).toCacheDTO(), name: __p1, underlyingType: (__p2).toCacheDTO(), conformances: (__p3).map { __v230 in (__v230).toCacheDTO() })
        case .aliasDecl(visibility: let __p0, name: let __p1, target: let __p2):
            return .aliasDecl(visibility: (__p0).toCacheDTO(), name: __p1, target: __p2)
        case .aliasTypeDecl(visibility: let __p0, name: let __p1, targetType: let __p2):
            return .aliasTypeDecl(visibility: (__p0).toCacheDTO(), name: __p1, targetType: (__p2).toCacheDTO())
        case .genericAliasDecl(visibility: let __p0, name: let __p1, typeParams: let __p2, targetType: let __p3):
            return .genericAliasDecl(visibility: (__p0).toCacheDTO(), name: __p1, typeParams: (__p2).map { __v231 in (__v231).toCacheDTO() }, targetType: (__p3).toCacheDTO())
        case .typespecDecl(visibility: let __p0, name: let __p1, isSealed: let __p2, typeParams: let __p3, permittedTypes: let __p4, body: let __p5):
            return .typespecDecl(visibility: (__p0).toCacheDTO(), name: __p1, isSealed: __p2, typeParams: (__p3).map { __v232 in (__v232).toCacheDTO() }, permittedTypes: __p4, body: (__p5).map { __v233 in (__v233).toCacheDTO() })
        case .comptimeBlock(let __p0):
            return .comptimeBlock((__p0).map { __v234 in (__v234).toCacheDTO() })
        case .comptimeIf(let __p0):
            return .comptimeIf((__p0).toCacheDTO())
        case .comptimeMatch(let __p0):
            return .comptimeMatch((__p0).toCacheDTO())
        case .closureDecl(annotations: let __p0, name: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, isSingleExprBody: let __p5, body: let __p6, whereDecls: let __p7):
            return .closureDecl(annotations: (__p0).toCacheDTO(), name: __p1, captures: (__p2).map { __v235 in (__v235).toCacheDTO() }, params: (__p3).map { __v236 in (__v236).toCacheDTO() }, returnType: (__p4).map { __v237 in (__v237).toCacheDTO() }, isSingleExprBody: __p5, body: (__p6).map { __v238 in (__v238).toCacheDTO() }, whereDecls: (__p7).map { __v239 in (__v239).toCacheDTO() })
        case .stmtWithWhere(stmt: let __p0, whereDecls: let __p1):
            return .stmtWithWhere(stmt: (__p0).toCacheDTO(), whereDecls: (__p1).map { __v240 in (__v240).toCacheDTO() })
        case .allowWarnings(let payload):
            return .allowWarnings(allowedWarnings: payload.allowedWarnings.rawValue, stmt: payload.stmt.toCacheDTO())
        case .expr(let __p0):
            return .expr((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheLilaStmtDTO {
    func toModel() -> LilaStmt {
        switch self {
        case .strictnessDirective(let __p0):
            return .strictnessDirective((__p0).toModel())
        case .documented(doc: let __p0, stmt: let __p1):
            return .documented(doc: __p0, stmt: (__p1).toModel())
        case .moduleHeader(visibility: let __p0, path: let __p1):
            return .moduleHeader(visibility: (__p0).map { __v241 in (__v241).toModel() }, path: __p1)
        case .moduleDecl(visibility: let __p0, path: let __p1, body: let __p2, strictness: let __p3):
            return .moduleDecl(visibility: (__p0).toModel(), path: __p1, body: (__p2).map { __v242 in (__v242).toModel() }, strictness: (__p3).map { __v243 in (__v243).toModel() })
        case .openDecl(isPublic: let __p0, path: let __p1, kind: let __p2):
            return .openDecl(isPublic: __p0, path: __p1, kind: (__p2).toModel())
        case .letDecl(visibility: let __p0, name: let __p1, type: let __p2, value: let __p3):
            return .letDecl(visibility: (__p0).toModel(), name: __p1, type: (__p2).map { __v244 in (__v244).toModel() }, value: (__p3).toModel())
        case .letDestructure(visibility: let __p0, pattern: let __p1, type: let __p2, value: let __p3):
            return .letDestructure(visibility: (__p0).toModel(), pattern: (__p1).toModel(), type: (__p2).map { __v245 in (__v245).toModel() }, value: (__p3).toModel())
        case .varDecl(name: let __p0, type: let __p1, value: let __p2):
            return .varDecl(name: __p0, type: (__p1).map { __v246 in (__v246).toModel() }, value: (__p2).toModel())
        case .assignment(name: let __p0, value: let __p1):
            return .assignment(name: __p0, value: (__p1).toModel())
        case .memberAssignment(target: let __p0, member: let __p1, value: let __p2):
            return .memberAssignment(target: (__p0).toModel(), member: __p1, value: (__p2).toModel())
        case .subscriptAssignment(target: let __p0, index: let __p1, value: let __p2):
            return .subscriptAssignment(target: (__p0).toModel(), index: (__p1).toModel(), value: (__p2).toModel())
        case .ifElse(cond: let __p0, thenBranch: let __p1, elseBranch: let __p2, isElseIf: let __p3):
            return .ifElse(cond: (__p0).toModel(), thenBranch: (__p1).map { __v247 in (__v247).toModel() }, elseBranch: (__p2).map { __v248 in (__v248).map { __v249 in (__v249).toModel() } }, isElseIf: __p3)
        case .whileLoop(cond: let __p0, body: let __p1):
            return .whileLoop(cond: (__p0).toModel(), body: (__p1).map { __v250 in (__v250).toModel() })
        case .forLoop(varName: let __p0, start: let __p1, end: let __p2, body: let __p3):
            return .forLoop(varName: __p0, start: (__p1).toModel(), end: (__p2).toModel(), body: (__p3).map { __v251 in (__v251).toModel() })
        case .forRangeLoop(varName: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3, body: let __p4):
            return .forRangeLoop(varName: __p0, start: (__p1).toModel(), end: (__p2).toModel(), isInclusive: __p3, body: (__p4).map { __v252 in (__v252).toModel() })
        case .forEachLoop(varName: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachLoop(varName: __p0, mode: (__p1).toModel(), collection: (__p2).toModel(), body: (__p3).map { __v253 in (__v253).toModel() })
        case .forEachPatternLoop(pattern: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachPatternLoop(pattern: (__p0).toModel(), mode: (__p1).toModel(), collection: (__p2).toModel(), body: (__p3).map { __v254 in (__v254).toModel() })
        case .breakStmt:
            return .breakStmt
        case .continueStmt:
            return .continueStmt
        case .funcDecl(visibility: let __p0, annotations: let __p1, isComptime: let __p2, name: let __p3, typeParams: let __p4, params: let __p5, returnType: let __p6, isSingleExprBody: let __p7, body: let __p8, whereDecls: let __p9):
            return .funcDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), isComptime: __p2, name: __p3, typeParams: (__p4).map { __v255 in (__v255).toModel() }, params: (__p5).map { __v256 in (__v256).toModel() }, returnType: (__p6).toModel(), isSingleExprBody: __p7, body: (__p8).map { __v257 in (__v257).toModel() }, whereDecls: (__p9).map { __v258 in (__v258).toModel() })
        case .returnStmt(let __p0):
            return .returnStmt((__p0).map { __v259 in (__v259).toModel() })
        case .block(let __p0):
            return .block((__p0).map { __v260 in (__v260).toModel() })
        case .structDecl(visibility: let __p0, isLocal: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, fields: let __p5, deinitBody: let __p6):
            return .structDecl(visibility: (__p0).toModel(), isLocal: __p1, name: __p2, typeParams: (__p3).map { __v261 in (__v261).toModel() }, conformances: (__p4).map { __v262 in (__v262).toModel() }, fields: (__p5).map { __v263 in (__v263).toModel() }, deinitBody: (__p6).map { __v264 in (__v264).map { __v265 in (__v265).toModel() } })
        case .unionDecl(visibility: let __p0, annotations: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, variants: let __p5, associatedTypes: let __p6, methods: let __p7, operators: let __p8):
            return .unionDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), name: __p2, typeParams: (__p3).map { __v266 in (__v266).toModel() }, conformances: (__p4).map { __v267 in (__v267).toModel() }, variants: (__p5).map { __v268 in (__v268).toModel() }, associatedTypes: (__p6).map { __v269 in (__v269).toModel() }, methods: (__p7).map { __v270 in (__v270).toModel() }, operators: (__p8).map { __v271 in (__v271).toModel() })
        case .matchStmt(subject: let __p0, arms: let __p1):
            return .matchStmt(subject: (__p0).toModel(), arms: (__p1).map { __v272 in (__v272).toModel() })
        case .objectDecl(visibility: let __p0, annotations: let __p1, isSynchronized: let __p2, isIsolated: let __p3, isLocal: let __p4, name: let __p5, typeParams: let __p6, conformances: let __p7, associatedTypes: let __p8, fields: let __p9, initializer: let __p10, deinitDecl: let __p11, methods: let __p12, operators: let __p13, whereDecls: let __p14):
            return .objectDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), isSynchronized: __p2, isIsolated: __p3, isLocal: __p4, name: __p5, typeParams: (__p6).map { __v273 in (__v273).toModel() }, conformances: (__p7).map { __v274 in (__v274).toModel() }, associatedTypes: (__p8).map { __v275 in (__v275).toModel() }, fields: (__p9).map { __v276 in (__v276).toModel() }, initializer: (__p10).map { __v277 in (__v277).toModel() }, deinitDecl: (__p11).map { __v278 in (__v278).toModel() }, methods: (__p12).map { __v279 in (__v279).toModel() }, operators: (__p13).map { __v280 in (__v280).toModel() }, whereDecls: (__p14).map { __v281 in (__v281).toModel() })
        case .newtypeDecl(visibility: let __p0, name: let __p1, underlyingType: let __p2, conformances: let __p3):
            return .newtypeDecl(visibility: (__p0).toModel(), name: __p1, underlyingType: (__p2).toModel(), conformances: (__p3).map { __v282 in (__v282).toModel() })
        case .aliasDecl(visibility: let __p0, name: let __p1, target: let __p2):
            return .aliasDecl(visibility: (__p0).toModel(), name: __p1, target: __p2)
        case .aliasTypeDecl(visibility: let __p0, name: let __p1, targetType: let __p2):
            return .aliasTypeDecl(visibility: (__p0).toModel(), name: __p1, targetType: (__p2).toModel())
        case .genericAliasDecl(visibility: let __p0, name: let __p1, typeParams: let __p2, targetType: let __p3):
            return .genericAliasDecl(visibility: (__p0).toModel(), name: __p1, typeParams: (__p2).map { __v283 in (__v283).toModel() }, targetType: (__p3).toModel())
        case .typespecDecl(visibility: let __p0, name: let __p1, isSealed: let __p2, typeParams: let __p3, permittedTypes: let __p4, body: let __p5):
            return .typespecDecl(visibility: (__p0).toModel(), name: __p1, isSealed: __p2, typeParams: (__p3).map { __v284 in (__v284).toModel() }, permittedTypes: __p4, body: (__p5).map { __v285 in (__v285).toModel() })
        case .comptimeBlock(let __p0):
            return .comptimeBlock((__p0).map { __v286 in (__v286).toModel() })
        case .comptimeIf(let __p0):
            return .comptimeIf((__p0).toModel())
        case .comptimeMatch(let __p0):
            return .comptimeMatch((__p0).toModel())
        case .closureDecl(annotations: let __p0, name: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, isSingleExprBody: let __p5, body: let __p6, whereDecls: let __p7):
            return .closureDecl(annotations: (__p0).toModel(), name: __p1, captures: (__p2).map { __v287 in (__v287).toModel() }, params: (__p3).map { __v288 in (__v288).toModel() }, returnType: (__p4).map { __v289 in (__v289).toModel() }, isSingleExprBody: __p5, body: (__p6).map { __v290 in (__v290).toModel() }, whereDecls: (__p7).map { __v291 in (__v291).toModel() })
        case .stmtWithWhere(stmt: let __p0, whereDecls: let __p1):
            return .stmtWithWhere(stmt: (__p0).toModel(), whereDecls: (__p1).map { __v292 in (__v292).toModel() })
        case .allowWarnings(let allowedWarnings, let stmt):
            return .allowWarnings(AllowWarningsPayload(allowedWarnings: LilaAllowedWarnings(rawValue: allowedWarnings), stmt: stmt.toModel()))
        case .expr(let __p0):
            return .expr((__p0).toModel())
        }
    }
}

extension LilaUnaryOp {
    func toCacheDTO() -> LilaCacheLilaUnaryOpDTO {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension LilaCacheLilaUnaryOpDTO {
    func toModel() -> LilaUnaryOp {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension LilaBinaryOp {
    func toCacheDTO() -> LilaCacheLilaBinaryOpDTO {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaCacheLilaBinaryOpDTO {
    func toModel() -> LilaBinaryOp {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaOperatorSymbol {
    func toCacheDTO() -> LilaCacheLilaOperatorSymbolDTO {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .not:
            return .not
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .bitNot:
            return .bitNot
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaCacheLilaOperatorSymbolDTO {
    func toModel() -> LilaOperatorSymbol {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .not:
            return .not
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .bitNot:
            return .bitNot
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaEffect {
    func toCacheDTO() -> LilaCacheLilaEffectDTO {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension LilaCacheLilaEffectDTO {
    func toModel() -> LilaEffect {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension LilaEffectSet {
    func toCacheDTO() -> LilaCacheLilaEffectSetDTO {
        LilaCacheLilaEffectSetDTO(rawValue: self.rawValue)
    }
}

extension LilaCacheLilaEffectSetDTO {
    func toModel() -> LilaEffectSet {
        LilaEffectSet(
            rawValue: self.rawValue
        )
    }
}

extension LilaLifetimeSource {
    func toCacheDTO() -> LilaCacheLilaLifetimeSourceDTO {
        LilaCacheLilaLifetimeSourceDTO(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension LilaCacheLilaLifetimeSourceDTO {
    func toModel() -> LilaLifetimeSource {
        LilaLifetimeSource(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension LilaAnnotations {
    func toCacheDTO() -> LilaCacheLilaAnnotationsDTO {
        LilaCacheLilaAnnotationsDTO(
            sideEffects: (self.sideEffects).map { __v293 in (__v293).toCacheDTO() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v294 in (__v294).map { __v295 in (__v295).toCacheDTO() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v296 in (__v296).map { __v297 in (__v297).toCacheDTO() } },
            duplicateTierTokens: self.duplicateTierTokens,
            adaptsEffects: self.adaptsEffects,
            adaptsCount: self.adaptsCount,
            lifetime: (self.lifetime).map { __v298 in (__v298).map { __v299 in (__v299).toCacheDTO() } },
            rawNames: self.rawNames,
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheLilaAnnotationsDTO {
    func toModel() -> LilaAnnotations {
        LilaAnnotations(
            sideEffects: (self.sideEffects).map { __v300 in (__v300).toModel() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v301 in (__v301).map { __v302 in (__v302).toModel() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v303 in (__v303).map { __v304 in (__v304).toModel() } },
            duplicateTierTokens: self.duplicateTierTokens,
            adaptsEffects: self.adaptsEffects,
            adaptsCount: self.adaptsCount,
            lifetime: (self.lifetime).map { __v305 in (__v305).map { __v306 in (__v306).toModel() } },
            rawNames: self.rawNames,
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension LilaStrictnessLevel {
    func toCacheDTO() -> LilaCacheLilaStrictnessLevelDTO {
        switch self {
        case .easy:
            return .easy
        case .moderate:
            return .moderate
        case .laborious:
            return .laborious
        }
    }
}

extension LilaCacheLilaStrictnessLevelDTO {
    func toModel() -> LilaStrictnessLevel {
        switch self {
        case .easy:
            return .easy
        case .moderate:
            return .moderate
        case .laborious:
            return .laborious
        }
    }
}

extension LilaReflectType {
    func toCacheDTO() -> LilaCacheLilaReflectTypeDTO {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension LilaCacheLilaReflectTypeDTO {
    func toModel() -> LilaReflectType {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension LilaPointerKind {
    func toCacheDTO() -> LilaCacheLilaPointerKindDTO {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension LilaCacheLilaPointerKindDTO {
    func toModel() -> LilaPointerKind {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension LilaType {
    func toCacheDTO() -> LilaCacheLilaTypeDTO {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v307 in (__v307).toCacheDTO() })
        case .buffer(let __p0):
            return .buffer((__p0).toCacheDTO())
        case .moveRoot(let __p0):
            return .moveRoot((__p0).toCacheDTO())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toCacheDTO())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toCacheDTO(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v308 in (__v308).toCacheDTO() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { LilaCacheLilaFunctionParamDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
        case .erasedClosure(params: let __p0, returnType: let __p1, effects: let __p2):
            return .erasedClosure(params: (__p0).map { LilaCacheLilaFunctionParamDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toCacheDTO(), effects: (__p1).toCacheDTO())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toCacheDTO())
        case .constant(let __p0):
            return .constant((__p0).toCacheDTO())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toCacheDTO())
        case .localComposite(let __p0):
            return .localComposite((__p0).toCacheDTO())
        case .inferred:
            return .inferred
        }
    }
}

extension LilaCacheLilaTypeDTO {
    func toModel() -> LilaType {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v310 in (__v310).toModel() })
        case .buffer(let __p0):
            return .buffer((__p0).toModel())
        case .moveRoot(let __p0):
            return .moveRoot((__p0).toModel())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toModel())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toModel(), (__p1).toModel())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toModel(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v311 in (__v311).toModel() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { LilaFunctionParam(type: $0.type.toModel(), isTake: $0.isTake) }, returnType: (__p1).toModel(), effects: (__p2).toModel())
        case .erasedClosure(params: let __p0, returnType: let __p1, effects: let __p2):
            return .erasedClosure(params: (__p0).map { LilaFunctionParam(type: $0.type.toModel(), isTake: $0.isTake) }, returnType: (__p1).toModel(), effects: (__p2).toModel())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toModel(), effects: (__p1).toModel())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toModel())
        case .constant(let __p0):
            return .constant((__p0).toModel())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toModel())
        case .localComposite(let __p0):
            return .localComposite((__p0).toModel())
        case .inferred:
            return .inferred
        }
    }
}

extension LilaConstValue {
    func toCacheDTO() -> LilaCacheLilaConstValueDTO {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension LilaCacheLilaConstValueDTO {
    func toModel() -> LilaConstValue {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension SourceSpan {
    func toCacheDTO() -> LilaCacheSourceSpanDTO {
        LilaCacheSourceSpanDTO(
            file: self.file,
            line: self.line,
            column: self.column,
            length: self.length,
            endLine: self.endLine,
            endColumn: self.endColumn,
            utf8Offset: self.utf8Offset
        )
    }
}

extension LilaCacheSourceSpanDTO {
    func toModel() -> SourceSpan {
        SourceSpan(
            file: self.file,
            line: self.line,
            column: self.column,
            length: self.length,
            endLine: self.endLine,
            endColumn: self.endColumn,
            utf8Offset: self.utf8Offset
        )
    }
}
