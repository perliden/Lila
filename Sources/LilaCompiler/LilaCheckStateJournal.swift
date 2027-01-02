// LilaCheckStateJournal.swift
//
// Journaled mutation tracking for cacheable type-checker units. Instead of
// copying and diffing whole checker-state maps on every cache miss, state maps
// are wrapped in collection types that record the previous value of each
// touched key in the active journal frame(s). A completed frame then builds a
// `LilaCachedCheckDelta` by comparing only the touched keys.
//
// The journal is synchronous and confined to the compilation that owns its
// `CheckContext`; wrappers and the coordinator are never shared across tasks.

import Foundation

/// Every checker-state dictionary bucket covered by `LilaCachedCheckDelta`.
enum LilaJournalField: String, CaseIterable, Sendable {
    // Type environment (`LilaTypeEnv`)
    case instantiatedStructs
    case instantiatedUnions
    case instantiatedObjects
    case localNominalUnions
    case localNominalObjects
    case methodReferenceSignatures
    case typespecDefaultHelpers
    case cachedMonoDecls
    case persistedNewtypes
    case instantiatedFunctions
    case comptimeFunctions
    case specializedInvocationParams
    case specializedCallerEffects
    case comptimeInvocationLiterals
    case monomorphizedCallSpans
    case monomorphizedTypeSpans
    case objectWhereScopes

    // Root lexical scope (`LilaTypeScope` at `env.scopes[0]`)
    case scopeVariables
    case scopeFunctions
    case scopeFunctionAliases
    case scopeStructs
    case scopeUnions
    case scopeObjects
    case scopeNewtypes
    case scopeTypeAliases
    case scopeTypespecs
    case scopeTypespecAliases
    case scopeGenericAliases
    case scopeGenericFunctionAliases

    // Program check state (`ProgramCheckState`)
    case emittedMonoDeclsByDepth
    case genericMethodLoweredByOwner
    case loweredFuncDeclsByCanonical
    case loweredTypeDeclsByCanonical
    case topLevelLetComptimeInfo
    case whereLetComptimeDecls
    case unannotatedWhereHelperUsage
    case adaptsSummaries
    case templateStrictnessAggregates
    case capabilities
}

enum LilaJournalOldValue {
    case missing
    case present(Any)
}

struct LilaJournalFrame {
    let id: Int
    var records: [LilaJournalField: [AnyHashable: LilaJournalOldValue]] = [:]
}

/// Synchronous, task-confined stack of active delta-journal frames.
///
/// Safe as `@unchecked Sendable`: all mutations come from the single
/// synchronous compilation that owns the `CheckContext`; no frame or record is
/// shared with another task.
final class LilaCheckJournalCoordinator: @unchecked Sendable {
    private var frames: [LilaJournalFrame] = []
    private var nextFrameID = 0

    var isRecording: Bool { !frames.isEmpty }

    func begin() -> Int {
        nextFrameID += 1
        let id = nextFrameID
        frames.append(LilaJournalFrame(id: id))
        return id
    }

    func cancel(_ id: Int) {
        guard let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        frames.remove(at: idx)
    }

    func takeFrame(_ id: Int) -> LilaJournalFrame? {
        guard let idx = frames.firstIndex(where: { $0.id == id }) else { return nil }
        return frames.remove(at: idx)
    }

    @inline(__always)
    func record(_ field: LilaJournalField, key: AnyHashable, oldValue: Any?) {
        guard !frames.isEmpty else { return }
        let recorded: LilaJournalOldValue = oldValue.map { .present($0) } ?? .missing
        for idx in frames.indices where frames[idx].records[field]?[key] == nil {
            frames[idx].records[field, default: [:]][key] = recorded
        }
    }

    /// Returns the recorded old value for a key in a frame if it was touched.
    func oldValue(in frame: LilaJournalFrame, field: LilaJournalField, key: AnyHashable) -> LilaJournalOldValue? {
        frame.records[field]?[key]
    }
}

/// Dictionary wrapper that forwards all collection operations to ordinary
/// dictionary storage and journals the previous value of touched keys.
public struct LilaJournaledDictionary<Key: Hashable, Value>: Collection {
    public typealias Element = (key: Key, value: Value)
    public typealias Index = Dictionary<Key, Value>.Index

    private var storage: [Key: Value]
    let field: LilaJournalField
    var coordinator: LilaCheckJournalCoordinator?

    init(_ field: LilaJournalField = .instantiatedStructs) {
        self.storage = [:]
        self.field = field
        self.coordinator = nil
    }

    init(_ field: LilaJournalField, _ dictionary: [Key: Value]) {
        self.storage = dictionary
        self.field = field
        self.coordinator = nil
    }

    init(_ field: LilaJournalField, dictionary: [Key: Value]) {
        self.storage = dictionary
        self.field = field
        self.coordinator = nil
    }

    public var dictionary: [Key: Value] { storage }

    @inline(__always)
    private func record(_ key: Key) {
        guard let coordinator, coordinator.isRecording else { return }
        coordinator.record(field, key: AnyHashable(key), oldValue: storage[key])
    }

    public var startIndex: Index { storage.startIndex }
    public var endIndex: Index { storage.endIndex }
    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var keys: Dictionary<Key, Value>.Keys { storage.keys }
    public var values: Dictionary<Key, Value>.Values { storage.values }

    public func index(after i: Index) -> Index { storage.index(after: i) }

    public subscript(position: Index) -> Element { storage[position] }

    public subscript(key: Key) -> Value? {
        get { storage[key] }
        set {
            record(key)
            if let newValue {
                storage[key] = newValue
            } else {
                storage.removeValue(forKey: key)
            }
        }
        _modify {
            record(key)
            var current = storage[key]
            yield &current
            if let current {
                storage[key] = current
            } else {
                storage.removeValue(forKey: key)
            }
        }
    }

    public subscript(key: Key, default defaultValue: @autoclosure () -> Value) -> Value {
        get { storage[key] ?? defaultValue() }
        set {
            record(key)
            storage[key] = newValue
        }
        _modify {
            record(key)
            var current = storage[key] ?? defaultValue()
            yield &current
            storage[key] = current
        }
    }

    public mutating func updateValue(_ value: Value, forKey key: Key) -> Value? {
        record(key)
        return storage.updateValue(value, forKey: key)
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        record(key)
        return storage.removeValue(forKey: key)
    }

    public mutating func removeAll(keepingCapacity keepCapacity: Bool = false) {
        if coordinator?.isRecording == true {
            for key in storage.keys {
                coordinator?.record(field, key: AnyHashable(key), oldValue: storage[key])
            }
        }
        storage.removeAll(keepingCapacity: keepCapacity)
    }

    public mutating func merge(
        _ other: [Key: Value],
        uniquingKeysWith combine: (Value, Value) throws -> Value
    ) rethrows {
        for (key, value) in other {
            record(key)
            if let existing = storage[key] {
                storage[key] = try combine(existing, value)
            } else {
                storage[key] = value
            }
        }
    }

    public mutating func merge(
        _ other: LilaJournaledDictionary<Key, Value>,
        uniquingKeysWith combine: (Value, Value) throws -> Value
    ) rethrows {
        try merge(other.storage, uniquingKeysWith: combine)
    }

    public mutating func reserveCapacity(_ minimumCapacity: Int) {
        storage.reserveCapacity(minimumCapacity)
    }

    public func filter(_ isIncluded: (Element) throws -> Bool) rethrows -> [Key: Value] {
        try storage.filter(isIncluded)
    }

    public func mapValues<T>(_ transform: (Value) throws -> T) rethrows -> [Key: T] {
        try storage.mapValues(transform)
    }

    public func compactMapValues<T>(_ transform: (Value) throws -> T?) rethrows -> [Key: T] {
        try storage.compactMapValues(transform)
    }
}

extension LilaJournaledDictionary: Equatable where Value: Equatable {
    public static func == (lhs: LilaJournaledDictionary, rhs: LilaJournaledDictionary) -> Bool {
        lhs.storage == rhs.storage
    }
}

extension LilaJournaledDictionary: Sendable where Key: Sendable, Value: Sendable {}

extension LilaJournaledDictionary: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (Key, Value)...) {
        var dict: [Key: Value] = [:]
        for (key, value) in elements {
            dict[key] = value
        }
        self.init(.instantiatedStructs, dict)
    }
}

extension LilaJournaledDictionary: Codable where Key: Codable, Value: Codable {
    public init(from decoder: Decoder) throws {
        self.init(.instantiatedStructs)
        self.storage = try decoder.singleValueContainer().decode([Key: Value].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storage)
    }
}

/// Marker protocol for journalable state containers so owners can attach the
/// active coordinator without reaching into generic storage details.
protocol LilaCoordinatorAttachable {
    mutating func attachCoordinator(_ coordinator: LilaCheckJournalCoordinator?)
}

/// Stable hashing hook so compile-time memo fingerprints ignore journal
/// bookkeeping (coordinator/frame state) and encode only dictionary contents.
protocol LilaComptimeStableHashableValue {
    var lilaComptimeStableHashString: String { get }
}

extension LilaJournaledDictionary: LilaComptimeStableHashableValue {
    var lilaComptimeStableHashString: String {
        "J{\(LilaComptimeHash.encode(storage))}"
    }
}

extension LilaJournaledDictionary: LilaCoordinatorAttachable {
    mutating func attachCoordinator(_ coordinator: LilaCheckJournalCoordinator?) {
        self.coordinator = coordinator
    }
}

// MARK: - Journal Handle & Delta Builder

/// One active cacheable-unit journal. Captures only the previous value of
/// state entries actually touched while the unit runs, then builds a
/// `LilaCachedCheckDelta` from those entries at `finish`.
final class LilaCheckStateJournal {
    private let coordinator: LilaCheckJournalCoordinator
    private let frameID: Int
    private var completed = false

    private let beforeCachedComptimeDecls: [LilaStmt]
    private let beforeTemplateStrictnessOrder: [String]
    private let beforeCapturedNestedFunctionCanonicals: Set<String>
    private let beforeWarnings: [LilaCompileWarning]
    private let beforeErrors: [LilaCompileError]

    private init(
        coordinator: LilaCheckJournalCoordinator,
        frameID: Int,
        program: LilaTypeChecker.ProgramCheckState
    ) {
        self.coordinator = coordinator
        self.frameID = frameID
        self.beforeCachedComptimeDecls = program.env.cachedComptimeDecls
        self.beforeTemplateStrictnessOrder = program.templateStrictnessOrder
        self.beforeCapturedNestedFunctionCanonicals = program.capturedNestedFunctionCanonicals
        self.beforeWarnings = program.strictness.warnings
        self.beforeErrors = program.strictness.errors
    }

    static func begin(on ctx: LilaTypeChecker.CheckContext) -> LilaCheckStateJournal {
        let coordinator = ctx.program.journalCoordinator
        let frameID = coordinator.begin()
        return LilaCheckStateJournal(
            coordinator: coordinator,
            frameID: frameID,
            program: ctx.program
        )
    }

    deinit {
        if !completed {
            coordinator.cancel(frameID)
        }
    }

    /// Rolls back every journaled mutation recorded by a speculative frame.
    static func rollback(frameID: Int, program: LilaTypeChecker.ProgramCheckState) -> Bool {
        guard let frame = program.journalCoordinator.takeFrame(frameID) else { return false }
        var ok = true
        func restoreDictionary<Key: Hashable, Value>(
            _ field: LilaJournalField,
            _ dictionary: inout LilaJournaledDictionary<Key, Value>
        ) {
            guard ok, let records = frame.records[field] else { return }
            for (anyKey, old) in records {
                guard let key = anyKey.base as? Key else { ok = false; return }
                switch old {
                case .missing:
                    _ = dictionary.removeValue(forKey: key)
                case .present(let value):
                    guard let typed = value as? Value else { ok = false; return }
                    dictionary[key] = typed
                }
            }
        }
        restoreDictionary(.instantiatedStructs, &program.env.instantiatedStructs)
        restoreDictionary(.instantiatedUnions, &program.env.instantiatedUnions)
        restoreDictionary(.instantiatedObjects, &program.env.instantiatedObjects)
        restoreDictionary(.localNominalUnions, &program.env.localNominalUnions)
        restoreDictionary(.localNominalObjects, &program.env.localNominalObjects)
        restoreDictionary(.methodReferenceSignatures, &program.env.methodReferenceSignatures)
        restoreDictionary(.typespecDefaultHelpers, &program.env.typespecDefaultHelpers)
        restoreDictionary(.cachedMonoDecls, &program.env.cachedMonoDecls)
        restoreDictionary(.persistedNewtypes, &program.env.persistedNewtypes)
        restoreDictionary(.instantiatedFunctions, &program.env.instantiatedFunctions)
        restoreDictionary(.comptimeFunctions, &program.env.comptimeFunctions)
        restoreDictionary(.specializedInvocationParams, &program.env.specializedInvocationParams)
        restoreDictionary(.specializedCallerEffects, &program.env.specializedCallerEffects)
        restoreDictionary(.comptimeInvocationLiterals, &program.env.comptimeInvocationLiterals)
        restoreDictionary(.monomorphizedCallSpans, &program.env.monomorphizedCallSpans)
        restoreDictionary(.monomorphizedTypeSpans, &program.env.monomorphizedTypeSpans)
        restoreDictionary(.objectWhereScopes, &program.env.objectWhereScopes)
        restoreDictionary(.emittedMonoDeclsByDepth, &program.emittedMonoDeclsByDepth)
        restoreDictionary(.genericMethodLoweredByOwner, &program.genericMethodLoweredByOwner)
        restoreDictionary(.loweredFuncDeclsByCanonical, &program.loweredFuncDeclsByCanonical)
        restoreDictionary(.loweredTypeDeclsByCanonical, &program.loweredTypeDeclsByCanonical)
        restoreDictionary(.topLevelLetComptimeInfo, &program.topLevelLetComptimeInfo)
        restoreDictionary(.whereLetComptimeDecls, &program.whereLetComptimeDecls)
        restoreDictionary(.unannotatedWhereHelperUsage, &program.unannotatedWhereHelperUsage)
        restoreDictionary(.adaptsSummaries, &program.adaptsSummaries)
        restoreDictionary(.templateStrictnessAggregates, &program.templateStrictnessAggregates)
        if ok, let records = frame.records[.capabilities] {
            for (anyKey, old) in records {
                guard let key = anyKey.base as? LilaTypeChecker.CapabilitiesCache.Key else { ok = false; break }
                switch old {
                case .missing:
                    program.capabilitiesCache.restoreEntry(key, value: nil)
                case .present(let value):
                    guard let typed = value as? LilaTypeChecker.TypeCapabilities else { ok = false; break }
                    program.capabilitiesCache.restoreEntry(key, value: typed)
                }
            }
        }
        if ok, program.env.scopes.indices.contains(0) {
            restoreDictionary(.scopeVariables, &program.env.scopes[0].variables)
            restoreDictionary(.scopeFunctions, &program.env.scopes[0].functions)
            restoreDictionary(.scopeFunctionAliases, &program.env.scopes[0].functionAliases)
            restoreDictionary(.scopeStructs, &program.env.scopes[0].structs)
            restoreDictionary(.scopeUnions, &program.env.scopes[0].unions)
            restoreDictionary(.scopeObjects, &program.env.scopes[0].objects)
            restoreDictionary(.scopeNewtypes, &program.env.scopes[0].newtypes)
            restoreDictionary(.scopeTypeAliases, &program.env.scopes[0].typeAliases)
            restoreDictionary(.scopeTypespecs, &program.env.scopes[0].typespecs)
            restoreDictionary(.scopeTypespecAliases, &program.env.scopes[0].typespecAliases)
            restoreDictionary(.scopeGenericAliases, &program.env.scopes[0].genericAliases)
            restoreDictionary(.scopeGenericFunctionAliases, &program.env.scopes[0].genericFunctionAliases)
        }
        return ok
    }

    /// Pops the frame and returns a replayable delta, or nil when a
    /// non-replayable mutation (e.g. a removal) occurred.
    func finish(_ ctx: LilaTypeChecker.CheckContext) -> LilaCachedCheckDelta? {
        guard !completed else { return nil }
        completed = true
        guard let frame = coordinator.takeFrame(frameID) else { return nil }
        return Self.makeDelta(frame: frame, journal: self, program: ctx.program)
    }

    private static func decodeOldValue<Value>(
        _ type: Value.Type,
        from old: LilaJournalOldValue
    ) -> (valid: Bool, value: Value?) {
        switch old {
        case .missing:
            return (true, nil)
        case .present(let any):
            guard let value = any as? Value else { return (false, nil) }
            return (true, value)
        }
    }

    private static func dictionaryChanges<Key: Hashable, Value: Equatable>(
        field: LilaJournalField,
        frame: LilaJournalFrame,
        current: LilaJournaledDictionary<Key, Value>
    ) -> [Key: Value]? {
        guard let records = frame.records[field] else { return [:] }
        var changes: [Key: Value] = [:]
        for (anyKey, old) in records {
            guard let key = anyKey.base as? Key else { return nil }
            let decoded = decodeOldValue(Value.self, from: old)
            guard decoded.valid else { return nil }
            let oldValue = decoded.value
            let newValue = current[key]
            switch (oldValue, newValue) {
            case (nil, nil):
                break
            case (nil, let newValue?):
                changes[key] = newValue
            case (let oldValue?, nil):
                // Removals cannot be replayed additively by the current delta format.
                _ = oldValue
                return nil
            case (let oldValue?, let newValue?):
                if oldValue != newValue {
                    changes[key] = newValue
                }
            }
        }
        return changes
    }

    private static func genericMethodChanges(
        frame: LilaJournalFrame,
        current: LilaJournaledDictionary<String, [String: LilaObjectMethod]>
    ) -> [String: [String: LilaObjectMethod]]? {
        guard let records = frame.records[.genericMethodLoweredByOwner] else { return [:] }
        var changes: [String: [String: LilaObjectMethod]] = [:]
        for (anyKey, old) in records {
            guard let owner = anyKey.base as? String else { return nil }
            let decoded = decodeOldValue([String: LilaObjectMethod].self, from: old)
            guard decoded.valid else { return nil }
            let oldMethods = decoded.value ?? [:]
            guard let newMethods = current[owner] else { continue }
            var added: [String: LilaObjectMethod] = [:]
            for (name, method) in newMethods where oldMethods[name] != method {
                added[name] = method
            }
            if !added.isEmpty {
                changes[owner] = added
            }
        }
        return changes
    }

    private static func arraySuffix<Element: Equatable>(
        _ before: [Element],
        _ after: [Element]
    ) -> [Element]? {
        guard after.count >= before.count else { return nil }
        if before.isEmpty { return after }
        guard Array(after.prefix(before.count)) == before else { return nil }
        return Array(after.dropFirst(before.count))
    }

    private static func emittedChanges(
        frame: LilaJournalFrame,
        current: LilaJournaledDictionary<Int, [LilaStmt]>
    ) -> [Int: [LilaStmt]]? {
        guard let records = frame.records[.emittedMonoDeclsByDepth] else { return [:] }
        var appended: [Int: [LilaStmt]] = [:]
        for (anyKey, old) in records {
            guard let depth = anyKey.base as? Int else { return nil }
            let decoded = decodeOldValue([LilaStmt].self, from: old)
            guard decoded.valid else { return nil }
            guard let afterDecls = current[depth] else { continue }
            guard let suffix = arraySuffix(decoded.value ?? [], afterDecls) else { return nil }
            if !suffix.isEmpty {
                appended[depth] = suffix
            }
        }
        return appended
    }

    private static func scopeChanges(
        frame: LilaJournalFrame,
        current root: LilaTypeScope
    ) -> (valid: Bool, scope: LilaTypeScope?) {
        guard let vars = dictionaryChanges(field: .scopeVariables, frame: frame, current: root.variables),
              let funcs = dictionaryChanges(field: .scopeFunctions, frame: frame, current: root.functions),
              let funcAliases = dictionaryChanges(field: .scopeFunctionAliases, frame: frame, current: root.functionAliases),
              let structs = dictionaryChanges(field: .scopeStructs, frame: frame, current: root.structs),
              let unions = dictionaryChanges(field: .scopeUnions, frame: frame, current: root.unions),
              let objects = dictionaryChanges(field: .scopeObjects, frame: frame, current: root.objects),
              let newtypes = dictionaryChanges(field: .scopeNewtypes, frame: frame, current: root.newtypes),
              let typeAliases = dictionaryChanges(field: .scopeTypeAliases, frame: frame, current: root.typeAliases),
              let typespecs = dictionaryChanges(field: .scopeTypespecs, frame: frame, current: root.typespecs),
              let typespecAliases = dictionaryChanges(field: .scopeTypespecAliases, frame: frame, current: root.typespecAliases),
              let genericAliases = dictionaryChanges(field: .scopeGenericAliases, frame: frame, current: root.genericAliases),
              let genericFunctionAliases = dictionaryChanges(field: .scopeGenericFunctionAliases, frame: frame, current: root.genericFunctionAliases)
        else {
            return (false, nil)
        }
        let anyChanged = !vars.isEmpty || !funcs.isEmpty || !funcAliases.isEmpty || !structs.isEmpty
            || !unions.isEmpty || !objects.isEmpty || !newtypes.isEmpty || !typeAliases.isEmpty
            || !typespecs.isEmpty || !typespecAliases.isEmpty || !genericAliases.isEmpty
            || !genericFunctionAliases.isEmpty
        guard anyChanged else { return (true, nil) }
        var scope = LilaTypeScope()
        scope.variables = LilaJournaledDictionary(.scopeVariables, vars)
        scope.functions = LilaJournaledDictionary(.scopeFunctions, funcs)
        scope.functionAliases = LilaJournaledDictionary(.scopeFunctionAliases, funcAliases)
        scope.structs = LilaJournaledDictionary(.scopeStructs, structs)
        scope.unions = LilaJournaledDictionary(.scopeUnions, unions)
        scope.objects = LilaJournaledDictionary(.scopeObjects, objects)
        scope.newtypes = LilaJournaledDictionary(.scopeNewtypes, newtypes)
        scope.typeAliases = LilaJournaledDictionary(.scopeTypeAliases, typeAliases)
        scope.typespecs = LilaJournaledDictionary(.scopeTypespecs, typespecs)
        scope.typespecAliases = LilaJournaledDictionary(.scopeTypespecAliases, typespecAliases)
        scope.genericAliases = LilaJournaledDictionary(.scopeGenericAliases, genericAliases)
        scope.genericFunctionAliases = LilaJournaledDictionary(.scopeGenericFunctionAliases, genericFunctionAliases)
        return (true, scope)
    }

    private static func makeTemplateStrictnessDelta(
        previous: LilaTypeChecker.TemplateStrictnessAggregate?,
        aggregate: LilaTypeChecker.TemplateStrictnessAggregate
    ) -> LilaCachedTemplateStrictnessDelta? {
        guard previous == nil || previous != aggregate else { return nil }
        let countDelta = aggregate.specializationCount - (previous?.specializationCount ?? 0)
        let readAdded = aggregate.readParams.subtracting(previous?.readParams ?? [])
        let mutatedAdded = aggregate.mutatedParams.subtracting(previous?.mutatedParams ?? [])
        let effectsAdded = aggregate.usedEffects.subtracting(previous?.usedEffects ?? [])
        let didMutateAdded = aggregate.didMutateSelf && !(previous?.didMutateSelf ?? false)
        let purityAdded = aggregate.violatesPurity && !(previous?.violatesPurity ?? false)
        let invokedAdded = aggregate.invokedEffectAgnosticRequirement
            && !(previous?.invokedEffectAgnosticRequirement ?? false)
        let sawAdaptingAdded = aggregate.sawAdaptingOperation
            && !(previous?.sawAdaptingOperation ?? false)
        if previous != nil, countDelta == 0, readAdded.isEmpty, mutatedAdded.isEmpty,
           effectsAdded.isEmpty, !didMutateAdded, !purityAdded, !invokedAdded, !sawAdaptingAdded {
            return nil
        }
        return LilaCachedTemplateStrictnessDelta(
            displayName: aggregate.displayName,
            annotations: aggregate.annotations,
            level: aggregate.level,
            isSingleExprBody: aggregate.isSingleExprBody,
            isExempt: aggregate.isExempt,
            paramNames: aggregate.paramNames,
            isMutatingMethod: aggregate.isMutatingMethod,
            objectName: aggregate.objectName,
            requiresMutatingViaTypespec: aggregate.requiresMutatingViaTypespec,
            specializationCountDelta: countDelta,
            readParamsAdded: readAdded,
            mutatedParamsAdded: mutatedAdded,
            didMutateSelfAdded: didMutateAdded,
            usedEffectsAdded: effectsAdded,
            violatesPurityAdded: purityAdded,
            invokedEffectAgnosticRequirementAdded: invokedAdded,
            sawAdaptingOperationAdded: sawAdaptingAdded
        )
    }

    private static func templateStrictnessChanges(
        frame: LilaJournalFrame,
        current: LilaJournaledDictionary<String, LilaTypeChecker.TemplateStrictnessAggregate>
    ) -> [String: LilaCachedTemplateStrictnessDelta]? {
        guard let records = frame.records[.templateStrictnessAggregates] else { return [:] }
        var result: [String: LilaCachedTemplateStrictnessDelta] = [:]
        for (anyKey, old) in records {
            guard let key = anyKey.base as? String else { return nil }
            let decoded = decodeOldValue(LilaTypeChecker.TemplateStrictnessAggregate.self, from: old)
            guard decoded.valid else { return nil }
            guard let aggregate = current[key] else { continue }
            if let delta = makeTemplateStrictnessDelta(previous: decoded.value, aggregate: aggregate) {
                result[key] = delta
            }
        }
        return result
    }

    private static func makeDelta(
        frame: LilaJournalFrame,
        journal: LilaCheckStateJournal,
        program: LilaTypeChecker.ProgramCheckState
    ) -> LilaCachedCheckDelta? {
        let env = program.env
        guard env.scopes.indices.contains(0) else { return nil }
        let scopeResult = scopeChanges(frame: frame, current: env.scopes[0])
        guard scopeResult.valid else { return nil }
        guard let structChanges = dictionaryChanges(field: .instantiatedStructs, frame: frame, current: env.instantiatedStructs),
              let unionChanges = dictionaryChanges(field: .instantiatedUnions, frame: frame, current: env.instantiatedUnions),
              let objectChanges = dictionaryChanges(field: .instantiatedObjects, frame: frame, current: env.instantiatedObjects),
              let localUnionChanges = dictionaryChanges(field: .localNominalUnions, frame: frame, current: env.localNominalUnions),
              let localObjectChanges = dictionaryChanges(field: .localNominalObjects, frame: frame, current: env.localNominalObjects),
              let methodRefChanges = dictionaryChanges(field: .methodReferenceSignatures, frame: frame, current: env.methodReferenceSignatures),
              let defaultHelperChanges = dictionaryChanges(field: .typespecDefaultHelpers, frame: frame, current: env.typespecDefaultHelpers),
              let monoDeclChanges = dictionaryChanges(field: .cachedMonoDecls, frame: frame, current: env.cachedMonoDecls),
              let newtypeChanges = dictionaryChanges(field: .persistedNewtypes, frame: frame, current: env.persistedNewtypes),
              let funcChanges = dictionaryChanges(field: .instantiatedFunctions, frame: frame, current: env.instantiatedFunctions),
              let comptimeFuncChanges = dictionaryChanges(field: .comptimeFunctions, frame: frame, current: env.comptimeFunctions),
              let invParamChanges = dictionaryChanges(field: .specializedInvocationParams, frame: frame, current: env.specializedInvocationParams),
              let callerEffectChanges = dictionaryChanges(field: .specializedCallerEffects, frame: frame, current: env.specializedCallerEffects),
              let invocationLiteralChanges = dictionaryChanges(field: .comptimeInvocationLiterals, frame: frame, current: env.comptimeInvocationLiterals),
              let callSpanChanges = dictionaryChanges(field: .monomorphizedCallSpans, frame: frame, current: env.monomorphizedCallSpans),
              let typeSpanChanges = dictionaryChanges(field: .monomorphizedTypeSpans, frame: frame, current: env.monomorphizedTypeSpans),
              let whereScopeChanges = dictionaryChanges(field: .objectWhereScopes, frame: frame, current: env.objectWhereScopes),
              let whereHelperChanges = dictionaryChanges(field: .unannotatedWhereHelperUsage, frame: frame, current: program.unannotatedWhereHelperUsage),
              let adaptsSummaryChanges = dictionaryChanges(field: .adaptsSummaries, frame: frame, current: program.adaptsSummaries),
              let loweredFuncChanges = dictionaryChanges(field: .loweredFuncDeclsByCanonical, frame: frame, current: program.loweredFuncDeclsByCanonical),
              let loweredTypeChanges = dictionaryChanges(field: .loweredTypeDeclsByCanonical, frame: frame, current: program.loweredTypeDeclsByCanonical),
              let topLetChanges = dictionaryChanges(field: .topLevelLetComptimeInfo, frame: frame, current: program.topLevelLetComptimeInfo),
              let whereLetChanges = dictionaryChanges(field: .whereLetComptimeDecls, frame: frame, current: program.whereLetComptimeDecls),
              let templateChanges = templateStrictnessChanges(frame: frame, current: program.templateStrictnessAggregates),
              let emittedChanges = emittedChanges(frame: frame, current: program.emittedMonoDeclsByDepth),
              let genericMethodLoweredChanges = genericMethodChanges(frame: frame, current: program.genericMethodLoweredByOwner)
        else {
            return nil
        }
        guard let cachedComptimeAppended = arraySuffix(
            journal.beforeCachedComptimeDecls,
            program.env.cachedComptimeDecls
        ),
            let templateOrderAppended = arraySuffix(
                journal.beforeTemplateStrictnessOrder,
                program.templateStrictnessOrder
            ),
            let warningsAppended = arraySuffix(
                journal.beforeWarnings,
                program.strictness.warnings
            ),
            let errorsAppended = arraySuffix(
                journal.beforeErrors,
                program.strictness.errors
            )
        else {
            return nil
        }
        let capturedAppended = program.capturedNestedFunctionCanonicals
            .subtracting(journal.beforeCapturedNestedFunctionCanonicals)
            .sorted()
        var delta = LilaCachedCheckDelta(
            rootScopeChanges: scopeResult.scope,
            nextUniqueIDMinimum: env.nextUniqueID,
            instantiatedStructsChanges: structChanges,
            instantiatedUnionsChanges: unionChanges,
            instantiatedObjectsChanges: objectChanges,
            localNominalUnionsChanges: localUnionChanges,
            localNominalObjectsChanges: localObjectChanges,
            methodReferenceSignaturesChanges: methodRefChanges,
            typespecDefaultHelpersChanges: defaultHelperChanges,
            cachedMonoDeclsChanges: monoDeclChanges,
            persistedNewtypesChanges: newtypeChanges,
            instantiatedFunctionsChanges: funcChanges,
            comptimeFunctionsChanges: comptimeFuncChanges,
            specializedInvocationParamsChanges: invParamChanges,
            specializedCallerEffectsChanges: callerEffectChanges,
            comptimeInvocationLiteralsChanges: invocationLiteralChanges,
            cachedComptimeDeclsAppended: cachedComptimeAppended,
            monomorphizedCallSpansChanges: callSpanChanges,
            monomorphizedTypeSpansChanges: typeSpanChanges,
            objectWhereScopesChanges: whereScopeChanges,
            closureCounterMinimum: program.closureCounter,
            capturedNestedFunctionCanonicalsAppended: capturedAppended,
            unannotatedWhereHelperUsageChanges: whereHelperChanges,
            adaptsSummariesChanges: adaptsSummaryChanges,
            loweredFuncDeclsByCanonicalChanges: loweredFuncChanges,
            loweredTypeDeclsByCanonicalChanges: loweredTypeChanges,
            topLevelLetComptimeInfoChanges: topLetChanges,
            whereLetComptimeDeclsChanges: whereLetChanges,
            templateStrictnessAggregatesChanges: templateChanges,
            templateStrictnessOrderAppended: templateOrderAppended,
            emittedMonoDeclsByDepthAppended: emittedChanges,
            genericMethodLoweredByOwnerChanges: genericMethodLoweredChanges,
            warningsAppended: warningsAppended,
            errorsAppended: errorsAppended
        )
        bundlePreExistingDependencies(into: &delta, program: program)
        return delta
    }
}
