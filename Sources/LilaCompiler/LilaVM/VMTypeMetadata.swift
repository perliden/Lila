// VMTypeMetadata.swift
//
// Precomputed numeric type/variant/field metadata for VM hot paths. Built once
// from a `BytecodeModule`'s IR-owned layout metadata so runtime formatting,
// equality, intrinsic materialization, channel result construction, and
// comptime reflection never repeat string-keyed layout/field/variant lookups
// or sniff stdlib layout names.

import Foundation

struct VMStructTypeInfo: Equatable, Sendable {
    enum DisplayKind: Equatable, Sendable {
        case regular
        case tuple
        case range(startField: Int?, endField: Int?)
        case closedRange(startField: Int?, endField: Int?)
    }

    let typeID: IRTypeID
    let name: String
    let fieldNames: [String]
    let displayKind: DisplayKind
}

struct VMObjectTypeInfo: Equatable, Sendable {
    enum DisplayKind: Equatable, Sendable {
        case regular
        case array(storageField: Int?, lengthField: Int?, capacityField: Int?)
        case fixedArray(storageField: Int?)
        case slice(bufferField: Int?, offsetField: Int?, lengthField: Int?)
        case mutSlice(bufferField: Int?, offsetField: Int?, lengthField: Int?)
        case stringSlice(baseField: Int?, byteOffsetField: Int?, byteLengthField: Int?)
    }

    let typeID: IRTypeID
    let name: String
    let fieldNames: [String]
    let handleField: Int?
    let displayKind: DisplayKind
    /// Deterministic method order derived from `IRObjectLayout.orderedMethods`.
    let orderedMethodNames: [String]
    let orderedMethodFuncIDs: [IRFuncID]
}

struct VMUnionTypeInfo: Equatable, Sendable {
    let typeID: IRTypeID
    let name: String
    let variantNames: [String]
    let variantFieldNames: [[String]]
    /// Deterministic method order derived from `IRUnionLayout.orderedMethods`.
    let orderedMethodNames: [String]
    let orderedMethodFuncIDs: [IRFuncID]
}

struct VMOptionalStringMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let someVariant: Int
    let noneVariant: Int
}

struct VMResultMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let okVariant: Int
    let errVariant: Int
}

struct VMObjectFieldMetadata: Equatable, Sendable {
    let objectID: IRTypeID
    let storageField: Int
    let lengthField: Int?
    let capacityField: Int?
}

struct VMChannelSendMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let sentVariant: Int
    let disconnectedVariant: Int
}

struct VMChannelTrySendMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let sentVariant: Int
    let fullVariant: Int
    let disconnectedVariant: Int
}

struct VMChannelRecvMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let valueVariant: Int
    let closedVariant: Int
}

struct VMChannelTryRecvMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let valueVariant: Int
    let emptyVariant: Int
    let closedVariant: Int
}

struct VMChannelElementMetadata: Equatable, Sendable {
    let send: VMChannelSendMetadata?
    let trySend: VMChannelTrySendMetadata?
    let recv: VMChannelRecvMetadata?
    let tryRecv: VMChannelTryRecvMetadata?
    let handleTupleStructID: IRTypeID?
}

private struct VMChannelElementMetadataBuilder {
    var send: VMChannelSendMetadata?
    var trySend: VMChannelTrySendMetadata?
    var recv: VMChannelRecvMetadata?
    var tryRecv: VMChannelTryRecvMetadata?

    func build(handleTupleStructID: IRTypeID?) -> VMChannelElementMetadata {
        VMChannelElementMetadata(
            send: send,
            trySend: trySend,
            recv: recv,
            tryRecv: tryRecv,
            handleTupleStructID: handleTupleStructID
        )
    }
}

enum VMReflectSideEffectVariant: Equatable, Sendable {
    case pure
    case contained
    case effect(LilaEffect)
    case unknown(String)
}

struct VMReflectSideEffectMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let pureVariant: Int?
    let containedVariant: Int?
    let variantIndicesByEffect: [LilaEffect: Int]
    let variantsByIndex: [VMReflectSideEffectVariant]
}

struct VMReflectPointerAccessMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let singleVariant: Int?
    let multipleVariant: Int?
    let syncVariant: Int?
    let isolatedVariant: Int?
    let localVariant: Int?
    let notAPointerVariant: Int?
}

struct VMReflectParamAccessMetadata: Equatable, Sendable {
    let unionID: IRTypeID
    let valueVariant: Int?
    let takeVariant: Int?
    let singleVariant: Int?
    let multipleVariant: Int?
    let syncVariant: Int?
    let isolatedVariant: Int?
    let localVariant: Int?

    func variantIndex(for access: String) -> Int? {
        switch access {
        case "value": return valueVariant
        case "take": return takeVariant
        case "single": return singleVariant
        case "multiple": return multipleVariant
        case "sync": return syncVariant
        case "isolated": return isolatedVariant
        case "local": return localVariant
        default: return nil
        }
    }
}

struct VMTypeMetadata: Equatable, Sendable {
    let structs: [VMStructTypeInfo]
    let objects: [VMObjectTypeInfo]
    let unions: [VMUnionTypeInfo]

    let optionalString: VMOptionalStringMetadata?
    let resultStringFsError: VMResultMetadata?
    let resultVoidFsError: VMResultMetadata?
    let resultArrayStringFsError: VMResultMetadata?
    let fsErrorUnionID: IRTypeID?
    let fsErrorVariantCount: Int
    let fsErrorVariantIndexByCode: [LilaFsErrorCode: Int]
    let arrayStringObject: VMObjectFieldMetadata?

    let arrayElementTypeByLayoutName: [String: LilaType]
    let arrayObjectByElementType: [LilaType: VMObjectFieldMetadata]
    let channelResultsByElementType: [LilaType: VMChannelElementMetadata]
    let channelResultsByMangledType: [String: VMChannelElementMetadata]

    let reflectSideEffect: VMReflectSideEffectMetadata?
    let reflectPointerAccess: VMReflectPointerAccessMetadata?
    let reflectParamAccess: VMReflectParamAccessMetadata?

    init(module: BytecodeModule) {
        structs = module.structs.map(Self.buildStructInfo)
        objects = module.objects.map(Self.buildObjectInfo)
        unions = module.unions.map(Self.buildUnionInfo)

        var optionalString: VMOptionalStringMetadata?
        var resultStringFsError: VMResultMetadata?
        var resultVoidFsError: VMResultMetadata?
        var resultArrayStringFsError: VMResultMetadata?
        var fsErrorUnionID: IRTypeID?
        var fsErrorVariantCount = 0
        var fsErrorVariantIndexByCode: [LilaFsErrorCode: Int] = [:]
        var reflectSideEffect: VMReflectSideEffectMetadata?
        var reflectPointerAccess: VMReflectPointerAccessMetadata?
        var reflectParamAccess: VMReflectParamAccessMetadata?
        var channelBuilders: [String: VMChannelElementMetadataBuilder] = [:]
        var channelTypesByMangled: [String: [LilaType]] = [:]
        func registerChannelType(_ type: LilaType) {
            let key = type.mangledName
            var existing = channelTypesByMangled[key] ?? []
            if !existing.contains(type) {
                existing.append(type)
            }
            channelTypesByMangled[key] = existing
        }

        for layout in module.unions {
            guard let specialKind = layout.specialKind else { continue }
            let roles = layout.variantRoles
            switch specialKind {
            case .optional:
                if let some = roles.some,
                   let none = roles.none,
                   layout.variants.indices.contains(some),
                   layout.variants.indices.contains(none),
                   layout.variants[some].fields.first?.type == .string {
                    optionalString = VMOptionalStringMetadata(
                        unionID: layout.id,
                        someVariant: some,
                        noneVariant: none
                    )
                }
            case .result:
                if let ok = roles.ok,
                   let err = roles.err,
                   layout.variants.indices.contains(ok),
                   layout.variants.indices.contains(err),
                   Self.isFsErrorFieldType(layout.variants[err].fields.first?.type) {
                    let metadata = VMResultMetadata(unionID: layout.id, okVariant: ok, errVariant: err)
                    switch Self.resultOkShape(layout.variants[ok]) {
                    case .string?:
                        resultStringFsError = metadata
                    case .void?:
                        resultVoidFsError = metadata
                    case .arrayString?:
                        resultArrayStringFsError = metadata
                    case nil:
                        break
                    }
                }
            case .fsError:
                fsErrorUnionID = layout.id
                fsErrorVariantCount = layout.variants.count
                for (idx, role) in roles.fsErrorRoles.enumerated() {
                    guard layout.variants.indices.contains(idx), let role else { continue }
                    fsErrorVariantIndexByCode[Self.fsErrorCode(for: role)] = idx
                }
            case .channelSendResult, .channelTrySendResult,
                 .channelRecvResult, .channelTryRecvResult:
                guard let elementDescriptor = roles.channelElementType else { continue }
                let elementType = elementDescriptor.toLilaType()
                let channelKey = elementType.mangledName
                registerChannelType(elementType)
                var builder = channelBuilders[channelKey] ?? VMChannelElementMetadataBuilder()
                switch specialKind {
                case .channelSendResult:
                    if let sent = roles.sent, let disconnected = roles.disconnected {
                        builder.send = VMChannelSendMetadata(
                            unionID: layout.id,
                            sentVariant: sent,
                            disconnectedVariant: disconnected
                        )
                    }
                case .channelTrySendResult:
                    if let sent = roles.sent, let full = roles.full, let disconnected = roles.disconnected {
                        builder.trySend = VMChannelTrySendMetadata(
                            unionID: layout.id,
                            sentVariant: sent,
                            fullVariant: full,
                            disconnectedVariant: disconnected
                        )
                    }
                case .channelRecvResult:
                    if let value = roles.value, let closed = roles.closed {
                        builder.recv = VMChannelRecvMetadata(
                            unionID: layout.id,
                            valueVariant: value,
                            closedVariant: closed
                        )
                    }
                case .channelTryRecvResult:
                    if let value = roles.value, let empty = roles.empty, let closed = roles.closed {
                        builder.tryRecv = VMChannelTryRecvMetadata(
                            unionID: layout.id,
                            valueVariant: value,
                            emptyVariant: empty,
                            closedVariant: closed
                        )
                    }
                case .optional, .result, .fsError, .reflectSideEffect, .reflectPointerAccess, .reflectParamAccess:
                    break
                }
                channelBuilders[channelKey] = builder
            case .reflectSideEffect:
                var variantsByIndex: [VMReflectSideEffectVariant] = []
                var indicesByEffect: [LilaEffect: Int] = [:]
                let rolesByIndex = roles.reflectSideEffectRoles
                if rolesByIndex.count == layout.variants.count {
                    for (idx, role) in rolesByIndex.enumerated() {
                        switch role {
                        case .pure:
                            variantsByIndex.append(.pure)
                        case .contained:
                            variantsByIndex.append(.contained)
                        case .effect(let irEffect):
                            let effect = irEffect.lilaEffect
                            indicesByEffect[effect] = idx
                            variantsByIndex.append(.effect(effect))
                        case .unknown:
                            variantsByIndex.append(.unknown(layout.variants[idx].name))
                        }
                    }
                }
                reflectSideEffect = VMReflectSideEffectMetadata(
                    unionID: layout.id,
                    pureVariant: roles.pure,
                    containedVariant: roles.contained,
                    variantIndicesByEffect: indicesByEffect,
                    variantsByIndex: variantsByIndex
                )
            case .reflectPointerAccess:
                reflectPointerAccess = VMReflectPointerAccessMetadata(
                    unionID: layout.id,
                    singleVariant: roles.single,
                    multipleVariant: roles.multiple,
                    syncVariant: roles.sync,
                    isolatedVariant: roles.isolated,
                    localVariant: roles.local,
                    notAPointerVariant: roles.notAPointer
                )
            case .reflectParamAccess:
                reflectParamAccess = VMReflectParamAccessMetadata(
                    unionID: layout.id,
                    valueVariant: roles.value,
                    takeVariant: roles.take,
                    singleVariant: roles.single,
                    multipleVariant: roles.multiple,
                    syncVariant: roles.sync,
                    isolatedVariant: roles.isolated,
                    localVariant: roles.local
                )
            }
        }
        self.optionalString = optionalString
        self.resultStringFsError = resultStringFsError
        self.resultVoidFsError = resultVoidFsError
        self.resultArrayStringFsError = resultArrayStringFsError
        self.fsErrorUnionID = fsErrorUnionID
        self.fsErrorVariantCount = fsErrorVariantCount
        self.fsErrorVariantIndexByCode = fsErrorVariantIndexByCode
        self.reflectSideEffect = reflectSideEffect
        self.reflectPointerAccess = reflectPointerAccess
        self.reflectParamAccess = reflectParamAccess

        var arrayElementTypes: [String: LilaType] = [:]
        var arrayObjectsByElement: [LilaType: VMObjectFieldMetadata] = [:]
        for (objectID, objectInfo) in objects.enumerated() {
            switch objectInfo.displayKind {
            case .array(let storageField, let lengthField, let capacityField):
                guard let storageField,
                      module.objects.indices.contains(objectID),
                      module.objects[objectID].fields.indices.contains(storageField),
                      case .buffer(let elementDescriptor) = module.objects[objectID].fields[storageField].type else {
                    continue
                }
                let elementType = elementDescriptor.toLilaType()
                arrayElementTypes[objectInfo.name] = elementType
                arrayObjectsByElement[elementType] = VMObjectFieldMetadata(
                    objectID: objectID,
                    storageField: storageField,
                    lengthField: lengthField,
                    capacityField: capacityField
                )
            case .fixedArray(let storageField):
                guard let storageField,
                      module.objects.indices.contains(objectID),
                      module.objects[objectID].fields.indices.contains(storageField),
                      case .buffer(let elementDescriptor) = module.objects[objectID].fields[storageField].type else {
                    continue
                }
                let elementType = elementDescriptor.toLilaType()
                arrayElementTypes[objectInfo.name] = elementType
            case .regular, .slice, .mutSlice, .stringSlice:
                continue
            }
        }
        arrayElementTypeByLayoutName = arrayElementTypes
        arrayObjectByElementType = arrayObjectsByElement
        arrayStringObject = arrayObjectsByElement[.string]

        for fn in module.functions {
            for op in fn.instructions {
                guard case .intrinsic(_, let intrinsic, let typeArgs, _) = op,
                      intrinsic.channelKind != nil,
                      let elementDescriptor = typeArgs.first else { continue }
                registerChannelType(elementDescriptor.toLilaType())
            }
        }
        var channels: [LilaType: VMChannelElementMetadata] = [:]
        var channelsByMangled: [String: VMChannelElementMetadata] = [:]
        for channelKey in channelTypesByMangled.keys.sorted() {
            let spellings = channelTypesByMangled[channelKey] ?? []
            guard let representative = spellings.first else { continue }
            let tupleType: LilaType = .tuple([.channelHandle(representative), .channelHandle(representative)])
            let tupleID = module.structIDByName[tupleType.mangledName]
            let builder = channelBuilders[channelKey] ?? VMChannelElementMetadataBuilder()
            let metadata = builder.build(handleTupleStructID: tupleID)
            channelsByMangled[channelKey] = metadata
            for spelling in spellings {
                channels[spelling] = metadata
            }
        }
        channelResultsByElementType = channels
        channelResultsByMangledType = channelsByMangled
    }

    private enum ResultOkShape {
        case string
        case void
        case arrayString
    }

    private static func isFsErrorFieldType(_ type: IRTypeDescriptor?) -> Bool {
        guard let type else { return false }
        if case .custom(let name) = type {
            return name == LilaStdlibNames.fsError
        }
        return false
    }

    private static func resultOkShape(_ variant: IRUnionVariantLayout) -> ResultOkShape? {
        if variant.fields.isEmpty { return .void }
        guard variant.fields.count == 1, let field = variant.fields.first else { return nil }
        if field.type == .void { return .void }
        if field.type == .string { return .string }
        let arrayStringName = LilaType.generic(name: LilaStdlibNames.array, args: [.string]).mangledName
        if field.type.toLilaType().mangledName == arrayStringName { return .arrayString }
        return nil
    }

    private static func fsErrorCode(for role: IRFsErrorVariantRole) -> LilaFsErrorCode {
        switch role {
        case .notFound: return .notFound
        case .permissionDenied: return .permissionDenied
        case .alreadyExists: return .alreadyExists
        case .isDirectory: return .isDirectory
        case .notDirectory: return .notDirectory
        case .invalidUtf8: return .invalidUtf8
        case .ioFailure: return .ioFailure
        }
    }

    private static func buildStructInfo(_ layout: IRStructLayout) -> VMStructTypeInfo {
        let fieldNames = layout.fields.map(\.name)
        let displayKind: VMStructTypeInfo.DisplayKind
        if layout.isTuple {
            displayKind = .tuple
        } else if let specialKind = layout.specialKind {
            switch specialKind {
            case .range:
                displayKind = .range(
                    startField: layout.fieldRoles.start,
                    endField: layout.fieldRoles.end
                )
            case .closedRange:
                displayKind = .closedRange(
                    startField: layout.fieldRoles.start,
                    endField: layout.fieldRoles.end
                )
            }
        } else {
            displayKind = .regular
        }
        return VMStructTypeInfo(
            typeID: layout.id,
            name: layout.name,
            fieldNames: fieldNames,
            displayKind: displayKind
        )
    }

    private static func buildObjectInfo(_ layout: IRObjectLayout) -> VMObjectTypeInfo {
        let fieldNames = layout.fields.map(\.name)
        let roles = layout.fieldRoles
        let displayKind: VMObjectTypeInfo.DisplayKind
        if let specialKind = layout.specialKind {
            switch specialKind {
            case .array:
                displayKind = .array(
                    storageField: roles.storage,
                    lengthField: roles.length,
                    capacityField: roles.capacity
                )
            case .fixedArray:
                displayKind = .fixedArray(storageField: roles.storage)
            case .slice:
                displayKind = .slice(
                    bufferField: roles.buffer,
                    offsetField: roles.offset,
                    lengthField: roles.length
                )
            case .mutSlice:
                displayKind = .mutSlice(
                    bufferField: roles.buffer,
                    offsetField: roles.offset,
                    lengthField: roles.length
                )
            case .stringSlice:
                displayKind = .stringSlice(
                    baseField: roles.base,
                    byteOffsetField: roles.byteOffset,
                    byteLengthField: roles.byteLength
                )
            case .channelEndpoint:
                displayKind = .regular
            }
        } else {
            displayKind = .regular
        }
        let ordered = layout.orderedMethods
        return VMObjectTypeInfo(
            typeID: layout.id,
            name: layout.name,
            fieldNames: fieldNames,
            handleField: roles.handle,
            displayKind: displayKind,
            orderedMethodNames: ordered.map(\.name),
            orderedMethodFuncIDs: ordered.map(\.funcID)
        )
    }

    private static func buildUnionInfo(_ layout: IRUnionLayout) -> VMUnionTypeInfo {
        let ordered = layout.orderedMethods
        return VMUnionTypeInfo(
            typeID: layout.id,
            name: layout.name,
            variantNames: layout.variants.map(\.name),
            variantFieldNames: layout.variants.map { $0.fields.map(\.name) },
            orderedMethodNames: ordered.map(\.name),
            orderedMethodFuncIDs: ordered.map(\.funcID)
        )
    }

    func structInfo(for typeID: IRTypeID) -> VMStructTypeInfo? {
        guard typeID >= 0 && structs.indices.contains(typeID) else { return nil }
        return structs[typeID]
    }

    func objectInfo(for typeID: IRTypeID) -> VMObjectTypeInfo? {
        guard typeID >= 0 && objects.indices.contains(typeID) else { return nil }
        return objects[typeID]
    }

    func unionInfo(for typeID: IRTypeID) -> VMUnionTypeInfo? {
        guard typeID >= 0 && unions.indices.contains(typeID) else { return nil }
        return unions[typeID]
    }

    func channelMetadata(for elementType: LilaType) -> VMChannelElementMetadata? {
        if let metadata = channelResultsByMangledType[elementType.mangledName] {
            return metadata
        }
        return channelResultsByElementType[elementType]
    }
}
