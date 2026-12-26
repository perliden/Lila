// LilaOverlayDictionary.swift
//
// Copy-on-write-friendly base + delta dictionary used for the large metadata
// maps on `LilaModuleTree`. A cached frozen stdlib tree keeps its maps in
// `base`; a per-compile user overlay only records touched entries in `delta`,
// so building an overlay never COW-clones the full stdlib declaration, source,
// token, or syntax map.

import Foundation

public struct LilaOverlayDictionary<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Entry {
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
        if delta.isEmpty { return base.count }
        return dictionary.count
    }

    public var isEmpty: Bool {
        delta.isEmpty ? base.isEmpty : dictionary.isEmpty
    }

    public var keys: Dictionary<Key, Value>.Keys { dictionary.keys }
    public var values: Dictionary<Key, Value>.Values { dictionary.values }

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
    public typealias Iterator = Dictionary<Key, Value>.Iterator

    public func makeIterator() -> Iterator {
        dictionary.makeIterator()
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
