// LilaDiskCache.swift
//
// Content-addressed, versioned, checksum-validated on-disk cache store for
// in-process cache entries. Files use a compact binary header followed by a
// single encoded payload; reads validate the header, tier, key, and payload
// checksum before decoding the payload once. Any failure is treated as a cache
// miss (and the bad file is removed best-effort).

import Foundation

enum LilaDiskCacheTier: String, CaseIterable, Sendable {
    case stdlibResolution
    case irModule
    case irChunk
    case cArtifact
    case stdlibHeader
    case stdlibDecl
    case userDecl
    case typeSpecialization
    case functionSpecialization
    case bytecodeModule
    case parsedFile
    case checkedProgram
}

enum LilaDiskCacheLookupResult<Value> {
    case hit(Value)
    case miss
    case corrupt
}

private enum LilaDiskCacheHeader {
    static let magic: [UInt8] = [0x4C, 0x49, 0x4C, 0x41, 0x43, 0x41, 0x43, 0x48] // "LILACACH"
    static let checksumLength = 32
    static let fixedLength = magic.count + 4 * 5 + 8 + checksumLength // 8+20+8+32 = 68

    static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    static func appendUInt64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 0, through: 56, by: 8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    static func readUInt32(_ bytes: UnsafeRawBufferPointer, _ offset: inout Int) -> UInt32? {
        guard offset <= bytes.count, bytes.count - offset >= 4 else { return nil }
        let base = offset
        offset += 4
        return UInt32(bytes[base])
            | (UInt32(bytes[base + 1]) << 8)
            | (UInt32(bytes[base + 2]) << 16)
            | (UInt32(bytes[base + 3]) << 24)
    }

    static func readUInt64(_ bytes: UnsafeRawBufferPointer, _ offset: inout Int) -> UInt64? {
        guard offset <= bytes.count, bytes.count - offset >= 8 else { return nil }
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << UInt64(i * 8)
        }
        offset += 8
        return value
    }
}


/// Fast non-cryptographic 256-bit integrity checksum for on-disk cache payloads.
/// Cache keys/content addressing still use SHA-256; this checksum only detects
/// truncated or corrupted cache files and is optimized for debug builds where
/// SHA-256 compression dominated cold cache writes.
enum LilaDiskCacheChecksum {
    static let length = 32

    @inline(__always)
    private static func rotl(_ value: UInt64, _ amount: UInt64) -> UInt64 {
        (value << amount) | (value >> (64 - amount))
    }

    private static func avalanche(_ value: UInt64, _ salt: UInt64) -> UInt64 {
        var h = value ^ salt
        h ^= h >> 33
        h = h &* 0xff51afd7ed558ccd
        h ^= h >> 33
        h = h &* 0xc4ceb9fe1a85ec53
        h ^= h >> 33
        return h
    }

    static func compute(_ data: Data) -> [UInt8] {
        data.withUnsafeBytes { compute($0) }
    }

    static func compute(_ bytes: UnsafeRawBufferPointer) -> [UInt8] {
        let count = bytes.count
        let p1: UInt64 = 0x9E3779B185EBCA87
        let p2: UInt64 = 0xC2B2AE3D27D4EB4F
        let p3: UInt64 = 0x165667B19E3779F9
        let p4: UInt64 = 0x85EBCA77C2B2AE63
        let p5: UInt64 = 0x27D4EB2F165667C5

        let lengthSalt = UInt64(count)
        var h0: UInt64 = 0x243F6A8885A308D3 ^ lengthSalt
        var h1: UInt64 = 0x13198A2E03707344 ^ lengthSalt
        var h2: UInt64 = 0xA4093822299F31D0 ^ lengthSalt
        var h3: UInt64 = 0x082EFA98EC4E6C89 ^ lengthSalt

        var offset = 0
        if count >= 32 {
            let limit = count - 32
            while offset <= limit {
                let v0 = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let v1 = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self))
                let v2 = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self))
                let v3 = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 24, as: UInt64.self))
                h0 = rotl(h0 &+ v0 &* p2, 31) &* p1
                h1 = rotl(h1 &+ v1 &* p3, 29) &* p2
                h2 = rotl(h2 &+ v2 &* p4, 27) &* p3
                h3 = rotl(h3 &+ v3 &* p5, 25) &* p4
                offset += 32
            }
        }
        while count - offset >= 8 {
            let v = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
            h0 = rotl(h0 ^ (v &* p1), 23) &* p5
            h1 = rotl(h1 ^ (v &* p2), 21) &* p1
            offset += 8
        }
        while offset < count {
            let byte = UInt64(bytes[offset])
            h2 = rotl(h2 ^ (byte &* p3), 19) &* p2
            h3 = rotl(h3 &+ (byte &* p4), 17) &* p3
            offset += 1
        }

        let w0 = avalanche(h0 ^ rotl(h1, 13), 0xA0761D6478BD642F)
        let w1 = avalanche(h1 ^ rotl(h2, 17), 0xE7037ED1A0B428DB)
        let w2 = avalanche(h2 ^ rotl(h3, 23), 0x8EBC6AF09C88C6E3)
        let w3 = avalanche(h3 ^ rotl(h0, 29), 0x589965CC75374CC3)
        var result = [UInt8](repeating: 0, count: length)
        let words = [w0, w1, w2, w3]
        for (index, word) in words.enumerated() {
            for byteIndex in 0..<8 {
                result[index * 8 + byteIndex] = UInt8((word >> UInt64(byteIndex * 8)) & 0xFF)
            }
        }
        return result
    }
}

/// Safe as `@unchecked Sendable`: all mutable bookkeeping is guarded by
/// `stateLock`; cache files are immutable once written and replaced atomically.
final class LilaDiskCacheStore: @unchecked Sendable {
    let rootDirectory: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private let stateLock = NSLock()
    private var writesSincePrune = 0
    private var pruneStride = 512
    private var createdTiers: Set<LilaDiskCacheTier> = []
    private var cleanedStaleVersions = false

    init(rootDirectory: URL, maxEntries: Int, maxBytes: Int) {
        self.rootDirectory = rootDirectory
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1024, maxBytes)
    }

    static func defaultRootDirectory() -> URL? {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["LILA_CACHE_DIR"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        let fm = FileManager.default
        #if os(Linux)
        if let xdg = env["XDG_CACHE_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("lila", isDirectory: true)
        }
        if let home = fm.homeDirectoryForCurrentUser.path.isEmpty ? nil : fm.homeDirectoryForCurrentUser {
            return home.appendingPathComponent(".cache/lila", isDirectory: true)
        }
        #elseif os(macOS)
        if let home = fm.homeDirectoryForCurrentUser.path.isEmpty ? nil : fm.homeDirectoryForCurrentUser {
            return home.appendingPathComponent("Library/Caches/Lila", isDirectory: true)
        }
        #elseif os(Windows)
        if let local = env["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local, isDirectory: true).appendingPathComponent("Lila/Cache", isDirectory: true)
        }
        #endif
        return nil
    }

    private var versionRoot: URL {
        rootDirectory.appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)", isDirectory: true)
    }

    private func tierDirectory(_ tier: LilaDiskCacheTier) -> URL {
        versionRoot.appendingPathComponent(tier.rawValue, isDirectory: true)
    }

    private func fileURL(tier: LilaDiskCacheTier, key: String) -> URL {
        let hash = LilaStableHash.sha256Hex(tier.rawValue + "|" + key)
        return tierDirectory(tier).appendingPathComponent("\(hash).cache")
    }

    func load<Entry: Decodable>(
        _ type: Entry.Type,
        tier: LilaDiskCacheTier,
        key: String
    ) -> LilaDiskCacheLookupResult<Entry> {
        let url = fileURL(tier: tier, key: key)
        let data: Data
        do {
            data = try LilaPerformanceProfiler.shared.measure(.cacheDiskRead) {
                try Data(contentsOf: url)
            }
        } catch {
            return .miss
        }
        guard data.count >= LilaDiskCacheHeader.fixedLength else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }

        var mismatch = false
        var payloadLength = 0
        var storedChecksum = [UInt8]()
        var tierMatches = false
        var keyMatches = false
        data.withUnsafeBytes { raw in
            var offset = 0
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<LilaDiskCacheHeader.magic.count {
                if bytes[i] != LilaDiskCacheHeader.magic[i] {
                    mismatch = true
                    return
                }
            }
            offset = LilaDiskCacheHeader.magic.count
            guard let diskVersion = LilaDiskCacheHeader.readUInt32(raw, &offset),
                  let schemaVersion = LilaDiskCacheHeader.readUInt32(raw, &offset),
                  let dtoVersion = LilaDiskCacheHeader.readUInt32(raw, &offset),
                  let tierLength = LilaDiskCacheHeader.readUInt32(raw, &offset),
                  let keyLength = LilaDiskCacheHeader.readUInt32(raw, &offset),
                  let length = LilaDiskCacheHeader.readUInt64(raw, &offset)
            else {
                mismatch = true
                return
            }
            guard diskVersion == UInt32(LilaCacheConfig.diskFormatVersion),
                  schemaVersion == UInt32(LilaCacheConfig.schemaVersion),
                  dtoVersion == UInt32(LilaCacheDTOFormat.version)
            else {
                mismatch = true
                return
            }
            let checksumStart = offset
            offset += LilaDiskCacheHeader.checksumLength
            guard offset <= bytes.count,
                  Int(tierLength) <= bytes.count - offset
            else {
                mismatch = true
                return
            }
            let tierBytes = UnsafeBufferPointer(start: bytes.baseAddress?.advanced(by: offset), count: Int(tierLength))
            tierMatches = String(decoding: tierBytes, as: UTF8.self) == tier.rawValue
            offset += Int(tierLength)
            guard Int(keyLength) <= bytes.count - offset else {
                mismatch = true
                return
            }
            let keyBytes = UnsafeBufferPointer(start: bytes.baseAddress?.advanced(by: offset), count: Int(keyLength))
            keyMatches = String(decoding: keyBytes, as: UTF8.self) == key
            offset += Int(keyLength)
            guard length <= UInt64(Int.max), Int(length) == bytes.count - offset else {
                mismatch = true
                return
            }
            payloadLength = Int(length)
            storedChecksum = Array(bytes[checksumStart..<(checksumStart + LilaDiskCacheHeader.checksumLength)])
        }
        let payloadOffset = data.count - payloadLength
        guard !mismatch, tierMatches, keyMatches, payloadLength >= 0, payloadOffset >= LilaDiskCacheHeader.fixedLength else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }

        let payload = data[payloadOffset..<data.count]
        let computed = LilaPerformanceProfiler.shared.measure(.cacheDiskChecksum) {
            data.withUnsafeBytes { raw in
                let slice = UnsafeRawBufferPointer(rebasing: raw[payloadOffset..<raw.count])
                return LilaDiskCacheChecksum.compute(slice)
            }
        }
        guard computed == storedChecksum else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }
        let entry: Entry
        do {
            entry = try LilaPerformanceProfiler.shared.measure(.cacheDiskDecode) {
                try LilaCompactBinaryCoder.decode(Entry.self, from: payload)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }
        return .hit(entry)
    }

    @discardableResult
    func store<Entry: Encodable>(
        _ entry: Entry,
        tier: LilaDiskCacheTier,
        key: String
    ) -> Bool {
        let payload: Data
        do {
            payload = try LilaPerformanceProfiler.shared.measure(.cacheDiskEncode) {
                try LilaCompactBinaryCoder.encode(entry)
            }
        } catch {
            // Entries with non-serializable state (e.g. strictness errors) are
            // simply not persisted; compilation remains correct.
            return false
        }
        let checksum = LilaPerformanceProfiler.shared.measure(.cacheDiskChecksum) {
            LilaDiskCacheChecksum.compute(payload)
        }
        let tierBytes = Array(tier.rawValue.utf8)
        let keyBytes = Array(key.utf8)
        var encoded = Data()
        encoded.reserveCapacity(
            LilaDiskCacheHeader.fixedLength + tierBytes.count + keyBytes.count + payload.count
        )
        encoded.append(contentsOf: LilaDiskCacheHeader.magic)
        LilaDiskCacheHeader.appendUInt32(UInt32(LilaCacheConfig.diskFormatVersion), to: &encoded)
        LilaDiskCacheHeader.appendUInt32(UInt32(LilaCacheConfig.schemaVersion), to: &encoded)
        LilaDiskCacheHeader.appendUInt32(UInt32(LilaCacheDTOFormat.version), to: &encoded)
        LilaDiskCacheHeader.appendUInt32(UInt32(tierBytes.count), to: &encoded)
        LilaDiskCacheHeader.appendUInt32(UInt32(keyBytes.count), to: &encoded)
        LilaDiskCacheHeader.appendUInt64(UInt64(payload.count), to: &encoded)
        encoded.append(contentsOf: checksum)
        encoded.append(contentsOf: tierBytes)
        encoded.append(contentsOf: keyBytes)
        encoded.append(payload)

        let dir = tierDirectory(tier)
        let url = fileURL(tier: tier, key: key)
        let didWrite = LilaPerformanceProfiler.shared.measure(.cacheDiskWrite) { () -> Bool in
            stateLock.lock()
            let shouldCleanStale = !cleanedStaleVersions
            if shouldCleanStale { cleanedStaleVersions = true }
            let needsDirectory = createdTiers.insert(tier).inserted
            stateLock.unlock()
            if shouldCleanStale {
                removeStaleVersionDirectories()
            }
            do {
                if needsDirectory {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                try encoded.write(to: url, options: .atomic)
                return true
            } catch {
                stateLock.lock()
                createdTiers.remove(tier)
                stateLock.unlock()
                return false
            }
        }
        guard didWrite else { return false }
        maybePrune()
        return true
    }

    func clear() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for item in items where item.lastPathComponent.hasPrefix("v") {
            try? fm.removeItem(at: item)
        }
    }

    private func removeStaleVersionDirectories() {
        let fm = FileManager.default
        let currentName = "v\(LilaCacheConfig.diskFormatVersion)"
        guard let items = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for item in items where item.lastPathComponent.hasPrefix("v") && item.lastPathComponent != currentName {
            try? fm.removeItem(at: item)
        }
    }

    func summary() -> (entries: Int, bytes: Int) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: versionRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var entries = 0
        var bytes = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            entries += 1
            bytes += values.fileSize ?? 0
        }
        return (entries, bytes)
    }

    private func maybePrune() {
        stateLock.lock()
        writesSincePrune += 1
        let shouldPrune = writesSincePrune >= pruneStride
        if shouldPrune {
            writesSincePrune = 0
            pruneStride = min(pruneStride * 2, 2048)
        }
        stateLock.unlock()
        guard shouldPrune else { return }
        prune()
    }

    /// Best-effort LRU prune across the whole versioned cache root.
    func prune() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: versionRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var files: [(url: URL, date: Date, size: Int)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            files.append((url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0))
        }
        files.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.url.path < rhs.url.path
        }
        var totalBytes = files.reduce(0) { $0 + $1.size }
        var remaining = files.count
        for file in files {
            if remaining <= maxEntries && totalBytes <= maxBytes { break }
            if (try? fm.removeItem(at: file.url)) != nil {
                remaining -= 1
                totalBytes -= file.size
            }
        }
    }
}
