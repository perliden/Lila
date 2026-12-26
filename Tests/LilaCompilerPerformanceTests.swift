import XCTest
@testable import LilaCompiler

final class LilaCompilerPerformanceTests: LilaTestCase {
    func testDisabledCacheBypassesExistingMemoryEntries() {
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        cache.setDiskCacheDirectory(nil)
        cache.resetUserCaches()
        defer {
            cache.setDiskCacheDirectory(previousDisk)
            cache.setEnabled(previousEnabled)
            cache.resetUserCaches()
        }
        cache.setEnabled(true)
        let key = "perf-test-c-artifact"
        let artifact = "int main(void) { return 0; }\n"
        cache.storeCArtifact(key: key, artifact: artifact)
        XCTAssertEqual(cache.lookupCArtifact(key: key), artifact)

        cache.setEnabled(false)
        XCTAssertNil(cache.lookupCArtifact(key: key))
        let before = cache.snapshotStats()
        cache.storeCArtifact(key: key, artifact: "should-not-store")
        XCTAssertEqual(cache.snapshotStats(), before)

        cache.setEnabled(true)
        XCTAssertEqual(cache.lookupCArtifact(key: key), artifact)
    }

    func testDiskCacheClearRemovesStaleVersionDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lila-disk-clear-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let stale = root.appendingPathComponent("v1/stale.cache")
        try fm.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: stale)

        let store = LilaDiskCacheStore(rootDirectory: root, maxEntries: 64, maxBytes: 1024 * 1024)
        XCTAssertTrue(store.store(LilaCacheCArtifactDTO(source: "artifact"), tier: .cArtifact, key: "k"))
        let currentDir = root.appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)")
        XCTAssertTrue(fm.fileExists(atPath: currentDir.path))
        store.clear()
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "clear must remove obsolete version roots")
        XCTAssertFalse(fm.fileExists(atPath: currentDir.path))
    }

    func testLongLeftAssociativeExpressionParsesAndRecordsSpans() throws {
        let count = 300
        let source = "fn main() { let value: Int := " + (1...count).map(String.init).joined(separator: " + ") + " }"
        let parsed = try parseLilaWithSpans(source: source, fileName: "deep.lila")
        XCTAssertEqual(parsed.statements.count, 1)
        let nodes = parsed.spans.syntaxNodesByStatementSpan.values.flatMap { $0 }
        XCTAssertFalse(nodes.isEmpty)
        XCTAssertTrue(nodes.contains { $0.signature.hasPrefix("binary(") })
    }

    func testStdlibManifestMatchesParsedSnapshotIdentityWithoutEagerParse() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lila-stdlib-manifest-\(UUID().uuidString)")
        let moduleDir = root.appendingPathComponent("std/toy")
        try fm.createDirectory(at: moduleDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "module std.toy\npublic fn value() -> Int = 7\n".write(
            to: moduleDir.appendingPathComponent("toy.lila"),
            atomically: true,
            encoding: .utf8
        )
        let manifest = try LilaModuleLoader.cachedStdlibManifest(in: root, skippingPaths: [])
        let snapshot = try LilaModuleLoader.cachedStdlibSnapshot(in: root, skippingPaths: [])
        XCTAssertEqual(manifest.snapshotID, snapshot.snapshotID)
        XCTAssertEqual(manifest.records.map(\.path), snapshot.files.compactMap(\.filePath))
    }

    func testPerformanceProfilerRecordsOnlyEnabledPhases() {
        let profiler = LilaPerformanceProfiler.shared
        let previous = profiler.isEnabled
        defer {
            profiler.setEnabled(previous)
            profiler.reset()
        }
        profiler.setEnabled(false)
        profiler.reset()
        _ = profiler.measure(.parse) { 42 }
        XCTAssertTrue(profiler.snapshot().isEmpty)

        profiler.setEnabled(true)
        let value = profiler.measure(.parse) { 42 }
        XCTAssertEqual(value, 42)
        let entries = profiler.snapshot()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.phase, .parse)
        XCTAssertEqual(entries.first?.calls, 1)
    }

    func testCheckedProgramMemoryCacheHitsAndMatchesUncached() throws {
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        cache.setDiskCacheDirectory(nil)
        cache.resetUserCaches()
        defer {
            cache.setCheckedProgramCacheEnabled(true)
            cache.setDiskCacheDirectory(previousDisk)
            cache.setEnabled(previousEnabled)
            cache.resetUserCaches()
        }
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(true)
        let source = """
        fn add(a: Int, b: Int) -> Int = a + b
        fn main() {
            println(add(2, 3))
        }
        """
        let parsed = try parseLilaWithSpans(source: source, fileName: "main.lila")
        let file = LilaParsedFile(
            name: "main.lila",
            statements: parsed.statements,
            spans: parsed.spans,
            source: source,
            tokens: parsed.tokens
        )
        let first = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        let second = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        XCTAssertEqual(first.statements, second.statements)
        XCTAssertEqual(first.lowered, second.lowered)
        XCTAssertEqual(first.warnings, second.warnings)
        let stats = cache.snapshotStats()
        XCTAssertGreaterThan(stats.checkedProgramHits, 0)
        XCTAssertGreaterThan(stats.checkedProgramEntries, 0)
    }

    func testCheckedProgramCachePersistsToDiskAcrossMemoryReset() throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let root = fm.temporaryDirectory.appendingPathComponent("lila-checked-disk-\(UUID().uuidString)")
        cache.setDiskCacheDirectory(root)
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(true)
        cache.resetUserCaches()
        defer {
            cache.setCheckedProgramCacheEnabled(true)
            cache.setDiskCacheDirectory(previousDisk)
            cache.setEnabled(previousEnabled)
            cache.resetUserCaches()
            try? fm.removeItem(at: root)
        }
        let source = """
        struct Point {
            x: Int
            y: Int
        }
        fn main() {
            let p := Point(x: 1, y: 2)
            println(p.x + p.y)
        }
        """
        let parsed = try parseLilaWithSpans(source: source, fileName: "main.lila")
        let file = LilaParsedFile(
            name: "main.lila",
            statements: parsed.statements,
            spans: parsed.spans,
            source: source,
            tokens: parsed.tokens
        )
        let first = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        cache.resetUserCaches()
        let second = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        XCTAssertEqual(first.lowered, second.lowered)
        XCTAssertEqual(first.statements, second.statements)
        XCTAssertEqual(first.warnings, second.warnings)
        let stats = cache.snapshotStats()
        XCTAssertGreaterThan(stats.checkedProgramHits, 0)
        XCTAssertGreaterThan(stats.diskHits, 0)
    }

    func testParsedFileCachePersistsToDiskAcrossMemoryReset() throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let root = fm.temporaryDirectory.appendingPathComponent("lila-parse-disk-\(UUID().uuidString)")
        cache.setDiskCacheDirectory(root)
        cache.setEnabled(true)
        cache.resetUserCaches()
        defer {
            cache.setDiskCacheDirectory(previousDisk)
            cache.setEnabled(previousEnabled)
            cache.resetUserCaches()
            try? fm.removeItem(at: root)
        }
        let padding = String(repeating: "// padding for parsed-file disk cache\n", count: 80)
        let source = padding + "fn main() {\n    println(42)\n}\n"
        let first = try parseLilaWithSpans(source: source, fileName: "large_parse.lila")
        cache.resetUserCaches()
        let second = try parseLilaWithSpans(source: source, fileName: "large_parse.lila")
        XCTAssertEqual(first.statements, second.statements)
        XCTAssertEqual(first.spans, second.spans)
        XCTAssertEqual(first.tokens, second.tokens)
        let stats = cache.snapshotStats()
        XCTAssertGreaterThan(stats.parsedFileHits, 0)
        XCTAssertGreaterThan(stats.diskHits, 0)
    }

    func testCheckedProgramCacheSkipsHostSensitiveComptime() throws {
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        cache.setDiskCacheDirectory(nil)
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(true)
        cache.resetUserCaches()
        defer {
            cache.setCheckedProgramCacheEnabled(true)
            cache.setDiskCacheDirectory(previousDisk)
            cache.setEnabled(previousEnabled)
            cache.resetUserCaches()
        }
        let source = """
        comptime {
            Debug.println("host-sensitive")
        }
        fn main() {
            println("main")
        }
        """
        let parsed = try parseLilaWithSpans(source: source, fileName: "main.lila")
        let file = LilaParsedFile(
            name: "main.lila",
            statements: parsed.statements,
            spans: parsed.spans,
            source: source,
            tokens: parsed.tokens
        )
        _ = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        _ = try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        let stats = cache.snapshotStats()
        XCTAssertEqual(stats.checkedProgramHits, 0)
        XCTAssertEqual(stats.checkedProgramEntries, 0)
    }
}
