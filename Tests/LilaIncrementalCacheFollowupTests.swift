import XCTest
@testable import LilaCompiler

final class LilaIncrementalCacheFollowupTests: LilaTestCase {
    private func withCleanCache<T>(_ body: () async throws -> T) async rethrows -> T {
        let cache = LilaCompilationCache.shared
        let previous = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let previousChecked = cache.isCheckedProgramCacheEnabled
        cache.setDiskCacheDirectory(nil)
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(false)
        cache.resetUserCaches()
        defer {
            cache.setCheckedProgramCacheEnabled(previousChecked)
            cache.setEnabled(previous)
            cache.setDiskCacheDirectory(previousDisk)
            cache.resetUserCaches()
        }
        return try await body()
    }

    func testComptimePassMemoizationHitsAndMatchesUncachedOutput() async throws {
        let source = """
        comptime fn fact(n: Int) -> Int {
            if n <= 1 { return 1 }
            return n * fact(n - 1)
        }
        fn main() {
            let value := comptime fact(6)
            println(value)
        }
        """
        let uncached = try await LilaRunner.runAndCaptureOutput(source: source)
        try await withCleanCache {
            let first = try await LilaRunner.runAndCaptureOutput(source: source)
            let second = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTAssertEqual(first, uncached)
            XCTAssertEqual(second, uncached)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.comptimePassHits, 0, "expected comptime pass memo hit")
            XCTAssertGreaterThan(stats.comptimePassEntries, 0)
        }
    }

    func testComptimeSelectorMemoizationHitsAndMatchesUncachedOutput() async throws {
        let source = """
        let ENABLED: Bool := true
        fn choose() -> Int {
            comptime if ENABLED {
                return 7
            } else {
                return 9
            }
        }
        fn main() {
            println(choose())
        }
        """
        let uncached = try await LilaRunner.runAndCaptureOutput(source: source)
        try await withCleanCache {
            let first = try await LilaRunner.runAndCaptureOutput(source: source)
            let second = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTAssertEqual(first, uncached)
            XCTAssertEqual(second, uncached)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.comptimeSelectorHits, 0, "expected comptime selector memo hit")
            XCTAssertGreaterThan(stats.comptimeSelectorEntries, 0)
        }
    }

    func testBytecodeArtifactCacheHitsAndMatchesUncachedDisassembly() async throws {
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [4, 2, 3]
            sort(values)
            println(values.get(0))
        }
        """
        let uncachedIR = try {
            let cache = LilaCompilationCache.shared
            let previous = cache.isEnabled
            cache.setDiskCacheDirectory(nil)
            cache.setEnabled(false)
            defer { cache.setEnabled(previous) }
            return try LilaRunner.dumpIR(source: source, includeBytecode: true)
        }()
        try await withCleanCache {
            let cold = try LilaRunner.dumpIR(source: source, includeBytecode: true)
            let warm = try LilaRunner.dumpIR(source: source, includeBytecode: true)
            XCTAssertEqual(cold, warm)
            XCTAssertEqual(warm, uncachedIR)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.bytecodeHits, 0, "expected bytecode artifact hit")
            XCTAssertGreaterThan(stats.bytecodeEntries, 0)
        }
    }

    func testJournaledDeltasReplayAcrossWarmCompilesWithoutStateDrift() async throws {
        let sourceA = """
        open std.collections { sort }
        struct Box<T> {
            value: T
        }
        union Choice<T> = | Empty | Some(v: T)
        object Holder {
            public let id: Int
            public fn value() -> Int = self.id + 1
        }
        fn identity<T>(x: T) -> T = x
        fn main() {
            var values: Array<Int> := [5, 1, 4]
            sort(values)
            let boxed := Box<Int>(value: identity(values.get(0)))
            let picked: Choice<Int> := Some(v: boxed.value)
            match picked {
                Empty => { println(0) }
                Some(v) => { println(v + Holder(id: 10).value()) }
            }
        }
        """
        let uncachedA = try await LilaRunner.runAndCaptureOutput(source: sourceA)
        try await withCleanCache {
            let warmup = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            let cached = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            XCTAssertEqual(warmup, uncachedA)
            XCTAssertEqual(cached, uncachedA)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.typeSpecializationHits, 0)
            XCTAssertGreaterThan(stats.functionSpecializationHits, 0)
            XCTAssertGreaterThan(stats.stdlibDeclHits, 0)
        }
    }
    func testBytecodeArtifactPersistsToDiskAcrossMemoryReset() async throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-bytecode-disk-\(UUID().uuidString)")
        defer {
            cache.resetUserCaches()
            cache.setEnabled(previousEnabled)
            cache.setDiskCacheDirectory(previousDisk)
            try? fm.removeItem(at: tempRoot)
        }
        cache.setDiskCacheDirectory(tempRoot)
        cache.setEnabled(true)
        cache.resetUserCaches()
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [9, 3, 5]
            sort(values)
            println(values.get(0))
        }
        """
        let first = try LilaRunner.dumpIR(source: source, includeBytecode: true)
        cache.resetUserCaches()
        let second = try LilaRunner.dumpIR(source: source, includeBytecode: true)
        XCTAssertEqual(first, second)
        let stats = cache.snapshotStats()
        XCTAssertGreaterThan(stats.bytecodeHits, 0)
        XCTAssertGreaterThan(stats.diskHits, 0)
        let bytecodeDir = tempRoot.appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)/bytecodeModule")
        let files = (try? fm.contentsOfDirectory(at: bytecodeDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertFalse(files.isEmpty, "expected persisted bytecode cache entry")
    }
}
