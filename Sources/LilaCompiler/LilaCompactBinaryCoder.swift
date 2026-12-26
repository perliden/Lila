// LilaCompactBinaryCoder.swift
//
// Compact direct binary codec for cache DTOs. The cache DTO graph is ordinary
// `Codable` data (primitives, optionals, arrays, dictionaries, sets, structs,
// and single-payload enums); encoding it directly avoids Foundation binary
// plist's intermediate NSDictionary/NSKeyedArchiver allocation overhead, which
// dominated warm persistent-cache checks for multi-megabyte artifacts.

import Foundation

enum LilaCompactBinaryCoder {
    static let magic: [UInt8] = Array("LILABIN1".utf8)

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let writer = LilaCompactWriter()
        writer.bytes.append(contentsOf: magic)
        let encoder = LilaCompactEncoder(writer: writer)
        try value.encode(to: encoder)
        return Data(writer.bytes)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let bytes = [UInt8](data)
        guard bytes.count >= magic.count,
              bytes.prefix(magic.count).elementsEqual(magic) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "invalid compact cache payload magic")
            )
        }
        var reader = LilaCompactReader(bytes: bytes, offset: magic.count)
        let value = try reader.readValue()
        guard reader.offset == bytes.count else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "trailing bytes in compact cache payload")
            )
        }
        return try T(from: LilaCompactDecoder(value: value))
    }
}

// MARK: - Wire tags

private enum LilaCompactTag {
    static let end: UInt8 = 0
    static let null: UInt8 = 1
    static let falseValue: UInt8 = 2
    static let trueValue: UInt8 = 3
    static let signedInt: UInt8 = 4
    static let unsignedInt: UInt8 = 5
    static let double: UInt8 = 6
    static let string: UInt8 = 7
    static let array: UInt8 = 8
    static let object: UInt8 = 9
}

private final class LilaCompactWriter {
    var bytes: [UInt8] = []

    func writeByte(_ byte: UInt8) {
        bytes.append(byte)
    }

    func writeVarUInt(_ value: UInt64) {
        var rem = value
        while rem >= 0x80 {
            bytes.append(UInt8((rem & 0x7F) | 0x80))
            rem >>= 7
        }
        bytes.append(UInt8(rem))
    }

    func writeVarInt(_ value: Int64) {
        let bits = UInt64(bitPattern: value)
        writeVarUInt((bits << 1) ^ UInt64(bitPattern: value >> 63))
    }

    func writeString(_ value: String) {
        let utf8 = value.utf8
        writeVarUInt(UInt64(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    func writeDouble(_ value: Double) {
        let bits = value.bitPattern.littleEndian
        for shift in stride(from: 0, through: 56, by: 8) {
            bytes.append(UInt8((bits >> UInt64(shift)) & 0xFF))
        }
    }

    func writeObjectKey(_ key: String) {
        let utf8 = key.utf8
        writeVarUInt(UInt64(utf8.count) &+ 1)
        bytes.append(contentsOf: utf8)
    }
}

private struct LilaCompactEncodingContext {
    let writer: LilaCompactWriter
    let codingPath: [CodingKey]
}

// MARK: - Encoding

private final class LilaCompactEncoder: Encoder {
    let writer: LilaCompactWriter
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    init(writer: LilaCompactWriter, codingPath: [CodingKey] = []) {
        self.writer = writer
        self.codingPath = codingPath
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        writer.writeByte(LilaCompactTag.object)
        let box = LilaCompactKeyedEncodingBox<Key>(writer: writer, codingPath: codingPath)
        return KeyedEncodingContainer(box)
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        writer.writeByte(LilaCompactTag.array)
        return LilaCompactUnkeyedEncodingBox(writer: writer, codingPath: codingPath)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        LilaCompactSingleValueEncodingBox(writer: writer, codingPath: codingPath)
    }
}

private final class LilaCompactKeyedEncodingBox<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let writer: LilaCompactWriter
    let codingPath: [CodingKey]

    init(writer: LilaCompactWriter, codingPath: [CodingKey]) {
        self.writer = writer
        self.codingPath = codingPath
    }

    deinit {
        writer.writeByte(LilaCompactTag.end)
    }

    private func writeKey(_ key: Key) {
        writer.writeObjectKey(key.stringValue)
    }

    func encodeNil(forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.null)
    }

    func encode(_ value: Bool, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(value ? LilaCompactTag.trueValue : LilaCompactTag.falseValue)
    }

    func encode(_ value: String, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.string)
        writer.writeString(value)
    }

    func encode(_ value: Double, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(value)
    }

    func encode(_ value: Float, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(Double(value))
    }

    func encode(_ value: Int, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int8, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int16, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int32, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int64, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(value)
    }

    func encode(_ value: UInt, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt8, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt16, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt32, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt64, forKey key: Key) throws {
        writeKey(key)
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(value)
    }

    func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        writeKey(key)
        let encoder = LilaCompactEncoder(writer: writer, codingPath: codingPath + [key])
        try value.encode(to: encoder)
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        writeKey(key)
        let encoder = LilaCompactEncoder(writer: writer, codingPath: codingPath + [key])
        return encoder.container(keyedBy: keyType)
    }

    func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        writeKey(key)
        let encoder = LilaCompactEncoder(writer: writer, codingPath: codingPath + [key])
        return encoder.unkeyedContainer()
    }

    func superEncoder() -> Encoder {
        LilaCompactEncoder(writer: writer, codingPath: codingPath)
    }

    func superEncoder(forKey key: Key) -> Encoder {
        writeKey(key)
        return LilaCompactEncoder(writer: writer, codingPath: codingPath + [key])
    }
}

private final class LilaCompactUnkeyedEncodingBox: UnkeyedEncodingContainer {
    let writer: LilaCompactWriter
    let codingPath: [CodingKey]
    private(set) var count = 0

    init(writer: LilaCompactWriter, codingPath: [CodingKey]) {
        self.writer = writer
        self.codingPath = codingPath
    }

    deinit {
        writer.writeByte(LilaCompactTag.end)
    }

    private func nextPath(_ index: Int) -> [CodingKey] {
        codingPath + [LilaCompactIndexKey(index: index)]
    }

    private func advance() -> Int {
        let idx = count
        count += 1
        return idx
    }

    func encodeNil() throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.null)
    }

    func encode(_ value: Bool) throws {
        _ = advance()
        writer.writeByte(value ? LilaCompactTag.trueValue : LilaCompactTag.falseValue)
    }

    func encode(_ value: String) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.string)
        writer.writeString(value)
    }

    func encode(_ value: Double) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(value)
    }

    func encode(_ value: Float) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(Double(value))
    }

    func encode(_ value: Int) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int8) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int16) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int32) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int64) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(value)
    }

    func encode(_ value: UInt) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt8) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt16) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt32) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt64) throws {
        _ = advance()
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(value)
    }

    func encode<T: Encodable>(_ value: T) throws {
        let idx = advance()
        let encoder = LilaCompactEncoder(writer: writer, codingPath: nextPath(idx))
        try value.encode(to: encoder)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let idx = advance()
        let encoder = LilaCompactEncoder(writer: writer, codingPath: nextPath(idx))
        return encoder.container(keyedBy: keyType)
    }

    func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let idx = advance()
        let encoder = LilaCompactEncoder(writer: writer, codingPath: nextPath(idx))
        return encoder.unkeyedContainer()
    }

    func superEncoder() -> Encoder {
        let idx = advance()
        return LilaCompactEncoder(writer: writer, codingPath: nextPath(idx))
    }
}

private struct LilaCompactSingleValueEncodingBox: SingleValueEncodingContainer {
    let writer: LilaCompactWriter
    let codingPath: [CodingKey]

    func encodeNil() throws {
        writer.writeByte(LilaCompactTag.null)
    }

    func encode(_ value: Bool) throws {
        writer.writeByte(value ? LilaCompactTag.trueValue : LilaCompactTag.falseValue)
    }

    func encode(_ value: String) throws {
        writer.writeByte(LilaCompactTag.string)
        writer.writeString(value)
    }

    func encode(_ value: Double) throws {
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(value)
    }

    func encode(_ value: Float) throws {
        writer.writeByte(LilaCompactTag.double)
        writer.writeDouble(Double(value))
    }

    func encode(_ value: Int) throws {
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int8) throws {
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int16) throws {
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int32) throws {
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(Int64(value))
    }

    func encode(_ value: Int64) throws {
        writer.writeByte(LilaCompactTag.signedInt)
        writer.writeVarInt(value)
    }

    func encode(_ value: UInt) throws {
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt8) throws {
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt16) throws {
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt32) throws {
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(UInt64(value))
    }

    func encode(_ value: UInt64) throws {
        writer.writeByte(LilaCompactTag.unsignedInt)
        writer.writeVarUInt(value)
    }

    func encode<T: Encodable>(_ value: T) throws {
        let encoder = LilaCompactEncoder(writer: writer, codingPath: codingPath)
        try value.encode(to: encoder)
    }
}

private struct LilaCompactIndexKey: CodingKey {
    let index: Int
    var intValue: Int? { index }
    var stringValue: String { "[\(index)]" }

    init(index: Int) {
        self.index = index
    }

    init?(stringValue: String) { return nil }
    init?(intValue: Int) {
        self.index = intValue
    }
}

// MARK: - Decoding value tree

private indirect enum LilaCompactValue {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([LilaCompactValue])
    case object([(String, LilaCompactValue)])
}

private struct LilaCompactReader {
    let bytes: [UInt8]
    var offset: Int

    private mutating func readByte() throws -> UInt8 {
        guard offset < bytes.count else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "unexpected end of compact cache payload")
            )
        }
        let byte = bytes[offset]
        offset += 1
        return byte
    }

    private mutating func readVarUInt() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = try readByte()
            let payload = UInt64(byte & 0x7F)
            guard shift < 64 else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: [], debugDescription: "varint overflow in compact cache payload")
                )
            }
            result |= payload << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    private mutating func readVarInt() throws -> Int64 {
        let encoded = try readVarUInt()
        let low = UInt64(encoded >> 1)
        let sign: UInt64 = (encoded & 1) == 0 ? 0 : ~0
        return Int64(bitPattern: low ^ sign)
    }

    private mutating func readStringBytes() throws -> String {
        let rawLength = try readVarUInt()
        guard rawLength <= UInt64(Int.max), Int(rawLength) <= bytes.count - offset else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "string length out of range in compact cache payload")
            )
        }
        let length = Int(rawLength)
        let slice = bytes[offset..<(offset + length)]
        offset += length
        guard let string = String(bytes: slice, encoding: .utf8) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "invalid UTF-8 in compact cache payload")
            )
        }
        return string
    }

    private mutating func readObjectKey() throws -> String? {
        let rawLength = try readVarUInt()
        guard rawLength > 0 else { return nil }
        let length = rawLength - 1
        guard length <= UInt64(Int.max), Int(length) <= bytes.count - offset else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "object key length out of range in compact cache payload")
            )
        }
        let keyLength = Int(length)
        let slice = bytes[offset..<(offset + keyLength)]
        offset += keyLength
        guard let key = String(bytes: slice, encoding: .utf8) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "invalid UTF-8 object key in compact cache payload")
            )
        }
        return key
    }

    mutating func readValue() throws -> LilaCompactValue {
        let tag = try readByte()
        switch tag {
        case LilaCompactTag.end:
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "unexpected container terminator in compact cache payload")
            )
        case LilaCompactTag.null:
            return .null
        case LilaCompactTag.falseValue:
            return .bool(false)
        case LilaCompactTag.trueValue:
            return .bool(true)
        case LilaCompactTag.signedInt:
            return .int(try readVarInt())
        case LilaCompactTag.unsignedInt:
            return .uint(try readVarUInt())
        case LilaCompactTag.double:
            guard bytes.count - offset >= 8 else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: [], debugDescription: "truncated double in compact cache payload")
                )
            }
            var bits: UInt64 = 0
            for i in 0..<8 {
                bits |= UInt64(bytes[offset + i]) << UInt64(i * 8)
            }
            offset += 8
            return .double(Double(bitPattern: bits))
        case LilaCompactTag.string:
            return .string(try readStringBytes())
        case LilaCompactTag.array:
            var elements: [LilaCompactValue] = []
            while true {
                guard offset < bytes.count else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "unterminated array in compact cache payload")
                    )
                }
                if bytes[offset] == LilaCompactTag.end {
                    offset += 1
                    break
                }
                elements.append(try readValue())
            }
            return .array(elements)
        case LilaCompactTag.object:
            var pairs: [(String, LilaCompactValue)] = []
            while true {
                guard offset < bytes.count else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "unterminated object in compact cache payload")
                    )
                }
                guard let key = try readObjectKey() else { break }
                pairs.append((key, try readValue()))
            }
            return .object(pairs)
        default:
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "unknown tag \(tag) in compact cache payload")
            )
        }
    }
}

// MARK: - Decoding containers

private final class LilaCompactDecoder: Decoder {
    let value: LilaCompactValue
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    init(value: LilaCompactValue, codingPath: [CodingKey] = []) {
        self.value = value
        self.codingPath = codingPath
    }

    private func mismatched(_ type: Any.Type) -> DecodingError {
        DecodingError.typeMismatch(
            type,
            .init(codingPath: codingPath, debugDescription: "unexpected compact cache value")
        )
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .object(let pairs) = value else { throw mismatched(type) }
        var map: [String: LilaCompactValue] = [:]
        map.reserveCapacity(pairs.count)
        for (key, value) in pairs {
            map[key] = value
        }
        return KeyedDecodingContainer(
            LilaCompactKeyedDecodingBox<Key>(map: map, codingPath: codingPath)
        )
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case .array(let elements) = value else { throw mismatched([LilaCompactValue].self) }
        return LilaCompactUnkeyedDecodingBox(elements: elements, codingPath: codingPath)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        LilaCompactSingleValueDecodingBox(value: value, codingPath: codingPath)
    }
}

private struct LilaCompactKeyedDecodingBox<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let map: [String: LilaCompactValue]
    let codingPath: [CodingKey]

    var allKeys: [Key] {
        map.keys.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        map[key.stringValue] != nil
    }

    private func value(for key: Key) throws -> LilaCompactValue {
        guard let found = map[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                .init(codingPath: codingPath, debugDescription: "missing key '\(key.stringValue)'")
            )
        }
        return found
    }

    private func childPath(_ key: Key) -> [CodingKey] {
        codingPath + [key]
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        if case .null = try value(for: key) { return true }
        return false
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        guard case .bool(let value) = try value(for: key) else {
            throw DecodingError.typeMismatch(type, .init(codingPath: childPath(key), debugDescription: "expected Bool"))
        }
        return value
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        guard case .string(let value) = try value(for: key) else {
            throw DecodingError.typeMismatch(type, .init(codingPath: childPath(key), debugDescription: "expected String"))
        }
        return value
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try decodeDouble(forKey: key, type: type)
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        Float(try decodeDouble(forKey: key, type: type))
    }

    private func decodeDouble<T>(forKey key: Key, type: T.Type) throws -> Double {
        guard case .double(let value) = try value(for: key) else {
            throw DecodingError.typeMismatch(type, .init(codingPath: childPath(key), debugDescription: "expected Float/Double"))
        }
        return value
    }

    private func decodeSigned<T: FixedWidthInteger & SignedInteger>(_ type: T.Type, forKey key: Key) throws -> T {
        let raw: Int64
        switch try value(for: key) {
        case .int(let value): raw = value
        case .uint(let value):
            guard let converted = Int64(exactly: value) else {
                throw DecodingError.dataCorrupted(.init(codingPath: childPath(key), debugDescription: "integer overflow"))
            }
            raw = converted
        default:
            throw DecodingError.typeMismatch(type, .init(codingPath: childPath(key), debugDescription: "expected integer"))
        }
        guard let result = T(exactly: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: childPath(key), debugDescription: "integer overflow"))
        }
        return result
    }

    private func decodeUnsigned<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type, forKey key: Key) throws -> T {
        let raw: UInt64
        switch try value(for: key) {
        case .uint(let value): raw = value
        case .int(let value):
            guard value >= 0, let converted = UInt64(exactly: value) else {
                throw DecodingError.dataCorrupted(.init(codingPath: childPath(key), debugDescription: "integer underflow"))
            }
            raw = converted
        default:
            throw DecodingError.typeMismatch(type, .init(codingPath: childPath(key), debugDescription: "expected unsigned integer"))
        }
        guard let result = T(exactly: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: childPath(key), debugDescription: "integer overflow"))
        }
        return result
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try decodeSigned(type, forKey: key)
    }

    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try decodeSigned(type, forKey: key)
    }

    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try decodeSigned(type, forKey: key)
    }

    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try decodeSigned(type, forKey: key)
    }

    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try decodeSigned(type, forKey: key)
    }

    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try decodeUnsigned(type, forKey: key)
    }

    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try decodeUnsigned(type, forKey: key)
    }

    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try decodeUnsigned(type, forKey: key)
    }

    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try decodeUnsigned(type, forKey: key)
    }

    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try decodeUnsigned(type, forKey: key)
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        try T(from: LilaCompactDecoder(value: value(for: key), codingPath: childPath(key)))
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        try LilaCompactDecoder(value: value(for: key), codingPath: childPath(key))
            .container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try LilaCompactDecoder(value: value(for: key), codingPath: childPath(key))
            .unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        LilaCompactDecoder(value: .null, codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        LilaCompactDecoder(value: try value(for: key), codingPath: childPath(key))
    }
}

private struct LilaCompactUnkeyedDecodingBox: UnkeyedDecodingContainer {
    let elements: [LilaCompactValue]
    let codingPath: [CodingKey]
    var currentIndex = 0

    var count: Int? { elements.count }
    var isAtEnd: Bool { currentIndex >= elements.count }

    private func current() throws -> LilaCompactValue {
        guard currentIndex < elements.count else {
            throw DecodingError.valueNotFound(
                LilaCompactValue.self,
                .init(codingPath: codingPath, debugDescription: "unkeyed container is at end")
            )
        }
        return elements[currentIndex]
    }

    private mutating func nextValue() throws -> (LilaCompactValue, [CodingKey]) {
        let value = try current()
        let path = codingPath + [LilaCompactIndexKey(index: currentIndex)]
        currentIndex += 1
        return (value, path)
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                LilaCompactValue.self,
                .init(codingPath: codingPath, debugDescription: "unkeyed container is at end")
            )
        }
        if case .null = elements[currentIndex] {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let (value, path) = try nextValue()
        guard case .bool(let result) = value else {
            throw DecodingError.typeMismatch(type, .init(codingPath: path, debugDescription: "expected Bool"))
        }
        return result
    }

    mutating func decode(_ type: String.Type) throws -> String {
        let (value, path) = try nextValue()
        guard case .string(let result) = value else {
            throw DecodingError.typeMismatch(type, .init(codingPath: path, debugDescription: "expected String"))
        }
        return result
    }

    mutating func decode(_ type: Double.Type) throws -> Double {
        let (value, path) = try nextValue()
        guard case .double(let result) = value else {
            throw DecodingError.typeMismatch(type, .init(codingPath: path, debugDescription: "expected Double"))
        }
        return result
    }

    mutating func decode(_ type: Float.Type) throws -> Float {
        Float(try decode(Double.self))
    }

    private mutating func decodeSigned<T: FixedWidthInteger & SignedInteger>(_ type: T.Type) throws -> T {
        let (value, path) = try nextValue()
        let raw: Int64
        switch value {
        case .int(let v): raw = v
        case .uint(let v):
            guard let converted = Int64(exactly: v) else {
                throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "integer overflow"))
            }
            raw = converted
        default:
            throw DecodingError.typeMismatch(type, .init(codingPath: path, debugDescription: "expected integer"))
        }
        guard let result = T(exactly: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "integer overflow"))
        }
        return result
    }

    private mutating func decodeUnsigned<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type) throws -> T {
        let (value, path) = try nextValue()
        let raw: UInt64
        switch value {
        case .uint(let v): raw = v
        case .int(let v):
            guard v >= 0, let converted = UInt64(exactly: v) else {
                throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "integer underflow"))
            }
            raw = converted
        default:
            throw DecodingError.typeMismatch(type, .init(codingPath: path, debugDescription: "expected unsigned integer"))
        }
        guard let result = T(exactly: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "integer overflow"))
        }
        return result
    }

    mutating func decode(_ type: Int.Type) throws -> Int {
        try decodeSigned(type)
    }

    mutating func decode(_ type: Int8.Type) throws -> Int8 {
        try decodeSigned(type)
    }

    mutating func decode(_ type: Int16.Type) throws -> Int16 {
        try decodeSigned(type)
    }

    mutating func decode(_ type: Int32.Type) throws -> Int32 {
        try decodeSigned(type)
    }

    mutating func decode(_ type: Int64.Type) throws -> Int64 {
        try decodeSigned(type)
    }

    mutating func decode(_ type: UInt.Type) throws -> UInt {
        try decodeUnsigned(type)
    }

    mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
        try decodeUnsigned(type)
    }

    mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
        try decodeUnsigned(type)
    }

    mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
        try decodeUnsigned(type)
    }

    mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
        try decodeUnsigned(type)
    }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let (value, path) = try nextValue()
        return try T(from: LilaCompactDecoder(value: value, codingPath: path))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let (value, path) = try nextValue()
        return try LilaCompactDecoder(value: value, codingPath: path).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        let (value, path) = try nextValue()
        return try LilaCompactDecoder(value: value, codingPath: path).unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder {
        let (value, path) = try nextValue()
        return LilaCompactDecoder(value: value, codingPath: path)
    }
}

private struct LilaCompactSingleValueDecodingBox: SingleValueDecodingContainer {
    let value: LilaCompactValue
    let codingPath: [CodingKey]

    private func mismatch<T>(_ type: T.Type) -> DecodingError {
        .typeMismatch(type, .init(codingPath: codingPath, debugDescription: "unexpected compact cache value"))
    }

    func decodeNil() -> Bool {
        if case .null = value { return true }
        return false
    }

    func decode(_ type: Bool.Type) throws -> Bool {
        guard case .bool(let result) = value else { throw mismatch(type) }
        return result
    }

    func decode(_ type: String.Type) throws -> String {
        guard case .string(let result) = value else { throw mismatch(type) }
        return result
    }

    func decode(_ type: Double.Type) throws -> Double {
        guard case .double(let result) = value else { throw mismatch(type) }
        return result
    }

    func decode(_ type: Float.Type) throws -> Float {
        Float(try decode(Double.self))
    }

    private func decodeSigned<T: FixedWidthInteger & SignedInteger>(_ type: T.Type) throws -> T {
        let raw: Int64
        switch value {
        case .int(let v): raw = v
        case .uint(let v):
            guard let converted = Int64(exactly: v) else { throw mismatch(type) }
            raw = converted
        default: throw mismatch(type)
        }
        guard let result = T(exactly: raw) else { throw mismatch(type) }
        return result
    }

    private func decodeUnsigned<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type) throws -> T {
        let raw: UInt64
        switch value {
        case .uint(let v): raw = v
        case .int(let v):
            guard v >= 0, let converted = UInt64(exactly: v) else { throw mismatch(type) }
            raw = converted
        default: throw mismatch(type)
        }
        guard let result = T(exactly: raw) else { throw mismatch(type) }
        return result
    }

    func decode(_ type: Int.Type) throws -> Int {
        try decodeSigned(type)
    }

    func decode(_ type: Int8.Type) throws -> Int8 {
        try decodeSigned(type)
    }

    func decode(_ type: Int16.Type) throws -> Int16 {
        try decodeSigned(type)
    }

    func decode(_ type: Int32.Type) throws -> Int32 {
        try decodeSigned(type)
    }

    func decode(_ type: Int64.Type) throws -> Int64 {
        try decodeSigned(type)
    }

    func decode(_ type: UInt.Type) throws -> UInt {
        try decodeUnsigned(type)
    }

    func decode(_ type: UInt8.Type) throws -> UInt8 {
        try decodeUnsigned(type)
    }

    func decode(_ type: UInt16.Type) throws -> UInt16 {
        try decodeUnsigned(type)
    }

    func decode(_ type: UInt32.Type) throws -> UInt32 {
        try decodeUnsigned(type)
    }

    func decode(_ type: UInt64.Type) throws -> UInt64 {
        try decodeUnsigned(type)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try T(from: LilaCompactDecoder(value: value, codingPath: codingPath))
    }
}
