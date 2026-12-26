// LilaOverlayDictionary.swift
//
// Copy-on-write-friendly base + delta dictionary used for the large metadata
// maps on `LilaModuleTree`. A cached frozen stdlib tree keeps its maps in
// `base`; a per-compile user overlay only records touched entries in `delta`,
// so building an overlay never COW-clones the full stdlib declaration, source,
// token, or syntax map.

import Foundation

public struct LilaOverlayDictionary<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    fileprivate enum Entry {
        case value(Value)
        case removed
    }

    private var base: [Key: Value]
    private var delta: [Key: Entry]

    public init() {
        self.base = [:]
        self.delta = [:]
    }

    public init(_ dictionary: [Key: Value]) {
        self.base = dictionary
        self.delta = [:]
    }

    public init(_ entries: [(key: Key, value: Value)]) {
        var dictionary: [Key: Value] = [:]
        dictionary.reserveCapacity(entries.count)
        for entry in entries {
            dictionary[entry.key] = entry.value
        }
        self.init(dictionary)
    }

    public subscript(key: Key) -> Value? {
        get {
            if let entry = delta[key] {
                switch entry {
                case .value(let value): return value
                case .removed: return nil
                }
            }
            return base[key]
        }
        set {
            if let newValue {
                delta[key] = .value(newValue)
            } else {
                delta[key] = .removed
            }
        }
    }

    @inline(__always)
    public func contains(_ key: Key) -> Bool {
        if let entry = delta[key] {
            if case .value = entry { return true }
            return false
        }
        return base[key] != nil
    }

    /// Materializes a regular dictionary (base entries plus overlay delta).
    public var dictionary: [Key: Value] {
        guard !delta.isEmpty else { return base }
        var merged = base
        for (key, entry) in delta {
            switch entry {
            case .value(let value): merged[key] = value
            case .removed: merged.removeValue(forKey: key)
            }
        }
        return merged
    }

    public var count: Int {
        guard !delta.isEmpty else { return base.count }
        var result = base.count
        for (key, entry) in delta {
            switch entry {
            case .value:
                if base[key] == nil { result += 1 }
            case .removed:
                if base[key] != nil { result -= 1 }
            }
        }
        return result
    }

    public var isEmpty: Bool {
        guard !delta.isEmpty else { return base.isEmpty }
        return count == 0
    }

    public var keys: [Key] {
        if delta.isEmpty { return Array(base.keys) }
        var result: [Key] = []
        result.reserveCapacity(count)
        for (key, _) in base where delta[key] == nil {
            result.append(key)
        }
        for (key, entry) in delta {
            if case .value = entry { result.append(key) }
        }
        return result
    }

    public var values: [Value] {
        var result: [Value] = []
        result.reserveCapacity(count)
        for entry in self {
            result.append(entry.value)
        }
        return result
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        base = [:]
        delta = [:]
        if !keepingCapacity {
            base.reserveCapacity(0)
            delta.reserveCapacity(0)
        }
    }

    public mutating func merge(
        _ other: [Key: Value],
        uniquingKeysWith combine: (Value, Value) throws -> Value
    ) rethrows {
        for (key, value) in other {
            if let existing = self[key] {
                self[key] = try combine(existing, value)
            } else {
                self[key] = value
            }
        }
    }

    public func mapValues<T>(_ transform: (Value) throws -> T) rethrows -> [Key: T] {
        try dictionary.mapValues(transform)
    }

    public func filter(_ isIncluded: (Element) throws -> Bool) rethrows -> [Key: Value] {
        try dictionary.filter(isIncluded)
    }
}

extension LilaOverlayDictionary: Sequence {
    public typealias Element = (key: Key, value: Value)

    public struct Iterator: IteratorProtocol {
        private var baseIterator: Dictionary<Key, Value>.Iterator
        private var deltaIterator: Dictionary<Key, Entry>.Iterator
        private let deltaLookup: [Key: Entry]

        fileprivate init(
            base: [Key: Value],
            delta: [Key: Entry]
        ) {
            self.baseIterator = base.makeIterator()
            self.deltaIterator = delta.makeIterator()
            self.deltaLookup = delta
        }

        public mutating func next() -> Element? {
            while let (key, value) = baseIterator.next() {
                if deltaLookup[key] == nil {
                    return (key, value)
                }
            }
            while let (key, entry) = deltaIterator.next() {
                if case .value(let value) = entry {
                    return (key, value)
                }
            }
            return nil
        }
    }

    public func makeIterator() -> Iterator {
        Iterator(base: base, delta: delta)
    }
}

extension LilaOverlayDictionary: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (Key, Value)...) {
        self.init(elements.map { (key: $0.0, value: $0.1) })
    }
}

extension LilaOverlayDictionary: Equatable where Value: Equatable {
    public static func == (lhs: LilaOverlayDictionary, rhs: LilaOverlayDictionary) -> Bool {
        lhs.dictionary == rhs.dictionary
    }
}
