// ModuleLoader.swift
//
// Standard library discovery, caching, and source file loading errors
// (`LilaSourceLoadError`, `LilaModuleLoader`) for the Lila module system.

import Foundation

// MARK: - Standard Library & Source Discovery

public enum LilaSourceLoadError: Error, Equatable, Sendable, CustomStringConvertible {
    case pathNotFound(String)
    case unreadableFile(String)
    case noLilaFilesInDirectory(String)

    public var description: String {
        switch self {
        case .pathNotFound(let path):
            return "Error: Path not found '\(path)'"
        case .unreadableFile(let path):
            return "Error: Could not read file at '\(path)'"
        case .noLilaFilesInDirectory(let path):
            return "Error: No '.lila' source files found in directory '\(path)'"
        }
    }
}

public enum LilaModuleLoader {
    struct StdlibFileRecord: Sendable {
        let path: String
        let mtime: Date?
        let size: Int?
        let contentHash: UInt64
    }

    private struct StdlibDiskEntry {
        let path: String
        let mtime: Date?
        let size: Int?
    }

    private struct StdlibCacheEntry {
        let path: String
        let mtime: Date?
        let size: Int?
        let file: LilaParsedFile
        let contentHash: UInt64
    }

    private struct StdlibManifestCacheEntry {
        let records: [StdlibFileRecord]
    }

    // Thread-safe because every read and write of `entries` is performed while holding `lock`.
    private final class StdlibCacheBox: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: [StdlibCacheEntry]] = [:]
        var manifests: [String: StdlibManifestCacheEntry] = [:]
    }
    private static let stdlibCache = StdlibCacheBox()

    private final class StdlibLocationBox: @unchecked Sendable {
        let lock = NSLock()
        var resolved: [String: URL] = [:]
    }
    private static let stdlibLocationCache = StdlibLocationBox()

    /// Locates the `LilaStandardLibrary` directory.
    public static func locateStandardLibrary(explicitPath: String? = nil) -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let envPath = env["LILA_STDLIB_PATH"]
        let locationKey = [
            explicitPath ?? "",
            envPath ?? "",
            fm.currentDirectoryPath,
            CommandLine.arguments.first ?? "",
        ].joined(separator: "|")
        stdlibLocationCache.lock.lock()
        let cached = stdlibLocationCache.resolved[locationKey]
        stdlibLocationCache.lock.unlock()
        if let cached {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cached.path, isDirectory: &isDir) && isDir.boolValue {
                return cached
            }
        }

        func isValidStdlib(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        func cache(_ url: URL) -> URL {
            stdlibLocationCache.lock.lock()
            stdlibLocationCache.resolved[locationKey] = url
            stdlibLocationCache.lock.unlock()
            return url
        }

        if let explicitPath, !explicitPath.isEmpty {
            let url = URL(fileURLWithPath: explicitPath)
            if isValidStdlib(url) { return cache(url) }
        }

        if let envPath, !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if isValidStdlib(url) { return cache(url) }
        }

        func walkUp(from start: URL) -> URL? {
            var dir = start.standardizedFileURL
            while true {
                let candidate = dir.appendingPathComponent("LilaStandardLibrary")
                if isValidStdlib(candidate) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    return nil
                }
                dir = parent
            }
        }

        if let found = walkUp(from: URL(fileURLWithPath: fm.currentDirectoryPath)) {
            return cache(found)
        }

        // Source-tree fallback for `swift test` and developer runs from any working directory.
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        if let found = walkUp(from: sourceDir) {
            return cache(found)
        }

        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let exeDir = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            if let found = walkUp(from: exeDir) {
                return cache(found)
            }
        }

        return nil
    }

    /// Recursively discovers all `.lila` files in `directoryURL`, sorted deterministically by standardized path.
    public static func discoverLilaFiles(in directoryURL: URL) -> [URL] {
        let fm = FileManager.default
        let rootURL = directoryURL.standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [URL] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "lila" else { continue }
            do {
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                if values.isRegularFile == true {
                    found.append(fileURL.standardizedFileURL)
                }
            } catch {
                // Do not silently drop a discovered source file when metadata lookup fails;
                // keep it so the subsequent load reports the concrete read error.
                found.append(fileURL.standardizedFileURL)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Loads `.lila` source files from file and/or directory paths (scanning directories recursively).
    public static func loadSourceFiles(from paths: [String]) throws -> (files: [LilaSourceFile], sourceRoot: String?) {
        let fm = FileManager.default
        var files: [LilaSourceFile] = []
        var seenPaths: Set<String> = []
        var singleDirRoot: String? = nil

        func readAndAppendFile(url: URL, displayName: String, errorPath: String) throws {
            let stdPath = url.path
            guard seenPaths.insert(stdPath).inserted else { return }
            guard let data = try? Data(contentsOf: url),
                  let source = String(data: data, encoding: .utf8) else {
                throw LilaSourceLoadError.unreadableFile(errorPath)
            }
            files.append(LilaSourceFile(name: displayName, source: source, filePath: stdPath))
        }

        for (index, path) in paths.enumerated() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
                throw LilaSourceLoadError.pathNotFound(path)
            }
            let baseURL = URL(fileURLWithPath: path).standardizedFileURL
            if isDir.boolValue {
                if paths.count == 1 && index == 0 {
                    singleDirRoot = baseURL.path
                }
                let discovered = discoverLilaFiles(in: baseURL)
                if discovered.isEmpty {
                    throw LilaSourceLoadError.noLilaFilesInDirectory(path)
                }
                for url in discovered {
                    try readAndAppendFile(url: url, displayName: url.path, errorPath: url.path)
                }
            } else {
                try readAndAppendFile(url: baseURL, displayName: path, errorPath: path)
            }
        }

        return (files, singleDirRoot)
    }

    static func cachedStdlibFiles(
        in root: URL,
        skippingPaths: Set<String>
    ) throws -> [LilaParsedFile] {
        let manifest = try cachedStdlibManifest(in: root, skippingPaths: skippingPaths)
        return try cachedStdlibParsedFiles(in: root, records: manifest.records)
    }

    /// Returns the files plus a content-derived snapshot identity that changes
    /// whenever the set or contents of stdlib sources change.
    static func cachedStdlibSnapshot(
        in root: URL,
        skippingPaths: Set<String>
    ) throws -> (files: [LilaParsedFile], snapshotID: String) {
        let manifest = try cachedStdlibManifest(in: root, skippingPaths: skippingPaths)
        let files = try cachedStdlibParsedFiles(in: root, records: manifest.records)
        return (files, manifest.snapshotID)
    }

    /// Computes stdlib file records and their content-addressed snapshot ID
    /// without parsing. Parsing is deferred until a cache miss actually needs
    /// the stdlib AST.
    static func cachedStdlibManifest(
        in root: URL,
        skippingPaths: Set<String>
    ) throws -> (root: URL, snapshotID: String, records: [StdlibFileRecord]) {
        let stdRoot = root.standardizedFileURL
        let fm = FileManager.default

        var diskRecords: [StdlibDiskEntry] = []
        if let enumerator = fm.enumerator(
            at: stdRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "lila" else { continue }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
                if let isFile = values?.isRegularFile, !isFile { continue }
                let path = url.standardizedFileURL.path
                diskRecords.append(StdlibDiskEntry(
                    path: path,
                    mtime: values?.contentModificationDate,
                    size: values?.fileSize
                ))
            }
        }
        diskRecords.sort { $0.path < $1.path }

        stdlibCache.lock.lock()
        let cachedManifest = stdlibCache.manifests[stdRoot.path]
        stdlibCache.lock.unlock()

        let allRecords: [StdlibFileRecord]
        if let cachedManifest, manifestMatchesDisk(cachedManifest.records, diskRecords) {
            allRecords = cachedManifest.records
        } else {
            var freshRecords: [StdlibFileRecord] = []
            freshRecords.reserveCapacity(diskRecords.count)
            for rec in diskRecords {
                let url = URL(fileURLWithPath: rec.path)
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    throw LilaSourceLoadError.unreadableFile(rec.path)
                }
                let contentHash = LilaStableHash.fnv1a64(data)
                freshRecords.append(StdlibFileRecord(
                    path: rec.path,
                    mtime: rec.mtime,
                    size: rec.size,
                    contentHash: contentHash
                ))
            }
            stdlibCache.lock.lock()
            stdlibCache.manifests[stdRoot.path] = StdlibManifestCacheEntry(records: freshRecords)
            stdlibCache.lock.unlock()
            allRecords = freshRecords
        }

        let visibleRecords = allRecords.filter { !skippingPaths.contains($0.path) }
        return (stdRoot, stdlibSnapshotFingerprint(visibleRecords), visibleRecords)
    }

    static func cachedStdlibParsedFiles(
        in root: URL,
        records: [StdlibFileRecord]
    ) throws -> [LilaParsedFile] {
        let stdRoot = root.standardizedFileURL
        let diskRecords = records.map {
            StdlibDiskEntry(path: $0.path, mtime: $0.mtime, size: $0.size)
        }
        stdlibCache.lock.lock()
        let cached = stdlibCache.entries[stdRoot.path]
        stdlibCache.lock.unlock()
        if let cached, cacheMatchesDisk(cached, diskRecords) {
            return cached.map(\.file)
        }
        var freshEntries: [StdlibCacheEntry] = []
        freshEntries.reserveCapacity(records.count)
        for rec in records {
            let url = URL(fileURLWithPath: rec.path)
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw LilaSourceLoadError.unreadableFile(rec.path)
            }
            guard let source = String(data: data, encoding: .utf8) else {
                throw LilaSourceLoadError.unreadableFile(rec.path)
            }
            let (stmts, spans, tokens) = try parseLilaWithSpans(source: source, fileName: rec.path)
            let parsed = LilaParsedFile(
                name: url.path,
                statements: stmts,
                filePath: rec.path,
                spans: spans,
                source: source,
                tokens: tokens
            )
            freshEntries.append(StdlibCacheEntry(
                path: rec.path,
                mtime: rec.mtime,
                size: rec.size,
                file: parsed,
                contentHash: rec.contentHash
            ))
        }
        stdlibCache.lock.lock()
        stdlibCache.entries[stdRoot.path] = freshEntries
        stdlibCache.lock.unlock()
        return freshEntries.map(\.file)
    }

    private static func stdlibSnapshotFingerprint(_ entries: [StdlibFileRecord]) -> String {
        var hasher = LilaSHA256Hasher()
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            hasher.update(entry.path)
            hasher.update(":")
            hasher.update(LilaStableHash.hex(entry.contentHash))
            hasher.update("\n")
        }
        return hasher.finalizeHex()
    }

    private static func manifestMatchesDisk(
        _ cached: [StdlibFileRecord],
        _ diskRecords: [StdlibDiskEntry]
    ) -> Bool {
        guard cached.count == diskRecords.count else { return false }
        return zip(cached, diskRecords).allSatisfy { entry, rec in
            // A missing mtime is an always-stale sentinel and never proves freshness.
            guard let mtime = rec.mtime else { return false }
            return entry.path == rec.path && entry.mtime == mtime && entry.size == rec.size
        }
    }

    private static func cacheMatchesDisk(
        _ cached: [StdlibCacheEntry],
        _ diskRecords: [StdlibDiskEntry]
    ) -> Bool {
        guard cached.count == diskRecords.count else { return false }
        return zip(cached, diskRecords).allSatisfy { entry, rec in
            // A missing mtime is an always-stale sentinel and never proves freshness.
            guard let mtime = rec.mtime else { return false }
            return entry.path == rec.path && entry.mtime == mtime && entry.size == rec.size
        }
    }
}
