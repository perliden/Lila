// LilaDiskCache.swift
//
// Content-addressed, versioned, checksum-validated on-disk cache store for
// in-process cache entries. All reads are validated against the envelope's
// disk/schema/DTO versions, tier, full key, and payload checksum; any failure
// is treated as a cache miss (and the bad file is removed best-effort).
// Persisted payloads are always dedicated DTO records from LilaCacheDTOs.swift.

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
}

private struct LilaDiskCacheEnvelope: Codable {
    let diskFormatVersion: Int
    let schemaVersion: Int
    let dtoVersion: Int
    let tier: String
    let key: String
    let checksum: String
    let payload: Data
}

enum LilaDiskCacheLookupResult<Value> {
    case hit(Value)
    case miss
    case corrupt
}

/// Safe as `@unchecked Sendable`: all mutable pruning state is guarded by
/// `stateLock`; cache files are immutable once written and replaced atomically.
final class LilaDiskCacheStore: @unchecked Sendable {
    let rootDirectory: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private let stateLock = NSLock()
    private var writesSincePrune = 0
    private var pruneStride = 32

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
        guard FileManager.default.fileExists(atPath: url.path) else { return .miss }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .miss
        }
        guard let envelope = try? PropertyListDecoder().decode(LilaDiskCacheEnvelope.self, from: data),
              envelope.diskFormatVersion == LilaCacheConfig.diskFormatVersion,
              envelope.schemaVersion == LilaCacheConfig.schemaVersion,
              envelope.dtoVersion == LilaCacheDTOFormat.version,
              envelope.tier == tier.rawValue,
              envelope.key == key,
              envelope.checksum == LilaStableHash.sha256Hex(envelope.payload)
        else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }
        guard let entry = try? PropertyListDecoder().decode(Entry.self, from: envelope.payload) else {
            try? FileManager.default.removeItem(at: url)
            return .corrupt
        }
        // Best-effort LRU touch.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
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
            payload = try PropertyListEncoder().encode(entry)
        } catch {
            // Entries with non-serializable state (e.g. strictness errors) are
            // simply not persisted; compilation remains correct.
            return false
        }
        let envelope = LilaDiskCacheEnvelope(
            diskFormatVersion: LilaCacheConfig.diskFormatVersion,
            schemaVersion: LilaCacheConfig.schemaVersion,
            dtoVersion: LilaCacheDTOFormat.version,
            tier: tier.rawValue,
            key: key,
            checksum: LilaStableHash.sha256Hex(payload),
            payload: payload
        )
        let encoded: Data
        do {
            encoded = try PropertyListEncoder().encode(envelope)
        } catch {
            return false
        }
        let dir = tierDirectory(tier)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = fileURL(tier: tier, key: key)
            try encoded.write(to: url, options: .atomic)
        } catch {
            return false
        }
        maybePrune()
        return true
    }

    func clear() {
        try? FileManager.default.removeItem(at: versionRoot)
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
