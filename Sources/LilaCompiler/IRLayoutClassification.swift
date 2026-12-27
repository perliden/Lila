// IRLayoutClassification.swift
//
// Compile-time classification of canonical stdlib/builtin layout shapes into
// IR-owned special-kind metadata and numeric field/variant roles. The VM and
// backends consume only this stored metadata; renames of layout/field strings
// in IR after lowering cannot change runtime formatting or drop behavior.

import Foundation

enum IRLayoutSpecialClassifier {
    // MARK: - Name Matching (compile-time only)

    static func matchesGenericName(_ name: String, base: String) -> Bool {
        name == base || name.hasPrefix("\(base)__mono<")
    }

    private static func roleIndex(
        in fields: [IRStructFieldLayout],
        names: [String],
        fallback: Int?,
        expectsFieldCount: Int? = nil
    ) -> Int? {
        for name in names {
            if let idx = fields.firstIndex(where: { $0.name == name }) {
                return idx
            }
        }
        guard let fallback,
              fields.indices.contains(fallback),
              expectsFieldCount == nil || fields.count == expectsFieldCount else {
            return nil
        }
        return fallback
    }

    private static func roleIndex(
        in fields: [IRObjectFieldLayout],
        names: [String],
        fallback: Int?,
        expectsFieldCount: Int? = nil
    ) -> Int? {
        for name in names {
            if let idx = fields.firstIndex(where: { $0.name == name }) {
                return idx
            }
        }
        guard let fallback,
              fields.indices.contains(fallback),
              expectsFieldCount == nil || fields.count == expectsFieldCount else {
            return nil
        }
        return fallback
    }

    private static func variantIndex(_ layout: IRUnionLayout, _ names: String...) -> Int? {
        for name in names {
            if let idx = layout.variantIndex(named: name) {
                return idx
            }
        }
        return nil
    }

    private static func channelElementType(
        layout: IRUnionLayout,
        variantIndex: Int?,
        baseName: String
    ) -> IRTypeDescriptor? {
        if let idx = variantIndex,
           layout.variants.indices.contains(idx),
           let field = layout.variants[idx].fields.first {
            return field.type
        }
        // Compile-time fallback: decode the canonical monomorphized element name.
        let prefix = "\(baseName)__mono<"
        guard layout.name.hasPrefix(prefix), layout.name.hasSuffix(">") else { return nil }
        let inner = String(layout.name.dropFirst(prefix.count).dropLast())
        switch inner {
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
            guard !inner.isEmpty, !inner.contains("<"), !inner.contains(">") else { return nil }
            return .custom(inner)
        }
    }

    // MARK: - Structs

    static func classify(struct layout: inout IRStructLayout) {
        guard !layout.isTuple else { return }
        if matchesGenericName(layout.name, base: LilaStdlibNames.range) {
            layout.specialKind = .range
            layout.fieldRoles = IRStructFieldRoles(
                start: roleIndex(in: layout.fields, names: ["start"], fallback: 0, expectsFieldCount: 2),
                end: roleIndex(in: layout.fields, names: ["end"], fallback: 1, expectsFieldCount: 2)
            )
        } else if matchesGenericName(layout.name, base: LilaStdlibNames.closedRange) {
            layout.specialKind = .closedRange
            layout.fieldRoles = IRStructFieldRoles(
                start: roleIndex(in: layout.fields, names: ["start"], fallback: 0, expectsFieldCount: 2),
                end: roleIndex(in: layout.fields, names: ["end"], fallback: 1, expectsFieldCount: 2)
            )
        }
    }

    // MARK: - Objects

    static func classify(object layout: inout IRObjectLayout) {
        let fields = layout.fields
        if matchesGenericName(layout.name, base: LilaStdlibNames.array) {
            layout.specialKind = .array
            layout.fieldRoles = IRObjectFieldRoles(
                storage: roleIndex(in: fields, names: ["storage"], fallback: 0, expectsFieldCount: 3),
                length: roleIndex(in: fields, names: ["len", "length"], fallback: 1, expectsFieldCount: 3),
                capacity: roleIndex(in: fields, names: ["cap", "capacity"], fallback: 2, expectsFieldCount: 3)
            )
        } else if matchesGenericName(layout.name, base: LilaStdlibNames.fixedArray) {
            layout.specialKind = .fixedArray
            layout.fieldRoles = IRObjectFieldRoles(
                storage: roleIndex(in: fields, names: ["storage"], fallback: 0, expectsFieldCount: 1)
            )
        } else if matchesGenericName(layout.name, base: LilaStdlibNames.slice) {
            layout.specialKind = .slice
            layout.fieldRoles = IRObjectFieldRoles(
                length: roleIndex(in: fields, names: ["len", "length"], fallback: 2, expectsFieldCount: 3),
                buffer: roleIndex(in: fields, names: ["buf", "buffer"], fallback: 0, expectsFieldCount: 3),
                offset: roleIndex(in: fields, names: ["offset"], fallback: 1, expectsFieldCount: 3)
            )
        } else if matchesGenericName(layout.name, base: LilaStdlibNames.mutSlice) {
            layout.specialKind = .mutSlice
            layout.fieldRoles = IRObjectFieldRoles(
                length: roleIndex(in: fields, names: ["len", "length"], fallback: 2, expectsFieldCount: 3),
                buffer: roleIndex(in: fields, names: ["buf", "buffer"], fallback: 0, expectsFieldCount: 3),
                offset: roleIndex(in: fields, names: ["offset"], fallback: 1, expectsFieldCount: 3)
            )
        } else if matchesGenericName(layout.name, base: LilaStdlibNames.stringSlice) {
            layout.specialKind = .stringSlice
            layout.fieldRoles = IRObjectFieldRoles(
                base: roleIndex(in: fields, names: ["base"], fallback: 0, expectsFieldCount: 3),
                byteOffset: roleIndex(in: fields, names: ["byteOffset"], fallback: 1, expectsFieldCount: 3),
                byteLength: roleIndex(in: fields, names: ["byteLength"], fallback: 2, expectsFieldCount: 3)
            )
        } else if matchesChannelEndpointName(layout.name) {
            layout.specialKind = .channelEndpoint
            let handleIndex = fields.firstIndex(where: { $0.name == "handle" })
                ?? fields.firstIndex(where: {
                    if case .channelHandle = $0.irType { return true }
                    return false
                })
                ?? (fields.count == 1 ? 0 : nil)
            layout.fieldRoles = IRObjectFieldRoles(handle: handleIndex)
        }
    }

    private static func matchesChannelEndpointName(_ name: String) -> Bool {
        let bases = [
            LilaStdlibNames.oneShotSender, LilaStdlibNames.oneShotReceiver,
            LilaStdlibNames.channelSender, LilaStdlibNames.channelReceiver,
            LilaStdlibNames.mpscSender, LilaStdlibNames.mpscReceiver,
            LilaStdlibNames.mpmcSender, LilaStdlibNames.mpmcReceiver,
        ]
        return bases.contains { matchesGenericName(name, base: $0) }
    }

    // MARK: - Unions

    static func classify(union layout: inout IRUnionLayout) {
        let name = layout.name
        if matchesGenericName(name, base: "Optional") {
            layout.specialKind = .optional
            layout.variantRoles = IRUnionVariantRoles(
                some: variantIndex(layout, "Some"),
                none: variantIndex(layout, "None")
            )
        } else if matchesGenericName(name, base: "Result") {
            layout.specialKind = .result
            layout.variantRoles = IRUnionVariantRoles(
                ok: variantIndex(layout, "Ok"),
                err: variantIndex(layout, "Err")
            )
        } else if name == LilaStdlibNames.fsError {
            layout.specialKind = .fsError
            let roles: [IRFsErrorVariantRole?] = layout.variants.map {
                IRFsErrorVariantRole(rawValue: $0.name)
            }
            layout.variantRoles = IRUnionVariantRoles(fsErrorRoles: roles)
        } else if matchesGenericName(name, base: LilaStdlibNames.channelsSendResult) {
            let sent = variantIndex(layout, "Sent")
            let disconnected = variantIndex(layout, "Disconnected")
            layout.specialKind = .channelSendResult
            layout.variantRoles = IRUnionVariantRoles(
                sent: sent,
                disconnected: disconnected,
                channelElementType: channelElementType(
                    layout: layout,
                    variantIndex: disconnected,
                    baseName: LilaStdlibNames.channelsSendResult
                )
            )
        } else if matchesGenericName(name, base: LilaStdlibNames.channelsTrySendResult) {
            let sent = variantIndex(layout, "Sent")
            let full = variantIndex(layout, "Full")
            let disconnected = variantIndex(layout, "Disconnected")
            layout.specialKind = .channelTrySendResult
            layout.variantRoles = IRUnionVariantRoles(
                sent: sent,
                full: full,
                disconnected: disconnected,
                channelElementType: channelElementType(
                    layout: layout,
                    variantIndex: full ?? disconnected,
                    baseName: LilaStdlibNames.channelsTrySendResult
                )
            )
        } else if matchesGenericName(name, base: LilaStdlibNames.channelsRecvResult) {
            let value = variantIndex(layout, "Value")
            let closed = variantIndex(layout, "Closed")
            layout.specialKind = .channelRecvResult
            layout.variantRoles = IRUnionVariantRoles(
                value: value,
                closed: closed,
                channelElementType: channelElementType(
                    layout: layout,
                    variantIndex: value,
                    baseName: LilaStdlibNames.channelsRecvResult
                )
            )
        } else if matchesGenericName(name, base: LilaStdlibNames.channelsTryRecvResult) {
            let value = variantIndex(layout, "Value")
            let empty = variantIndex(layout, "Empty")
            let closed = variantIndex(layout, "Closed")
            layout.specialKind = .channelTryRecvResult
            layout.variantRoles = IRUnionVariantRoles(
                value: value,
                empty: empty,
                closed: closed,
                channelElementType: channelElementType(
                    layout: layout,
                    variantIndex: value,
                    baseName: LilaStdlibNames.channelsTryRecvResult
                )
            )
        } else if name == BuiltinReflectUnionKind.sideEffect.name {
            layout.specialKind = .reflectSideEffect
            var roles: [IRReflectSideEffectVariantRole] = []
            roles.reserveCapacity(layout.variants.count)
            var pure: Int?
            var contained: Int?
            for (idx, variant) in layout.variants.enumerated() {
                if variant.name == "Pure" {
                    pure = idx
                    roles.append(.pure)
                } else if variant.name == "Contained" {
                    contained = idx
                    roles.append(.contained)
                } else if let effect = LilaEffect(reflectVariantName: variant.name) {
                    roles.append(.effect(IREffect(effect)))
                } else {
                    roles.append(.unknown)
                }
            }
            layout.variantRoles = IRUnionVariantRoles(
                pure: pure,
                contained: contained,
                reflectSideEffectRoles: roles
            )
        } else if name == BuiltinReflectUnionKind.pointerAccess.name {
            layout.specialKind = .reflectPointerAccess
            layout.variantRoles = IRUnionVariantRoles(
                single: variantIndex(layout, "Single"),
                multiple: variantIndex(layout, "Multiple"),
                sync: variantIndex(layout, "Sync"),
                isolated: variantIndex(layout, "Isolated"),
                local: variantIndex(layout, "Local"),
                notAPointer: variantIndex(layout, "NotAPointer")
            )
        } else if name == BuiltinReflectUnionKind.paramAccess.name {
            layout.specialKind = .reflectParamAccess
            layout.variantRoles = IRUnionVariantRoles(
                value: variantIndex(layout, "Value"),
                single: variantIndex(layout, "Single"),
                multiple: variantIndex(layout, "Multiple"),
                sync: variantIndex(layout, "Sync"),
                isolated: variantIndex(layout, "Isolated"),
                local: variantIndex(layout, "Local"),
                take: variantIndex(layout, "Take")
            )
        }
    }
}

extension IRLayoutTable {
    /// Finalization fallback for hand-built layouts that predate explicit metadata:
    /// classifies only layouts whose metadata is still empty. Lowering classifies
    /// eagerly at registration and never reaches this path.
    mutating func classifyMissingSpecialLayouts() {
        for idx in structs.indices where structs[idx].specialKind == nil && structs[idx].fieldRoles.isEmpty {
            IRLayoutSpecialClassifier.classify(struct: &structs[idx])
        }
        for idx in objects.indices where objects[idx].specialKind == nil && objects[idx].fieldRoles.isEmpty {
            IRLayoutSpecialClassifier.classify(object: &objects[idx])
        }
        for idx in unions.indices where unions[idx].specialKind == nil && unions[idx].variantRoles.isEmpty {
            IRLayoutSpecialClassifier.classify(union: &unions[idx])
        }
    }
}
