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
    case cArtifact
    case stdlibHeader
    case stdlibDecl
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

/// Safe as `@unchecked Sendable`: all mutable bookkeeping is guarded by
/// `stateLock`; cache files are immutable once written and replaced atomically.
final class LilaDiskCacheStore: @unchecked Sendable {
    let rootDirectory: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private let stateLock = NSLock()
    private var writesSincePrune = 0
    private var pruneStride = 32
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
            var hasher = LilaSHA256Hasher()
            hasher.update(Data(payload))
            return hasher.finalize()
        }
        guard computed == storedChecksum else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }
        let entry: Entry
        do {
            entry = try LilaPerformanceProfiler.shared.measure(.cacheDiskDecode) {
                try PropertyListDecoder().decode(Entry.self, from: Data(payload))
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
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                return try encoder.encode(entry)
            }
        } catch {
            // Entries with non-serializable state (e.g. strictness errors) are
            // simply not persisted; compilation remains correct.
            return false
        }
        let checksum = LilaPerformanceProfiler.shared.measure(.cacheDiskChecksum) {
            var hasher = LilaSHA256Hasher()
            hasher.update(payload)
            return hasher.finalize()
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
            pruneStride = min(pruneStride * 2, 512)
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
