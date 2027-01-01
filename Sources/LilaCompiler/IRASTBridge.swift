// IRASTBridge.swift
//
// One-way and diagnostic conversion helpers between AST/checker value types and
// IR-owned value records. IR metadata stores only IR-owned records; these helpers
// are used during lowering and by VM reflection/diagnostic adapters.

import Foundation

// MARK: - Pointer / visibility / reflect

public extension IRPointerKind {
    init(_ kind: LilaPointerKind) {
        switch kind {
        case .single(let m): self = .single(isMutable: m)
        case .multiple(let m): self = .multiple(isMutable: m)
        case .sync(let m): self = .sync(isMutable: m)
        case .local(let m): self = .local(isMutable: m)
        }
    }

    var lilaPointerKind: LilaPointerKind {
        switch self {
        case .single(let m): return .single(isMutable: m)
        case .multiple(let m): return .multiple(isMutable: m)
        case .sync(let m): return .sync(isMutable: m)
        case .local(let m): return .local(isMutable: m)
        }
    }
}

public extension IRVisibility {
    init(_ visibility: LilaVisibility) {
        switch visibility {
        case .public: self = .public
        case .private: self = .private
        case .fileprivate: self = .fileprivate
        case .isolated: self = .isolated
        }
    }

    var lilaVisibility: LilaVisibility {
        switch self {
        case .public: return .public
        case .private: return .private
        case .fileprivate: return .fileprivate
        case .isolated: return .isolated
        }
    }
}

public extension IRReflectType {
    init(_ type: LilaReflectType) {
        switch type {
        case .fieldInfo: self = .fieldInfo
        case .variantInfo: self = .variantInfo
        case .paramInfo: self = .paramInfo
        case .typeInfo: self = .typeInfo
        }
    }

    var lilaReflectType: LilaReflectType {
        switch self {
        case .fieldInfo: return .fieldInfo
        case .variantInfo: return .variantInfo
        case .paramInfo: return .paramInfo
        case .typeInfo: return .typeInfo
        }
    }
}

// MARK: - Operators

public extension IRUnaryOp {
    init(_ op: LilaUnaryOp) {
        switch op {
        case .negate: self = .negate
        case .not: self = .not
        case .bitNot: self = .bitNot
        }
    }
}

public extension IRBinaryOp {
    init(_ op: LilaBinaryOp) {
        switch op {
        case .add: self = .add
        case .subtract: self = .subtract
        case .multiply: self = .multiply
        case .divide: self = .divide
        case .intDivide: self = .intDivide
        case .intModulo: self = .intModulo
        case .concat: self = .concat
        case .equal: self = .equal
        case .notEqual: self = .notEqual
        case .lessThan: self = .lessThan
        case .lessThanOrEqual: self = .lessThanOrEqual
        case .greaterThan: self = .greaterThan
        case .greaterThanOrEqual: self = .greaterThanOrEqual
        case .logicalAnd: self = .logicalAnd
        case .logicalOr: self = .logicalOr
        case .logicalXor: self = .logicalXor
        case .bitAnd: self = .bitAnd
        case .bitOr: self = .bitOr
        case .bitXor: self = .bitXor
        case .shl: self = .shl
        case .shr: self = .shr
        }
    }
}

// MARK: - Effects and annotations

public extension IREffect {
    init(_ effect: LilaEffect) {
        switch effect {
        case .outside: self = .outside
        case .io: self = .io
        case .ioConsole: self = .ioConsole
        case .ioFileSystem: self = .ioFileSystem
        case .ioNetwork: self = .ioNetwork
        case .environment: self = .environment
        case .time: self = .time
        case .random: self = .random
        case .concurrency: self = .concurrency
        case .channels: self = .channels
        case .channelsSend: self = .channelsSend
        case .channelsRecv: self = .channelsRecv
        case .threads: self = .threads
        case .sync: self = .sync
        case .syncRead: self = .syncRead
        case .syncWrite: self = .syncWrite
        case .blocking: self = .blocking
        case .globals: self = .globals
        case .globalsRead: self = .globalsRead
        case .globalsWrite: self = .globalsWrite
        }
    }

    var lilaEffect: LilaEffect {
        switch self {
        case .outside: return .outside
        case .io: return .io
        case .ioConsole: return .ioConsole
        case .ioFileSystem: return .ioFileSystem
        case .ioNetwork: return .ioNetwork
        case .environment: return .environment
        case .time: return .time
        case .random: return .random
        case .concurrency: return .concurrency
        case .channels: return .channels
        case .channelsSend: return .channelsSend
        case .channelsRecv: return .channelsRecv
        case .threads: return .threads
        case .sync: return .sync
        case .syncRead: return .syncRead
        case .syncWrite: return .syncWrite
        case .blocking: return .blocking
        case .globals: return .globals
        case .globalsRead: return .globalsRead
        case .globalsWrite: return .globalsWrite
        }
    }
}

public extension IREffectSet {
    init(_ effects: LilaEffectSet) {
        self = IREffectSet(rawValue: effects.rawValue)
    }

    init(effects: some Sequence<IREffect>) {
        var mask: IREffectSet = []
        for effect in effects {
            mask.formUnion(effect.effectSet)
        }
        self = Self.normalizedAmbient(mask)
    }

    var lilaEffectSet: LilaEffectSet {
        LilaEffectSet(rawValue: rawValue)
    }
}

public extension IRLifetimeSource {
    init(_ source: LilaLifetimeSource) {
        self.init(
            isMutable: source.isMutable,
            isCopy: source.isCopy,
            isImmortal: source.isImmortal,
            paramName: source.paramName
        )
    }

    var lilaLifetimeSource: LilaLifetimeSource {
        LilaLifetimeSource(isMutable: isMutable, isCopy: isCopy, isImmortal: isImmortal, paramName: paramName)
    }
}

public extension IRAnnotations {
    init(_ annotations: LilaAnnotations) {
        self.init(
            sideEffects: annotations.sideEffects.map(IREffectSet.init),
            rawSideEffectTokens: annotations.rawSideEffectTokens?.map(IREffect.init),
            forbiddenSideEffectTokens: annotations.forbiddenSideEffectTokens?.map(IREffect.init),
            duplicateTierTokens: annotations.duplicateTierTokens,
            adaptsEffects: annotations.adaptsEffects,
            adaptsCount: annotations.adaptsCount,
            lifetime: annotations.lifetime?.map(IRLifetimeSource.init),
            rawNames: annotations.rawNames,
            allowedWarnings: annotations.allowedWarnings.rawValue
        )
    }

    var lilaAnnotations: LilaAnnotations {
        LilaAnnotations(
            sideEffects: sideEffects?.lilaEffectSet,
            rawSideEffectTokens: rawSideEffectTokens?.map(\.lilaEffect),
            forbiddenSideEffectTokens: forbiddenSideEffectTokens?.map(\.lilaEffect),
            duplicateTierTokens: duplicateTierTokens,
            adaptsEffects: adaptsEffects,
            adaptsCount: adaptsCount,
            lifetime: lifetime?.map(\.lilaLifetimeSource),
            rawNames: rawNames,
            allowedWarnings: LilaAllowedWarnings(rawValue: allowedWarnings)
        )
    }
}

// MARK: - Type descriptors and constants

public extension IRConstValue {
    init(_ value: LilaConstValue) {
        switch value {
        case .int(let v): self = .int(v)
        case .bool(let b): self = .bool(b)
        case .string(let s): self = .string(s)
        case .function(let name): self = .function(name)
        }
    }

    var lilaConstValue: LilaConstValue {
        switch self {
        case .int(let v): return .int(v)
        case .bool(let b): return .bool(b)
        case .string(let s): return .string(s)
        case .function(let name): return .function(name)
        }
    }
}

public extension IRType {
    /// Canonical LILA diagnostic spelling for primitive types (used by runtime errors/span matching).
    var lilaDiagnosticName: String {
        switch self {
        case .int8: return "Int8"
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .uint8: return "UInt8"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .float32: return "Float32"
        case .float64: return "Float64"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        default: return displayName
        }
    }
}

public extension IRTypeDescriptor {
    init(_ type: LilaType) {
        switch type {
        case .int8: self = .int8
        case .int16: self = .int16
        case .int32: self = .int32
        case .int64: self = .int64
        case .uint8: self = .uint8
        case .uint16: self = .uint16
        case .uint32: self = .uint32
        case .uint64: self = .uint64
        case .float32: self = .float32
        case .float64: self = .float64
        case .string: self = .string
        case .bool: self = .bool
        case .void: self = .void
        case .selfType: self = .selfType
        case .custom(let name): self = .custom(name)
        case .generic(let name, let args):
            self = .generic(name: name, args: args.map(IRTypeDescriptor.init))
        case .buffer(let element): self = .buffer(IRTypeDescriptor(element))
        case .moveRoot(let element): self = .moveRoot(IRTypeDescriptor(element))
        case .channelHandle(let element): self = .channelHandle(IRTypeDescriptor(element))
        case .pipeControlHandle: self = .pipeControlHandle
        case .pendingHandle: self = .pendingHandle
        case .pointer(let kind, let pointee):
            self = .pointer(IRPointerKind(kind), IRTypeDescriptor(pointee))
        case .associated(let base, let member):
            self = .associated(base: IRTypeDescriptor(base), member: member)
        case .tuple(let elements): self = .tuple(elements.map(IRTypeDescriptor.init))
        case .function(let params, let returnType, let effects):
            self = .function(
                params: params.map { IRFunctionParamDescriptor(type: IRTypeDescriptor($0.type), isTake: $0.isTake) },
                returnType: IRTypeDescriptor(returnType),
                effects: IREffectSet(effects)
            )
        case .erasedClosure(let params, let returnType, let effects):
            self = .erasedClosure(
                params: params.map { IRFunctionParamDescriptor(type: IRTypeDescriptor($0.type), isTake: $0.isTake) },
                returnType: IRTypeDescriptor(returnType),
                effects: IREffectSet(effects)
            )
        case .invocation(let returnType, let effects):
            self = .invocation(returnType: IRTypeDescriptor(returnType), effects: IREffectSet(effects))
        case .threadHandle(let returnType):
            self = .threadHandle(returnType: IRTypeDescriptor(returnType))
        case .constant(let value): self = .constant(IRConstValue(value))
        case .reflectDescriptor(let r): self = .reflectDescriptor(IRReflectType(r))
        case .localComposite(let inner): self = .localComposite(IRTypeDescriptor(inner))
        case .inferred: self = .inferred
        }
    }

    func toLilaType() -> LilaType {
        switch self {
        case .int8: return .int8
        case .int16: return .int16
        case .int32: return .int32
        case .int64: return .int64
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .float32: return .float32
        case .float64: return .float64
        case .string: return .string
        case .bool: return .bool
        case .void: return .void
        case .selfType: return .selfType
        case .custom(let name): return .custom(name)
        case .generic(let name, let args):
            return .generic(name: name, args: args.map { $0.toLilaType() })
        case .buffer(let element): return .buffer(element.toLilaType())
        case .moveRoot(let element): return .moveRoot(element.toLilaType())
        case .channelHandle(let element): return .channelHandle(element.toLilaType())
        case .pipeControlHandle: return .pipeControlHandle
        case .pendingHandle: return .pendingHandle
        case .pointer(let kind, let pointee): return .pointer(kind.lilaPointerKind, pointee.toLilaType())
        case .associated(let base, let member): return .associated(base: base.toLilaType(), member: member)
        case .tuple(let elements): return .tuple(elements.map { $0.toLilaType() })
        case .function(let params, let returnType, let effects):
            return .function(
                params: params.map { LilaFunctionParam(type: $0.type.toLilaType(), isTake: $0.isTake) },
                returnType: returnType.toLilaType(),
                effects: effects.lilaEffectSet
            )
        case .erasedClosure(let params, let returnType, let effects):
            return .erasedClosure(
                params: params.map { LilaFunctionParam(type: $0.type.toLilaType(), isTake: $0.isTake) },
                returnType: returnType.toLilaType(),
                effects: effects.lilaEffectSet
            )
        case .invocation(let returnType, let effects):
            return .invocation(returnType: returnType.toLilaType(), effects: effects.lilaEffectSet)
        case .threadHandle(let returnType): return .threadHandle(returnType: returnType.toLilaType())
        case .constant(let value): return .constant(value.lilaConstValue)
        case .reflectDescriptor(let r): return .reflectDescriptor(r.lilaReflectType)
        case .localComposite(let inner): return .localComposite(inner.toLilaType())
        case .inferred: return .inferred
        }
    }

    var descriptionName: String { toLilaType().descriptionName }
    var mangledName: String { toLilaType().mangledName }
}

// MARK: - Invocation descriptors

public extension IRInvocationDescriptor {
    init(_ descriptor: InvocationDescriptor) {
        self.init(
            targetCanonicalName: descriptor.targetCanonicalName,
            targetDisplayName: descriptor.targetDisplayName,
            args: descriptor.args.map {
                IRInvocationArgDescriptor(
                    name: $0.name,
                    type: IRTypeDescriptor($0.type),
                    access: $0.access,
                    isMutable: $0.isMutable,
                    isTransferred: $0.isTransferred
                )
            },
            returnType: IRTypeDescriptor(descriptor.returnType),
            annotations: IRAnnotations(descriptor.annotations),
            effectiveEffects: IREffectSet(descriptor.effectiveEffects),
            containsLocalAccess: descriptor.containsLocalAccess
        )
    }

    var lilaInvocationDescriptor: InvocationDescriptor {
        InvocationDescriptor(
            targetCanonicalName: targetCanonicalName,
            targetDisplayName: targetDisplayName,
            args: args.map {
                InvocationArgDescriptor(
                    name: $0.name,
                    type: $0.type.toLilaType(),
                    access: $0.access,
                    isMutable: $0.isMutable,
                    isTransferred: $0.isTransferred
                )
            },
            returnType: returnType.toLilaType(),
            annotations: annotations.lilaAnnotations,
            effectiveEffects: effectiveEffects.lilaEffectSet,
            containsLocalAccess: containsLocalAccess
        )
    }
}
