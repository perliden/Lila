// VMTypeMetadata.swift
//
// Precomputed numeric type/variant/field metadata for VM hot paths. Built once
// from a `BytecodeModule`'s layout table so runtime formatting, equality,
// intrinsic materialization, channel result construction, and comptime
// reflection never repeat string-keyed layout/field/variant lookups.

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
    let methodFuncIDsByName: [String: IRFuncID]
}

struct VMUnionTypeInfo: Equatable, Sendable {
    let typeID: IRTypeID
    let name: String
    let variantNames: [String]
    let variantFieldNames: [[String]]
    /// Deterministic method order derived from `IRUnionLayout.orderedMethods`.
    let orderedMethodNames: [String]
    let orderedMethodFuncIDs: [IRFuncID]
    let methodFuncIDsByName: [String: IRFuncID]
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
    let arrayStringObject: VMObjectFieldMetadata?

    let arrayElementTypeByLayoutName: [String: LilaType]
    let arrayObjectByElementType: [LilaType: VMObjectFieldMetadata]
    let channelResultsByElementType: [LilaType: VMChannelElementMetadata]

    let reflectSideEffect: VMReflectSideEffectMetadata?
    let reflectPointerAccess: VMReflectPointerAccessMetadata?

    init(module: BytecodeModule) {
        structs = module.structs.map(Self.buildStructInfo)
        objects = module.objects.map(Self.buildObjectInfo)
        unions = module.unions.map(Self.buildUnionInfo)

        func objectIndex(_ type: LilaType) -> IRTypeID? {
            module.objectIDByName[type.mangledName]
        }
        func unionIndex(_ type: LilaType) -> IRTypeID? {
            module.unionIDByName[type.mangledName]
        }
        func unionLayout(_ name: String) -> IRUnionLayout? {
            guard let uid = module.unionIDByName[name], module.unions.indices.contains(uid) else { return nil }
            return module.unions[uid]
        }
        func variantIndex(_ layout: IRUnionLayout, _ name: String) -> Int? {
            layout.variants.firstIndex(where: { $0.name == name })
        }
        func resultMetadata(_ okType: LilaType) -> VMResultMetadata? {
            let resultType = LilaType.generic(
                name: "Result",
                args: [okType, .custom(LilaStdlibNames.fsError)]
            )
            guard let uid = unionIndex(resultType), module.unions.indices.contains(uid) else { return nil }
            let layout = module.unions[uid]
            guard let ok = variantIndex(layout, "Ok"), let err = variantIndex(layout, "Err") else { return nil }
            return VMResultMetadata(unionID: uid, okVariant: ok, errVariant: err)
        }

        let optionalStringType = LilaType.generic(name: "Optional", args: [.string])
        if let uid = unionIndex(optionalStringType), module.unions.indices.contains(uid) {
            let layout = module.unions[uid]
            if let some = variantIndex(layout, "Some"), let none = variantIndex(layout, "None") {
                optionalString = VMOptionalStringMetadata(
                    unionID: uid,
                    someVariant: some,
                    noneVariant: none
                )
            } else {
                optionalString = nil
            }
        } else {
            optionalString = nil
        }

        resultStringFsError = resultMetadata(.string)
        resultVoidFsError = resultMetadata(.void)
        resultArrayStringFsError = resultMetadata(.generic(name: LilaStdlibNames.array, args: [.string]))

        if let uid = module.unionIDByName[LilaStdlibNames.fsError],
           module.unions.indices.contains(uid) {
            fsErrorUnionID = uid
            fsErrorVariantCount = module.unions[uid].variants.count
        } else {
            fsErrorUnionID = nil
            fsErrorVariantCount = 0
        }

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

        var channelTypes = Set<LilaType>()
        for fn in module.functions {
            for op in fn.instructions {
                guard case .intrinsic(_, let intrinsic, let typeArgs, _) = op,
                      intrinsic.channelKind != nil,
                      let elementDescriptor = typeArgs.first else { continue }
                channelTypes.insert(elementDescriptor.toLilaType())
            }
        }
        // Also recover element types from monomorphized channel result-union
        // layouts so metadata is available even when no intrinsic instruction
        // is present in the scanned module snapshot.
        let channelResultBases = [
            LilaStdlibNames.channelsSendResult,
            LilaStdlibNames.channelsTrySendResult,
            LilaStdlibNames.channelsRecvResult,
            LilaStdlibNames.channelsTryRecvResult,
        ]
        for layout in module.unions {
            for base in channelResultBases {
                let prefix = "\(base)__mono<"
                guard layout.name.hasPrefix(prefix), layout.name.hasSuffix(">") else { continue }
                let inner = String(layout.name.dropFirst(prefix.count).dropLast())
                if let elementType = Self.decodeMangledElementType(inner) {
                    channelTypes.insert(elementType)
                }
                break
            }
        }
        var channels: [LilaType: VMChannelElementMetadata] = [:]
        for elementType in channelTypes.sorted(by: { $0.mangledName < $1.mangledName }) {
            channels[elementType] = Self.buildChannelElementMetadata(
                elementType: elementType,
                module: module
            )
        }
        channelResultsByElementType = channels

        if let layout = unionLayout(BuiltinReflectUnionKind.sideEffect.name) {
            var variantsByIndex: [VMReflectSideEffectVariant] = []
            var indicesByEffect: [LilaEffect: Int] = [:]
            var pure: Int? = nil
            var contained: Int? = nil
            for (idx, variant) in layout.variants.enumerated() {
                if variant.name == "Pure" {
                    pure = idx
                    variantsByIndex.append(.pure)
                } else if variant.name == "Contained" {
                    contained = idx
                    variantsByIndex.append(.contained)
                } else if let effect = LilaEffect(reflectVariantName: variant.name) {
                    indicesByEffect[effect] = idx
                    variantsByIndex.append(.effect(effect))
                } else {
                    variantsByIndex.append(.unknown(variant.name))
                }
            }
            reflectSideEffect = VMReflectSideEffectMetadata(
                unionID: layout.id,
                pureVariant: pure,
                containedVariant: contained,
                variantIndicesByEffect: indicesByEffect,
                variantsByIndex: variantsByIndex
            )
        } else {
            reflectSideEffect = nil
        }

        if let layout = unionLayout(BuiltinReflectUnionKind.pointerAccess.name) {
            reflectPointerAccess = VMReflectPointerAccessMetadata(
                unionID: layout.id,
                singleVariant: variantIndex(layout, "Single"),
                multipleVariant: variantIndex(layout, "Multiple"),
                syncVariant: variantIndex(layout, "Sync"),
                isolatedVariant: variantIndex(layout, "Isolated"),
                localVariant: variantIndex(layout, "Local"),
                notAPointerVariant: variantIndex(layout, "NotAPointer")
            )
        } else {
            reflectPointerAccess = nil
        }
    }

    private static func buildStructInfo(_ layout: IRStructLayout) -> VMStructTypeInfo {
        let fieldNames = layout.fields.map(\.name)
        let displayKind: VMStructTypeInfo.DisplayKind
        if layout.isTuple {
            displayKind = .tuple
        } else if layout.name.hasPrefix("\(LilaStdlibNames.range)__mono<") {
            displayKind = .range(
                startField: fieldNames.firstIndex(of: "start"),
                endField: fieldNames.firstIndex(of: "end")
            )
        } else if layout.name.hasPrefix("\(LilaStdlibNames.closedRange)__mono<") {
            displayKind = .closedRange(
                startField: fieldNames.firstIndex(of: "start"),
                endField: fieldNames.firstIndex(of: "end")
            )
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
        let displayKind: VMObjectTypeInfo.DisplayKind
        if layout.name.hasPrefix("\(LilaStdlibNames.array)__mono<") {
            displayKind = .array(
                storageField: fieldNames.firstIndex(of: "storage"),
                lengthField: fieldNames.firstIndex(of: "len"),
                capacityField: fieldNames.firstIndex(of: "cap")
            )
        } else if layout.name.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<") {
            displayKind = .fixedArray(storageField: fieldNames.firstIndex(of: "storage"))
        } else if layout.name.hasPrefix("\(LilaStdlibNames.slice)__mono<") {
            displayKind = .slice(
                bufferField: fieldNames.firstIndex(of: "buf"),
                offsetField: fieldNames.firstIndex(of: "offset"),
                lengthField: fieldNames.firstIndex(of: "len")
            )
        } else if layout.name.hasPrefix("\(LilaStdlibNames.mutSlice)__mono<") {
            displayKind = .mutSlice(
                bufferField: fieldNames.firstIndex(of: "buf"),
                offsetField: fieldNames.firstIndex(of: "offset"),
                lengthField: fieldNames.firstIndex(of: "len")
            )
        } else if layout.name == LilaStdlibNames.stringSlice
                    || layout.name.hasPrefix("\(LilaStdlibNames.stringSlice)__mono<") {
            displayKind = .stringSlice(
                baseField: fieldNames.firstIndex(of: "base"),
                byteOffsetField: fieldNames.firstIndex(of: "byteOffset"),
                byteLengthField: fieldNames.firstIndex(of: "byteLength")
            )
        } else {
            displayKind = .regular
        }
        let ordered = layout.orderedMethods
        return VMObjectTypeInfo(
            typeID: layout.id,
            name: layout.name,
            fieldNames: fieldNames,
            handleField: fieldNames.firstIndex(of: "handle"),
            displayKind: displayKind,
            orderedMethodNames: ordered.map(\.name),
            orderedMethodFuncIDs: ordered.map(\.funcID),
            methodFuncIDsByName: Dictionary(uniqueKeysWithValues: ordered.map { ($0.name, $0.funcID) })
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
            orderedMethodFuncIDs: ordered.map(\.funcID),
            methodFuncIDsByName: Dictionary(uniqueKeysWithValues: ordered.map { ($0.name, $0.funcID) })
        )
    }

    private static func decodeMangledElementType(_ mangled: String) -> LilaType? {
        switch mangled {
        case "Int8": return .int8
        case "Int16": return .int16
        case "Int32": return .int32
        case "Int64": return .int64
        case "UInt8": return .uint8
        case "UInt16": return .uint16
        case "UInt32": return .uint32
        case "UInt64": return .uint64
        case "Float32": return .float32
        case "Float64": return .float64
        case "String": return .string
        case "Bool": return .bool
        case "Void": return .void
        default:
            guard !mangled.isEmpty, !mangled.contains("<"), !mangled.contains(">") else { return nil }
            return .custom(mangled)
        }
    }

    private static func buildChannelElementMetadata(
        elementType: LilaType,
        module: BytecodeModule
    ) -> VMChannelElementMetadata {
        func unionLayout(base: String) -> IRUnionLayout? {
            let type = LilaType.generic(name: base, args: [elementType])
            guard let uid = module.unionIDByName[type.mangledName],
                  module.unions.indices.contains(uid) else { return nil }
            return module.unions[uid]
        }
        func variantIndex(_ layout: IRUnionLayout, _ name: String) -> Int? {
            layout.variants.firstIndex(where: { $0.name == name })
        }

        var send: VMChannelSendMetadata? = nil
        if let layout = unionLayout(base: LilaStdlibNames.channelsSendResult),
           let sent = variantIndex(layout, "Sent"),
           let disconnected = variantIndex(layout, "Disconnected") {
            send = VMChannelSendMetadata(
                unionID: layout.id,
                sentVariant: sent,
                disconnectedVariant: disconnected
            )
        }

        var trySend: VMChannelTrySendMetadata? = nil
        if let layout = unionLayout(base: LilaStdlibNames.channelsTrySendResult),
           let sent = variantIndex(layout, "Sent"),
           let full = variantIndex(layout, "Full"),
           let disconnected = variantIndex(layout, "Disconnected") {
            trySend = VMChannelTrySendMetadata(
                unionID: layout.id,
                sentVariant: sent,
                fullVariant: full,
                disconnectedVariant: disconnected
            )
        }

        var recv: VMChannelRecvMetadata? = nil
        if let layout = unionLayout(base: LilaStdlibNames.channelsRecvResult),
           let value = variantIndex(layout, "Value"),
           let closed = variantIndex(layout, "Closed") {
            recv = VMChannelRecvMetadata(
                unionID: layout.id,
                valueVariant: value,
                closedVariant: closed
            )
        }

        var tryRecv: VMChannelTryRecvMetadata? = nil
        if let layout = unionLayout(base: LilaStdlibNames.channelsTryRecvResult),
           let value = variantIndex(layout, "Value"),
           let empty = variantIndex(layout, "Empty"),
           let closed = variantIndex(layout, "Closed") {
            tryRecv = VMChannelTryRecvMetadata(
                unionID: layout.id,
                valueVariant: value,
                emptyVariant: empty,
                closedVariant: closed
            )
        }

        let tupleType: LilaType = .tuple([.channelHandle(elementType), .channelHandle(elementType)])
        let tupleID = module.structIDByName[tupleType.mangledName]

        return VMChannelElementMetadata(
            send: send,
            trySend: trySend,
            recv: recv,
            tryRecv: tryRecv,
            handleTupleStructID: tupleID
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
}
