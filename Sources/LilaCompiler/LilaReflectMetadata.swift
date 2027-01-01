// LilaReflectMetadata.swift
//
// Shared descriptors for built-in reflection unions, `reflect.*` call methods,
// and reflection-descriptor property methods so type checking, lowered-AST
// building, and IR lowering cannot drift.

import Foundation

/// Built-in synthetic unions referenced by compile-time reflection.
enum BuiltinReflectUnionKind: CaseIterable, Sendable {
    case pointerAccess
    case paramAccess
    case sideEffect

    var name: String {
        switch self {
        case .pointerAccess: return "ReflectPointerAccess"
        case .paramAccess: return "ReflectParamAccess"
        case .sideEffect: return "ReflectSideEffect"
        }
    }

    var variantNames: [String] {
        switch self {
        case .pointerAccess:
            return ["Single", "Multiple", "Sync", "Isolated", "Local", "NotAPointer"]
        case .paramAccess:
            return ["Value", "Take", "Single", "Multiple", "Sync", "Isolated", "Local"]
        case .sideEffect:
            return ["Pure", "Contained"] + LilaEffect.allCases.map(\.reflectVariantName)
        }
    }

    static func unionContainingVariant(_ variantName: String) -> String? {
        switch variantName {
        case "Ok", "Err":
            return "Result"
        case "Some", "None":
            return "Optional"
        default:
            // Synthetic Reflect* unions must be referenced qualified; ReflectParamAccess
            // also overlaps variant names with ReflectPointerAccess and user unions.
            return nil
        }
    }
}

enum ReflectReturnShape: Sendable {
    case string
    case bool
    case int64
    case typeInfo
    case pointerAccess
    case paramAccess
    case arrayFieldInfo
    case arrayVariantInfo
    case arrayParamInfo
    case arraySideEffect
    case arrayString
    case void

    var rawLilaType: LilaType {
        switch self {
        case .string: return .string
        case .bool: return .bool
        case .int64: return .int64
        case .typeInfo: return .reflectDescriptor(.typeInfo)
        case .pointerAccess: return .custom("ReflectPointerAccess")
        case .paramAccess: return .custom("ReflectParamAccess")
        case .arrayFieldInfo:
            return .generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.fieldInfo)])
        case .arrayVariantInfo:
            return .generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.variantInfo)])
        case .arrayParamInfo:
            return .generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.paramInfo)])
        case .arraySideEffect:
            return .generic(name: LilaStdlibNames.array, args: [.custom("ReflectSideEffect")])
        case .arrayString:
            return .generic(name: LilaStdlibNames.array, args: [.string])
        case .void:
            return .void
        }
    }

    /// `LoweredASTBuilder` represents monomorphized generic containers by their
    /// mangled custom runtime name.
    var loweredBuilderLilaType: LilaType {
        let raw = rawLilaType
        if case .generic = raw {
            return .custom(LilaTypeChecker.mangleType(raw))
        }
        return raw
    }

    func irType(in module: IRModule) throws -> IRType {
        switch self {
        case .pointerAccess:
            guard let rpaID = module.unionIDByName[BuiltinReflectUnionKind.pointerAccess.name] else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "missing \(BuiltinReflectUnionKind.pointerAccess.name) union"
                )
            }
            return .unionType(rpaID)
        case .paramAccess:
            guard let rpaID = module.unionIDByName[BuiltinReflectUnionKind.paramAccess.name] else {
                throw LilaIRLowererError.unsupportedConstruct(
                    "missing \(BuiltinReflectUnionKind.paramAccess.name) union"
                )
            }
            return .unionType(rpaID)
        case .arrayFieldInfo, .arrayVariantInfo, .arrayParamInfo, .arraySideEffect, .arrayString:
            return try module.lowerType(rawLilaType)
        case .string, .bool, .int64, .typeInfo, .void:
            return try module.lowerType(rawLilaType)
        }
    }
}

enum ReflectMethodCategory: Sendable {
    case typeTarget
    case functionTarget
    case annotationTarget
    case caller
}

enum ReflectExtraArgumentKind: Sendable {
    case none
    case string
    case int
    case reflectSideEffect
}

struct ReflectMethodDescriptor: Sendable {
    let name: String
    let category: ReflectMethodCategory
    let extraArgument: ReflectExtraArgumentKind
    let returnShape: ReflectReturnShape
    let arity: Int
}

enum ReflectMethodTable {
    private static func desc(
        _ name: String,
        _ category: ReflectMethodCategory,
        extra: ReflectExtraArgumentKind = .none,
        _ returnShape: ReflectReturnShape
    ) -> ReflectMethodDescriptor {
        let extraCount = extra == .none ? 0 : 1
        let arity: Int
        switch category {
        case .typeTarget, .functionTarget, .annotationTarget:
            arity = 1 + extraCount
        case .caller:
            arity = name == "callerSideEffects" ? 0 : 1
        }
        return ReflectMethodDescriptor(
            name: name,
            category: category,
            extraArgument: extra,
            returnShape: returnShape,
            arity: arity
        )
    }

    static let all: [ReflectMethodDescriptor] = [
        desc("name", .typeTarget, .string),
        desc("kind", .typeTarget, .string),
        desc("isStruct", .typeTarget, .bool),
        desc("isObject", .typeTarget, .bool),
        desc("isSynchronized", .typeTarget, .bool),
        desc("isIsolated", .typeTarget, .bool),
        desc("isEscapable", .typeTarget, .bool),
        desc("isLocal", .typeTarget, .bool),
        desc("isCopyable", .typeTarget, .bool),
        desc("isUnion", .typeTarget, .bool),
        desc("isNewtype", .typeTarget, .bool),
        desc("isFunction", .typeTarget, .bool),
        desc("isUnboxedCallable", .typeTarget, .bool),
        desc("isPointer", .typeTarget, .bool),
        desc("isArray", .typeTarget, .bool),
        desc("isTuple", .typeTarget, .bool),
        desc("tupleArity", .typeTarget, .int64),
        desc("tupleElement", .typeTarget, extra: .int, .typeInfo),
        desc("pointee", .typeTarget, .typeInfo),
        desc("pointerAccess", .typeTarget, .pointerAccess),
        desc("isPointerMutable", .typeTarget, .bool),
        desc("hasDeinit", .typeTarget, .bool),
        desc("isNoDeinit", .typeTarget, .bool),
        desc("deinitSideEffects", .typeTarget, .arraySideEffect),
        desc("isFrozen", .typeTarget, .bool),
        desc("elementType", .typeTarget, .typeInfo),
        desc("underlyingType", .typeTarget, .typeInfo),
        desc("isVoid", .typeTarget, .bool),
        desc("isConcrete", .typeTarget, .bool),
        desc("isInvocation", .typeTarget, .bool),
        desc("isThreadHandle", .typeTarget, .bool),
        desc("isPending", .typeTarget, .bool),
        desc("isMoveSlice", .typeTarget, .bool),
        desc("typeOf", .typeTarget, .typeInfo),
        desc("fields", .typeTarget, .arrayFieldInfo),
        desc("variants", .typeTarget, .arrayVariantInfo),
        desc("getObjSideEffects", .typeTarget, .arraySideEffect),

        desc("params", .functionTarget, .arrayParamInfo),
        desc("args", .functionTarget, .arrayParamInfo),
        desc("returnType", .functionTarget, .typeInfo),
        desc("getFuncSideEffects", .functionTarget, .arraySideEffect),

        desc("annotations", .annotationTarget, .arrayString),
        desc("sideEffects", .annotationTarget, .arraySideEffect),
        desc("isPure", .annotationTarget, .bool),
        desc("hasAnnotation", .annotationTarget, extra: .string, .bool),
        desc("hasSideEffect", .annotationTarget, extra: .reflectSideEffect, .bool),

        desc("callerSideEffects", .caller, .arraySideEffect),
        desc("callerPermitsSideEffect", .caller, extra: .reflectSideEffect, .bool),
    ]

    private static let byName: [String: ReflectMethodDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.name, $0) }
    )

    static func descriptor(named name: String) -> ReflectMethodDescriptor? {
        byName[name]
    }
}

struct ReflectDescriptorMethodDescriptor: Sendable {
    let name: String
    let allowedTypes: Set<LilaReflectType>
    let takesIndexArgument: Bool
    let returnShape: ReflectReturnShape

    var arity: Int { takesIndexArgument ? 1 : 0 }
}

enum ReflectDescriptorMethodTable {
    static let all: [ReflectDescriptorMethodDescriptor] = [
        .init(name: "name", allowedTypes: [.typeInfo, .fieldInfo, .variantInfo, .paramInfo], takesIndexArgument: false, returnShape: .string),
        .init(name: "typeName", allowedTypes: [.fieldInfo, .paramInfo], takesIndexArgument: false, returnShape: .string),
        .init(name: "type", allowedTypes: [.fieldInfo, .paramInfo], takesIndexArgument: false, returnShape: .typeInfo),
        .init(name: "isMutable", allowedTypes: [.fieldInfo, .paramInfo], takesIndexArgument: false, returnShape: .bool),
        .init(name: "isPublic", allowedTypes: [.fieldInfo], takesIndexArgument: false, returnShape: .bool),
        .init(name: "isIsolated", allowedTypes: [.fieldInfo], takesIndexArgument: false, returnShape: .bool),
        .init(name: "isTransferred", allowedTypes: [.paramInfo], takesIndexArgument: false, returnShape: .bool),
        .init(name: "access", allowedTypes: [.paramInfo], takesIndexArgument: false, returnShape: .paramAccess),
        .init(name: "fieldCount", allowedTypes: [.variantInfo], takesIndexArgument: false, returnShape: .int64),
        .init(name: "fieldName", allowedTypes: [.variantInfo], takesIndexArgument: true, returnShape: .string),
        .init(name: "fieldType", allowedTypes: [.variantInfo], takesIndexArgument: true, returnShape: .string),
        .init(name: "fieldTypeHandle", allowedTypes: [.variantInfo], takesIndexArgument: true, returnShape: .typeInfo),
    ]

    private static let byName: [String: ReflectDescriptorMethodDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.name, $0) }
    )

    static func descriptor(named name: String) -> ReflectDescriptorMethodDescriptor? {
        byName[name]
    }
}
