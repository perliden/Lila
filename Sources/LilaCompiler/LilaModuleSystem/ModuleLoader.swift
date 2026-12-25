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
    private struct StdlibDiskEntry {
        let path: String
        let mtime: Date?
    }

    private struct StdlibCacheEntry {
        let path: String
        let mtime: Date?
        let file: LilaParsedFile
        let contentHash: UInt64
    }

    // Thread-safe because every read and write of `entries` is performed while holding `lock`.
    private final class StdlibCacheBox: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: [StdlibCacheEntry]] = [:]
    }
    private static let stdlibCache = StdlibCacheBox()

    /// Locates the `LilaStandardLibrary` directory.
    public static func locateStandardLibrary(explicitPath: String? = nil) -> URL? {
        let fm = FileManager.default

        func isValidStdlib(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        if let explicitPath, !explicitPath.isEmpty {
            let url = URL(fileURLWithPath: explicitPath)
            if isValidStdlib(url) { return url }
        }

        if let envPath = ProcessInfo.processInfo.environment["LILA_STDLIB_PATH"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if isValidStdlib(url) { return url }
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
            return found
        }

        // Source-tree fallback for `swift test` and developer runs from any working directory.
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        if let found = walkUp(from: sourceDir) {
            return found
        }

        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let exeDir = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            if let found = walkUp(from: exeDir) {
                return found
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
        try cachedStdlibSnapshot(in: root, skippingPaths: skippingPaths).files
    }

    /// Returns visible stdlib files plus a content-derived snapshot identity that
    /// changes whenever the set or contents of stdlib sources change.
    static func cachedStdlibSnapshot(
        in root: URL,
        skippingPaths: Set<String>
    ) throws -> (files: [LilaParsedFile], snapshotID: String) {
        let stdRoot = root.standardizedFileURL
        let urls = discoverLilaFiles(in: stdRoot)
        let fm = FileManager.default

        var diskRecords: [StdlibDiskEntry] = []
        diskRecords.reserveCapacity(urls.count)
        for url in urls {
            let path = url.standardizedFileURL.path
            let attrs = try? fm.attributesOfItem(atPath: path)
            let mtime = attrs?[.modificationDate] as? Date
            diskRecords.append(StdlibDiskEntry(path: path, mtime: mtime))
        }

        stdlibCache.lock.lock()
        let cached = stdlibCache.entries[stdRoot.path]
        stdlibCache.lock.unlock()

        let entries: [StdlibCacheEntry]
        if let cached, cacheMatchesDisk(cached, diskRecords) {
            entries = cached
        } else {
            var freshEntries: [StdlibCacheEntry] = []
            freshEntries.reserveCapacity(diskRecords.count)
            for rec in diskRecords {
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
                let parsed = LilaParsedFile(name: url.path, statements: stmts, filePath: rec.path, spans: spans, source: source, tokens: tokens)
                let contentHash = LilaStableHash.fnv1a64(data)
                freshEntries.append(StdlibCacheEntry(path: rec.path, mtime: rec.mtime, file: parsed, contentHash: contentHash))
            }
            stdlibCache.lock.lock()
            stdlibCache.entries[stdRoot.path] = freshEntries
            stdlibCache.lock.unlock()
            entries = freshEntries
        }

        let visibleEntries = entries.filter { !skippingPaths.contains($0.path) }
        return (visibleFiles(from: entries, skippingPaths: skippingPaths), stdlibSnapshotFingerprint(visibleEntries))
    }

    private static func stdlibSnapshotFingerprint(_ entries: [StdlibCacheEntry]) -> String {
        var hasherInput = ""
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            hasherInput += "\(entry.path):\(LilaStableHash.hex(entry.contentHash))\n"
        }
        return LilaStableHash.hex(LilaStableHash.fnv1a64(hasherInput))
    }

    private static func cacheMatchesDisk(
        _ cached: [StdlibCacheEntry],
        _ diskRecords: [StdlibDiskEntry]
    ) -> Bool {
        guard cached.count == diskRecords.count else { return false }
        return zip(cached, diskRecords).allSatisfy { entry, rec in
            // A missing mtime is an always-stale sentinel and never proves freshness.
            guard let mtime = rec.mtime else { return false }
            return entry.path == rec.path && entry.mtime == mtime
        }
    }

    private static func visibleFiles(
        from entries: [StdlibCacheEntry],
        skippingPaths: Set<String>
    ) -> [LilaParsedFile] {
        entries.compactMap { entry in
            skippingPaths.contains(entry.path) ? nil : entry.file
        }
    }
}

