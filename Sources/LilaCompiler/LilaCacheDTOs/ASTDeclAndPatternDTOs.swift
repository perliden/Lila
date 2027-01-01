// ASTDeclAndPatternDTOs.swift
//
// AST declaration, parameter, pattern, visibility, typespec, and capture DTOs.

import Foundation

// MARK: - DTO Records

indirect enum LilaCacheLilaArgMarkerDTO: Codable, Equatable, Hashable, Sendable {
    case none
    case mut
    case take
}

indirect enum LilaCacheLilaCallArgOriginDTO: Codable, Equatable, Hashable, Sendable {
    case source
    case defaultArg
    case typespecResolved
}

struct LilaCacheLilaCallArgDTO: Codable, Equatable, Hashable, Sendable {
    let label: String?
    let marker: LilaCacheLilaArgMarkerDTO
    let expr: LilaCacheLilaExprDTO
    let origin: LilaCacheLilaCallArgOriginDTO
}

struct LilaCacheLilaParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let isTake: Bool
    let isComptime: Bool
    let isMutable: Bool
    let defaultValue: LilaCacheLilaExprDTO?
    let isGenericTake: Bool
}

struct LilaCacheLilaMovedArgInfoDTO: Codable, Equatable, Hashable, Sendable {
    let index: Int
    let varName: String
}

struct LilaCacheLilaStructFieldDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
}

struct LilaCacheLilaUnionVariantDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let fields: [LilaCacheLilaStructFieldDTO]
}

indirect enum LilaCacheLilaPatternDTO: Codable, Equatable, Hashable, Sendable {
    case wildcard
    case identifier(String)
    case binding(String)
    case mutableBinding(String)
    case intLiteral(Int64)
    case boolLiteral(Bool)
    case stringLiteral(String)
    case variant(typeName: String?, name: String, subpatterns: [LilaCacheLilaPatternDTO])
    case tuple([LilaCacheLilaPatternDTO])
}

struct LilaCacheLilaMatchArmDTO: Codable, Equatable, Hashable, Sendable {
    let pattern: LilaCacheLilaPatternDTO
    let guardExpr: LilaCacheLilaExprDTO?
    let body: [LilaCacheLilaStmtDTO]
    let borrowedBindings: [String: LilaCacheLilaTypeDTO]
}

indirect enum LilaCacheLilaVisibilityDTO: Codable, Equatable, Hashable, Sendable {
    case `public`
    case `private`
    case `fileprivate`
    case isolated
}

struct LilaCacheLilaObjectFieldDTO: Codable, Equatable, Hashable, Sendable {
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutable: Bool
    let name: String
    let type: LilaCacheLilaTypeDTO
    let defaultValue: LilaCacheLilaExprDTO?
    let docComment: String?
    let allowedWarnings: UInt32
}

struct LilaCacheLilaObjectInitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let params: [LilaCacheLilaParamDTO]
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
}

struct LilaCacheLilaObjectDeinitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
}

struct LilaCacheLilaObjectMethodDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutating: Bool
    let isConsuming: Bool
    let name: String
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
    let isStatic: Bool
    let isStaticConstant: Bool
    let typeParams: [LilaCacheLilaTypeParamDTO]
}

struct LilaCacheLilaTypespecRefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let typeArgs: [LilaCacheLilaTypeDTO]
}

struct LilaCacheLilaTypespecDefaultBodyDTO: Codable, Equatable, Hashable, Sendable {
    let body: [LilaCacheLilaStmtDTO]
    let isSingleExprBody: Bool
    let helperName: String?
}

indirect enum LilaCacheLilaTypespecMemberDTO: Codable, Equatable, Hashable, Sendable {
    case method(annotations: LilaCacheLilaAnnotationsDTO, isMutating: Bool, isConsuming: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, defaultImpl: LilaCacheLilaTypespecDefaultBodyDTO?)
    case field(isMutable: Bool, name: String, type: LilaCacheLilaTypeDTO)
    case operatorReq(annotations: LilaCacheLilaAnnotationsDTO, op: LilaCacheLilaOperatorSymbolDTO, params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, defaultImpl: LilaCacheLilaTypespecDefaultBodyDTO?)
    case associatedType(name: String, constraint: LilaCacheLilaTypespecExprDTO?)
    case staticMethod(annotations: LilaCacheLilaAnnotationsDTO, name: String, typeParams: [LilaCacheLilaTypeParamDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, defaultImpl: LilaCacheLilaTypespecDefaultBodyDTO?)
    case staticConstant(name: String, type: LilaCacheLilaTypeDTO)
}

indirect enum LilaCacheLilaTypespecExprDTO: Codable, Equatable, Hashable, Sendable {
    case named(name: String, typeArgs: [LilaCacheLilaTypeDTO])
    case behavioral(members: [LilaCacheLilaTypespecMemberDTO])
    case callable(tier: CallableTier, annotations: LilaCacheLilaAnnotationsDTO, params: [LilaCacheLilaFunctionParamDTO], returnType: LilaCacheLilaTypeDTO)
    case intersection(LilaCacheLilaTypespecExprDTO, LilaCacheLilaTypespecExprDTO)
    case union(LilaCacheLilaTypespecExprDTO, LilaCacheLilaTypespecExprDTO)
}

indirect enum LilaCacheLilaGenericParamKindDTO: Codable, Equatable, Hashable, Sendable {
    case type
    case comptimeValue(LilaCacheLilaTypeDTO)
    case comptimeFunction(LilaCacheLilaTypeDTO)
}

struct LilaCacheLilaTypeParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let constraint: LilaCacheLilaTypespecExprDTO?
    let kind: LilaCacheLilaGenericParamKindDTO
    let allowsLocal: Bool
}

struct LilaCacheLilaAssociatedTypeBindingDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let allowedWarnings: UInt32
}

struct LilaCacheLilaOperatorDeclDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let op: LilaCacheLilaOperatorSymbolDTO
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
}

struct LilaCacheLilaFieldInitDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let expr: LilaCacheLilaExprDTO
}

indirect enum LilaCacheLilaCaptureSpecDTO: Codable, Equatable, Hashable, Sendable {
    case copyPath([String])
    case moveVar(String)
    case mutVarCopy(String)
    case mutBorrowPath([String])
    case aliasExpr(alias: String, expr: LilaCacheLilaExprDTO, isMutable: Bool)
}

struct LilaCacheLilaLoweredCaptureDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let initExpr: LilaCacheLilaExprDTO
    let isOwnedMove: Bool
    let isMutable: Bool
}

struct LilaCacheLilaOpenItemDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let alias: String?
}

indirect enum LilaCacheLilaOpenKindDTO: Codable, Equatable, Hashable, Sendable {
    case all
    case moduleAlias(String)
    case selective([LilaCacheLilaOpenItemDTO])
}

indirect enum LilaCacheLilaForEachModeDTO: Codable, Equatable, Hashable, Sendable {
    case value
    case mutableValue
    case localBorrow
    case localMutBorrow
}

// MARK: - Mapping Codecs

extension LilaArgMarker {
    func toCacheDTO() -> LilaCacheLilaArgMarkerDTO {
        switch self {
        case .none:
            return .none
        case .mut:
            return .mut
        case .take:
            return .take
        }
    }
}

extension LilaCacheLilaArgMarkerDTO {
    func toModel() -> LilaArgMarker {
        switch self {
        case .none:
            return .none
        case .mut:
            return .mut
        case .take:
            return .take
        }
    }
}

extension LilaCallArgOrigin {
    func toCacheDTO() -> LilaCacheLilaCallArgOriginDTO {
        switch self {
        case .source:
            return .source
        case .defaultArg:
            return .defaultArg
        case .typespecResolved:
            return .typespecResolved
        }
    }
}

extension LilaCacheLilaCallArgOriginDTO {
    func toModel() -> LilaCallArgOrigin {
        switch self {
        case .source:
            return .source
        case .defaultArg:
            return .defaultArg
        case .typespecResolved:
            return .typespecResolved
        }
    }
}

extension LilaCallArg {
    func toCacheDTO() -> LilaCacheLilaCallArgDTO {
        LilaCacheLilaCallArgDTO(
            label: self.label,
            marker: (self.marker).toCacheDTO(),
            expr: (self.expr).toCacheDTO(),
            origin: (self.origin).toCacheDTO()
        )
    }
}

extension LilaCacheLilaCallArgDTO {
    func toModel() -> LilaCallArg {
        LilaCallArg(
            label: self.label,
            marker: (self.marker).toModel(),
            expr: (self.expr).toModel(),
            origin: (self.origin).toModel()
        )
    }
}

extension LilaParam {
    func toCacheDTO() -> LilaCacheLilaParamDTO {
        LilaCacheLilaParamDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            isTake: self.isTake,
            isComptime: self.isComptime,
            isMutable: self.isMutable,
            defaultValue: (self.defaultValue).map { __v29 in (__v29).toCacheDTO() },
            isGenericTake: self.isGenericTake
        )
    }
}

extension LilaCacheLilaParamDTO {
    func toModel() -> LilaParam {
        LilaParam(
            name: self.name,
            type: (self.type).toModel(),
            isTake: self.isTake,
            isComptime: self.isComptime,
            isMutable: self.isMutable,
            defaultValue: (self.defaultValue).map { __v30 in (__v30).toModel() },
            isGenericTake: self.isGenericTake
        )
    }
}

extension LilaMovedArgInfo {
    func toCacheDTO() -> LilaCacheLilaMovedArgInfoDTO {
        LilaCacheLilaMovedArgInfoDTO(
            index: self.index,
            varName: self.varName
        )
    }
}

extension LilaCacheLilaMovedArgInfoDTO {
    func toModel() -> LilaMovedArgInfo {
        LilaMovedArgInfo(
            index: self.index,
            varName: self.varName
        )
    }
}

extension LilaStructField {
    func toCacheDTO() -> LilaCacheLilaStructFieldDTO {
        LilaCacheLilaStructFieldDTO(
            name: self.name,
            type: (self.type).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStructFieldDTO {
    func toModel() -> LilaStructField {
        LilaStructField(
            name: self.name,
            type: (self.type).toModel()
        )
    }
}

extension LilaUnionVariant {
    func toCacheDTO() -> LilaCacheLilaUnionVariantDTO {
        LilaCacheLilaUnionVariantDTO(
            name: self.name,
            fields: (self.fields).map { __v31 in (__v31).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaUnionVariantDTO {
    func toModel() -> LilaUnionVariant {
        LilaUnionVariant(
            name: self.name,
            fields: (self.fields).map { __v32 in (__v32).toModel() }
        )
    }
}

extension LilaPattern {
    func toCacheDTO() -> LilaCacheLilaPatternDTO {
        switch self {
        case .wildcard:
            return .wildcard
        case .identifier(let __p0):
            return .identifier(__p0)
        case .binding(let __p0):
            return .binding(__p0)
        case .mutableBinding(let __p0):
            return .mutableBinding(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .boolLiteral(let __p0):
            return .boolLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .variant(typeName: let __p0, name: let __p1, subpatterns: let __p2):
            return .variant(typeName: __p0, name: __p1, subpatterns: (__p2).map { __v33 in (__v33).toCacheDTO() })
        case .tuple(let __p0):
            return .tuple((__p0).map { __v34 in (__v34).toCacheDTO() })
        }
    }
}

extension LilaCacheLilaPatternDTO {
    func toModel() -> LilaPattern {
        switch self {
        case .wildcard:
            return .wildcard
        case .identifier(let __p0):
            return .identifier(__p0)
        case .binding(let __p0):
            return .binding(__p0)
        case .mutableBinding(let __p0):
            return .mutableBinding(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .boolLiteral(let __p0):
            return .boolLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .variant(typeName: let __p0, name: let __p1, subpatterns: let __p2):
            return .variant(typeName: __p0, name: __p1, subpatterns: (__p2).map { __v35 in (__v35).toModel() })
        case .tuple(let __p0):
            return .tuple((__p0).map { __v36 in (__v36).toModel() })
        }
    }
}

extension LilaMatchArm {
    func toCacheDTO() -> LilaCacheLilaMatchArmDTO {
        LilaCacheLilaMatchArmDTO(
            pattern: (self.pattern).toCacheDTO(),
            guardExpr: (self.guardExpr).map { __v37 in (__v37).toCacheDTO() },
            body: (self.body).map { __v38 in (__v38).toCacheDTO() },
            borrowedBindings: Dictionary(uniqueKeysWithValues: (self.borrowedBindings).map { (__v39, __v40) in (__v39, (__v40).toCacheDTO()) })
        )
    }
}

extension LilaCacheLilaMatchArmDTO {
    func toModel() -> LilaMatchArm {
        LilaMatchArm(
            pattern: (self.pattern).toModel(),
            guardExpr: (self.guardExpr).map { __v41 in (__v41).toModel() },
            body: (self.body).map { __v42 in (__v42).toModel() },
            borrowedBindings: Dictionary(uniqueKeysWithValues: (self.borrowedBindings).map { (__v43, __v44) in (__v43, (__v44).toModel()) })
        )
    }
}

extension LilaVisibility {
    func toCacheDTO() -> LilaCacheLilaVisibilityDTO {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension LilaCacheLilaVisibilityDTO {
    func toModel() -> LilaVisibility {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension LilaObjectField {
    func toCacheDTO() -> LilaCacheLilaObjectFieldDTO {
        LilaCacheLilaObjectFieldDTO(
            visibility: (self.visibility).toCacheDTO(),
            isMutable: self.isMutable,
            name: self.name,
            type: (self.type).toCacheDTO(),
            defaultValue: (self.defaultValue).map { __v45 in (__v45).toCacheDTO() },
            docComment: self.docComment,
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheLilaObjectFieldDTO {
    func toModel() -> LilaObjectField {
        LilaObjectField(
            visibility: (self.visibility).toModel(),
            isMutable: self.isMutable,
            name: self.name,
            type: (self.type).toModel(),
            defaultValue: (self.defaultValue).map { __v46 in (__v46).toModel() },
            docComment: self.docComment,
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension LilaObjectInit {
    func toCacheDTO() -> LilaCacheLilaObjectInitDTO {
        LilaCacheLilaObjectInitDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            params: (self.params).map { __v47 in (__v47).toCacheDTO() },
            body: (self.body).map { __v48 in (__v48).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v49 in (__v49).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaObjectInitDTO {
    func toModel() -> LilaObjectInit {
        LilaObjectInit(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            params: (self.params).map { __v50 in (__v50).toModel() },
            body: (self.body).map { __v51 in (__v51).toModel() },
            whereDecls: (self.whereDecls).map { __v52 in (__v52).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaObjectDeinit {
    func toCacheDTO() -> LilaCacheLilaObjectDeinitDTO {
        LilaCacheLilaObjectDeinitDTO(
            annotations: (self.annotations).toCacheDTO(),
            body: (self.body).map { __v53 in (__v53).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v54 in (__v54).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaObjectDeinitDTO {
    func toModel() -> LilaObjectDeinit {
        LilaObjectDeinit(
            annotations: (self.annotations).toModel(),
            body: (self.body).map { __v55 in (__v55).toModel() },
            whereDecls: (self.whereDecls).map { __v56 in (__v56).toModel() }
        )
    }
}

extension LilaObjectMethod {
    func toCacheDTO() -> LilaCacheLilaObjectMethodDTO {
        LilaCacheLilaObjectMethodDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            isMutating: self.isMutating,
            isConsuming: self.isConsuming,
            name: self.name,
            params: (self.params).map { __v57 in (__v57).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v58 in (__v58).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v59 in (__v59).toCacheDTO() },
            docComment: self.docComment,
            isStatic: self.isStatic,
            isStaticConstant: self.isStaticConstant,
            typeParams: self.typeParams.map { $0.toCacheDTO() }
        )
    }
}

extension LilaCacheLilaObjectMethodDTO {
    func toModel() -> LilaObjectMethod {
        LilaObjectMethod(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            receiverKind: MethodReceiverKind.from(isMutating: self.isMutating, isConsuming: self.isConsuming),
            name: self.name,
            params: (self.params).map { __v60 in (__v60).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v61 in (__v61).toModel() },
            whereDecls: (self.whereDecls).map { __v62 in (__v62).toModel() },
            docComment: self.docComment,
            isStatic: self.isStatic,
            isStaticConstant: self.isStaticConstant,
            typeParams: self.typeParams.map { $0.toModel() }
        )
    }
}

extension LilaTypespecRef {
    func toCacheDTO() -> LilaCacheLilaTypespecRefDTO {
        LilaCacheLilaTypespecRefDTO(
            name: self.name,
            typeArgs: (self.typeArgs).map { __v63 in (__v63).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypespecRefDTO {
    func toModel() -> LilaTypespecRef {
        LilaTypespecRef(
            name: self.name,
            typeArgs: (self.typeArgs).map { __v64 in (__v64).toModel() }
        )
    }
}

extension LilaTypespecDefaultBody {
    func toCacheDTO() -> LilaCacheLilaTypespecDefaultBodyDTO {
        LilaCacheLilaTypespecDefaultBodyDTO(
            body: body.map { $0.toCacheDTO() },
            isSingleExprBody: isSingleExprBody,
            helperName: helperName
        )
    }
}

extension LilaCacheLilaTypespecDefaultBodyDTO {
    func toModel() -> LilaTypespecDefaultBody {
        LilaTypespecDefaultBody(
            body: body.map { $0.toModel() },
            isSingleExprBody: isSingleExprBody,
            helperName: helperName
        )
    }
}

extension LilaTypespecMember {
    func toCacheDTO() -> LilaCacheLilaTypespecMemberDTO {
        switch self {
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .method(
                annotations: annotations.toCacheDTO(),
                isMutating: isMutating,
                isConsuming: isConsuming,
                name: name,
                typeParams: typeParams.map { $0.toCacheDTO() },
                params: params.map { $0.toCacheDTO() },
                returnType: returnType.toCacheDTO(),
                defaultImpl: defaultImpl?.toCacheDTO()
            )
        case .field(let isMutable, let name, let type):
            return .field(isMutable: isMutable, name: name, type: type.toCacheDTO())
        case .operatorReq(let annotations, let op, let params, let returnType, let defaultImpl):
            return .operatorReq(
                annotations: annotations.toCacheDTO(),
                op: op.toCacheDTO(),
                params: params.map { $0.toCacheDTO() },
                returnType: returnType.toCacheDTO(),
                defaultImpl: defaultImpl?.toCacheDTO()
            )
        case .associatedType(let name, let constraint):
            return .associatedType(name: name, constraint: constraint?.toCacheDTO())
        case .staticMethod(let annotations, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .staticMethod(
                annotations: annotations.toCacheDTO(),
                name: name,
                typeParams: typeParams.map { $0.toCacheDTO() },
                params: params.map { $0.toCacheDTO() },
                returnType: returnType.toCacheDTO(),
                defaultImpl: defaultImpl?.toCacheDTO()
            )
        case .staticConstant(let name, let type):
            return .staticConstant(name: name, type: type.toCacheDTO())
        }
    }
}

extension LilaCacheLilaTypespecMemberDTO {
    func toModel() -> LilaTypespecMember {
        switch self {
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .method(
                annotations: annotations.toModel(),
                isMutating: isMutating,
                isConsuming: isConsuming,
                name: name,
                typeParams: typeParams.map { $0.toModel() },
                params: params.map { $0.toModel() },
                returnType: returnType.toModel(),
                defaultImpl: defaultImpl?.toModel()
            )
        case .field(let isMutable, let name, let type):
            return .field(isMutable: isMutable, name: name, type: type.toModel())
        case .operatorReq(let annotations, let op, let params, let returnType, let defaultImpl):
            return .operatorReq(
                annotations: annotations.toModel(),
                op: op.toModel(),
                params: params.map { $0.toModel() },
                returnType: returnType.toModel(),
                defaultImpl: defaultImpl?.toModel()
            )
        case .associatedType(let name, let constraint):
            return .associatedType(name: name, constraint: constraint?.toModel())
        case .staticMethod(let annotations, let name, let typeParams, let params, let returnType, let defaultImpl):
            return .staticMethod(
                annotations: annotations.toModel(),
                name: name,
                typeParams: typeParams.map { $0.toModel() },
                params: params.map { $0.toModel() },
                returnType: returnType.toModel(),
                defaultImpl: defaultImpl?.toModel()
            )
        case .staticConstant(let name, let type):
            return .staticConstant(name: name, type: type.toModel())
        }
    }
}

extension LilaTypespecExpr {
    func toCacheDTO() -> LilaCacheLilaTypespecExprDTO {
        switch self {
        case .named(name: let __p0, typeArgs: let __p1):
            return .named(name: __p0, typeArgs: (__p1).map { __v71 in (__v71).toCacheDTO() })
        case .behavioral(members: let __p0):
            return .behavioral(members: (__p0).map { __v72 in (__v72).toCacheDTO() })
        case .callable(tier: let __t, annotations: let __p0, params: let __p1, returnType: let __p2):
            return .callable(tier: __t, annotations: (__p0).toCacheDTO(), params: (__p1).map { LilaCacheLilaFunctionParamDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) }, returnType: (__p2).toCacheDTO())
        case .intersection(let __p0, let __p1):
            return .intersection((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .union(let __p0, let __p1):
            return .union((__p0).toCacheDTO(), (__p1).toCacheDTO())
        }
    }
}

extension LilaCacheLilaTypespecExprDTO {
    func toModel() -> LilaTypespecExpr {
        switch self {
        case .named(name: let __p0, typeArgs: let __p1):
            return .named(name: __p0, typeArgs: (__p1).map { __v73 in (__v73).toModel() })
        case .behavioral(members: let __p0):
            return .behavioral(members: (__p0).map { __v74 in (__v74).toModel() })
        case .callable(tier: let __t, annotations: let __p0, params: let __p1, returnType: let __p2):
            return .callable(tier: __t, annotations: (__p0).toModel(), params: (__p1).map { LilaFunctionParam(type: $0.type.toModel(), isTake: $0.isTake) }, returnType: (__p2).toModel())
        case .intersection(let __p0, let __p1):
            return .intersection((__p0).toModel(), (__p1).toModel())
        case .union(let __p0, let __p1):
            return .union((__p0).toModel(), (__p1).toModel())
        }
    }
}

extension LilaGenericParamKind {
    func toCacheDTO() -> LilaCacheLilaGenericParamKindDTO {
        switch self {
        case .type:
            return .type
        case .comptimeValue(let __p0):
            return .comptimeValue((__p0).toCacheDTO())
        case .comptimeFunction(let __p0):
            return .comptimeFunction((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheLilaGenericParamKindDTO {
    func toModel() -> LilaGenericParamKind {
        switch self {
        case .type:
            return .type
        case .comptimeValue(let __p0):
            return .comptimeValue((__p0).toModel())
        case .comptimeFunction(let __p0):
            return .comptimeFunction((__p0).toModel())
        }
    }
}

extension LilaTypeParam {
    func toCacheDTO() -> LilaCacheLilaTypeParamDTO {
        LilaCacheLilaTypeParamDTO(
            name: self.name,
            constraint: (self.constraint).map { __v75 in (__v75).toCacheDTO() },
            kind: (self.kind).toCacheDTO(),
            allowsLocal: self.allowsLocal
        )
    }
}

extension LilaCacheLilaTypeParamDTO {
    func toModel() -> LilaTypeParam {
        LilaTypeParam(
            name: self.name,
            constraint: (self.constraint).map { __v76 in (__v76).toModel() },
            kind: (self.kind).toModel(),
            allowsLocal: self.allowsLocal
        )
    }
}

extension LilaAssociatedTypeBinding {
    func toCacheDTO() -> LilaCacheLilaAssociatedTypeBindingDTO {
        LilaCacheLilaAssociatedTypeBindingDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheLilaAssociatedTypeBindingDTO {
    func toModel() -> LilaAssociatedTypeBinding {
        LilaAssociatedTypeBinding(
            name: self.name,
            type: (self.type).toModel(),
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension LilaOperatorDecl {
    func toCacheDTO() -> LilaCacheLilaOperatorDeclDTO {
        LilaCacheLilaOperatorDeclDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            op: (self.op).toCacheDTO(),
            params: (self.params).map { __v77 in (__v77).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v78 in (__v78).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v79 in (__v79).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaOperatorDeclDTO {
    func toModel() -> LilaOperatorDecl {
        LilaOperatorDecl(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            op: (self.op).toModel(),
            params: (self.params).map { __v80 in (__v80).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v81 in (__v81).toModel() },
            whereDecls: (self.whereDecls).map { __v82 in (__v82).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaFieldInit {
    func toCacheDTO() -> LilaCacheLilaFieldInitDTO {
        LilaCacheLilaFieldInitDTO(
            name: self.name,
            expr: (self.expr).toCacheDTO()
        )
    }
}

extension LilaCacheLilaFieldInitDTO {
    func toModel() -> LilaFieldInit {
        LilaFieldInit(
            name: self.name,
            expr: (self.expr).toModel()
        )
    }
}

extension LilaCaptureSpec {
    func toCacheDTO() -> LilaCacheLilaCaptureSpecDTO {
        switch self {
        case .copyPath(let __p0):
            return .copyPath(__p0)
        case .moveVar(let __p0):
            return .moveVar(__p0)
        case .mutVarCopy(let __p0):
            return .mutVarCopy(__p0)
        case .mutBorrowPath(let __p0):
            return .mutBorrowPath(__p0)
        case .aliasExpr(alias: let __p0, expr: let __p1, isMutable: let __p2):
            return .aliasExpr(alias: __p0, expr: __p1.toCacheDTO(), isMutable: __p2)
        }
    }
}

extension LilaCacheLilaCaptureSpecDTO {
    func toModel() -> LilaCaptureSpec {
        switch self {
        case .copyPath(let __p0):
            return .copyPath(__p0)
        case .moveVar(let __p0):
            return .moveVar(__p0)
        case .mutVarCopy(let __p0):
            return .mutVarCopy(__p0)
        case .mutBorrowPath(let __p0):
            return .mutBorrowPath(__p0)
        case .aliasExpr(alias: let __p0, expr: let __p1, isMutable: let __p2):
            return .aliasExpr(alias: __p0, expr: __p1.toModel(), isMutable: __p2)
        }
    }
}

extension LilaLoweredCapture {
    func toCacheDTO() -> LilaCacheLilaLoweredCaptureDTO {
        LilaCacheLilaLoweredCaptureDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            initExpr: (self.initExpr).toCacheDTO(),
            isOwnedMove: self.isOwnedMove,
            isMutable: self.isMutable
        )
    }
}

extension LilaCacheLilaLoweredCaptureDTO {
    func toModel() -> LilaLoweredCapture {
        LilaLoweredCapture(
            name: self.name,
            type: (self.type).toModel(),
            initExpr: (self.initExpr).toModel(),
            isOwnedMove: self.isOwnedMove,
            isMutable: self.isMutable
        )
    }
}

extension LilaOpenItem {
    func toCacheDTO() -> LilaCacheLilaOpenItemDTO {
        LilaCacheLilaOpenItemDTO(
            name: self.name,
            alias: self.alias
        )
    }
}

extension LilaCacheLilaOpenItemDTO {
    func toModel() -> LilaOpenItem {
        LilaOpenItem(
            name: self.name,
            alias: self.alias
        )
    }
}

extension LilaOpenKind {
    func toCacheDTO() -> LilaCacheLilaOpenKindDTO {
        switch self {
        case .all:
            return .all
        case .moduleAlias(let __p0):
            return .moduleAlias(__p0)
        case .selective(let __p0):
            return .selective((__p0).map { __v83 in (__v83).toCacheDTO() })
        }
    }
}

extension LilaCacheLilaOpenKindDTO {
    func toModel() -> LilaOpenKind {
        switch self {
        case .all:
            return .all
        case .moduleAlias(let __p0):
            return .moduleAlias(__p0)
        case .selective(let __p0):
            return .selective((__p0).map { __v84 in (__v84).toModel() })
        }
    }
}

extension LilaForEachMode {
    func toCacheDTO() -> LilaCacheLilaForEachModeDTO {
        switch self {
        case .value:
            return .value
        case .mutableValue:
            return .mutableValue
        case .localBorrow:
            return .localBorrow
        case .localMutBorrow:
            return .localMutBorrow
        }
    }
}

extension LilaCacheLilaForEachModeDTO {
    func toModel() -> LilaForEachMode {
        switch self {
        case .value:
            return .value
        case .mutableValue:
            return .mutableValue
        case .localBorrow:
            return .localBorrow
        case .localMutBorrow:
            return .localMutBorrow
        }
    }
}
