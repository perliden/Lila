import XCTest
@testable import LilaCompiler

// @unchecked Sendable: `lock` guards all reads and appends to `text`.
private final class CacheTestOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ value: String) {
        lock.lock()
        text += value
        lock.unlock()
    }

    func read() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

final class LilaCompilationCacheTests: LilaTestCase {
    private func withCache<T>(
        enabled: Bool,
        clearStdlibResolution: Bool = false,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let cache = LilaCompilationCache.shared
        let previous = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let previousChecked = cache.isCheckedProgramCacheEnabled
        cache.setDiskCacheDirectory(nil)
        cache.setEnabled(enabled)
        // These tests exercise the lower-level declaration/specialization and
        // artifact cache tiers; whole-program checked snapshots are covered
        // separately in LilaCompilerPerformanceTests.
        cache.setCheckedProgramCacheEnabled(false)
        cache.resetUserCaches(clearStdlibResolution: clearStdlibResolution)
        defer {
            cache.setCheckedProgramCacheEnabled(previousChecked)
            cache.setEnabled(previous)
            cache.setDiskCacheDirectory(previousDisk)
            cache.resetUserCaches()
        }
        return try await body()
    }

    func testSHA256KnownVectors() {
        XCTAssertEqual(
            LilaStableHash.sha256Hex("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            LilaStableHash.sha256Hex(""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
    }

    func testRepeatedGenericProgramHitsCacheAndMatchesUncachedOutput() async throws {
        let source = """
        open std.collections { sort }
        open std.convert { intToString }
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            sort(values)
            let text := "cached" ++ " output"
            println(text ++ ":" ++ intToString(values.count()))
        }
        """
        let expected = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: source)
        }
        try await withCache(enabled: true) {
            let first = try await LilaRunner.runAndCaptureOutput(source: source)
            let second = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTAssertEqual(first, expected)
            XCTAssertEqual(second, expected)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.stdlibHeaderHits, 0)
            XCTAssertGreaterThan(stats.stdlibDeclHits, 0)
            XCTAssertGreaterThan(stats.typeSpecializationHits, 0)
            XCTAssertGreaterThan(stats.functionSpecializationHits, 0)
        }
    }

    func testWarmCacheIRBytecodeAndCEmitAreByteIdentical() async throws {
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [5, 2, 9]
            sort(values)
            println(values.count())
        }
        """
        let uncachedIR = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: source, includeBytecode: true)
        }
        let uncachedC = try await withCache(enabled: false) {
            try LilaCBackend.emitC(source: source)
        }
        try await withCache(enabled: true) {
            let coldIR = try LilaRunner.dumpIR(source: source, includeBytecode: true)
            let warmIR = try LilaRunner.dumpIR(source: source, includeBytecode: true)
            XCTAssertEqual(coldIR, warmIR)
            XCTAssertEqual(warmIR, uncachedIR)

            let coldC = try LilaCBackend.emitC(source: source)
            let warmC = try LilaCBackend.emitC(source: source)
            XCTAssertEqual(coldC, warmC)
            XCTAssertEqual(warmC, uncachedC)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irModuleHits, 0)
            XCTAssertGreaterThan(stats.stdlibResolutionHits, 0)
            XCTAssertGreaterThan(stats.cArtifactHits, 0)
        }
    }

    func testUserDefinedSpecializationsCacheWithStructuralFingerprints() async throws {
        let sourceA = """
        struct Box<T> {
            value: T
        }
        fn identity<T>(x: T) -> T = x
        fn main() {
            let boxed := Box<Int>(value: identity(7))
            println(boxed.value)
        }
        """
        let sourceB = """
        struct Box<T> {
            value: T
            tag: Int
        }
        fn identity<T>(x: T) -> T = x
        fn main() {
            let boxed := Box<Int>(value: identity(9), tag: 3)
            println(boxed.tag)
        }
        """
        try await withCache(enabled: true) {
            let first = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            XCTAssertEqual(first, "7\n")
            let second = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            XCTAssertEqual(second, "7\n")
            let afterRepeat = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(afterRepeat.typeSpecializationHits, 0)
            XCTAssertGreaterThan(afterRepeat.functionSpecializationHits, 0)

            // Same canonical names, changed structural definitions must miss the
            // old entries and compile correctly (no stale Box<Int>/identity<Int>).
            let changed = try await LilaRunner.runAndCaptureOutput(source: sourceB)
            XCTAssertEqual(changed, "3\n")
            let changedAgain = try await LilaRunner.runAndCaptureOutput(source: sourceB)
            XCTAssertEqual(changedAgain, "3\n")
        }
        let uncachedA = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: sourceA)
        }
        let uncachedB = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: sourceB)
        }
        XCTAssertEqual(uncachedA, "7\n")
        XCTAssertEqual(uncachedB, "3\n")
    }

    func testModuleResolutionSnapshotReusedAcrossDifferentPrograms() async throws {
        let sourceA = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            sort(values)
            println(values.get(0))
        }
        """
        let sourceB = """
        open std.collections { sort }
        fn main() {
            var names: Array<String> := ["b", "a"]
            sort(names)
            println(names.get(0))
        }
        """
        let uncachedA = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: sourceA)
        }
        let uncachedB = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: sourceB)
        }
        try await withCache(enabled: true, clearStdlibResolution: true) {
            let a1 = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            let b1 = try await LilaRunner.runAndCaptureOutput(source: sourceB)
            let a2 = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            XCTAssertEqual(a1, uncachedA)
            XCTAssertEqual(b1, uncachedB)
            XCTAssertEqual(a2, uncachedA)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.stdlibResolutionHits, 0)
            XCTAssertGreaterThan(stats.stdlibResolutionMisses, 0)
        }
    }

    func testBuildModeIsPartOfCacheKey() async throws {
        let source = """
        @sideEffects(Contained)
        fn announce(x: Int) -> Int {
            Debug.println(x)
            return x + 1
        }
        fn main() {
            println(announce(4))
        }
        """
        try await withCache(enabled: true) {
            let debugIR = try LilaRunner.dumpIR(source: source, buildMode: .debug)
            let releaseIR = try LilaRunner.dumpIR(source: source, buildMode: .release)
            XCTAssertNotEqual(debugIR, releaseIR)
            let debugIRAgain = try LilaRunner.dumpIR(source: source, buildMode: .debug)
            let releaseIRAgain = try LilaRunner.dumpIR(source: source, buildMode: .release)
            XCTAssertEqual(debugIRAgain, debugIR)
            XCTAssertEqual(releaseIRAgain, releaseIR)
        }
        try await withCache(enabled: false) {
            let debugOff = try LilaRunner.dumpIR(source: source, buildMode: .debug)
            let releaseOff = try LilaRunner.dumpIR(source: source, buildMode: .release)
            try await withCache(enabled: true) {
                let debugWarm = try LilaRunner.dumpIR(source: source, buildMode: .debug)
                let releaseWarm = try LilaRunner.dumpIR(source: source, buildMode: .release)
                XCTAssertEqual(debugWarm, debugOff)
                XCTAssertEqual(releaseWarm, releaseOff)
            }
        }
    }

    func testStdlibContentChangeMissesCacheAndRecompiles() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-cache-stdlib-\(UUID().uuidString)")
        let toyDir = tempRoot.appendingPathComponent("std/toy")
        try fm.createDirectory(at: toyDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        let toyURL = toyDir.appendingPathComponent("toy.lila")
        func writeToy(value: Int, mtimeOffset: TimeInterval) throws {
            let source = "module std.toy\npublic fn value() -> Int = \(value)\n"
            try source.write(to: toyURL, atomically: true, encoding: .utf8)
            try fm.setAttributes(
                [.modificationDate: Date().addingTimeInterval(mtimeOffset)],
                ofItemAtPath: toyURL.path
            )
        }
        let source = """
        open std.toy
        fn main() -> Int32 {
            if value() == 1 {
                return 0
            }
            return 1
        }
        """
        let files = [LilaSourceFile(name: "main.lila", source: source)]
        try await withCache(enabled: true) {
            try writeToy(value: 1, mtimeOffset: 0)
            let first = try await LilaRunner().run(files: files, stdlibPath: tempRoot.path)
            XCTAssertEqual(first, 0)
            try writeToy(value: 2, mtimeOffset: 2)
            let second = try await LilaRunner().run(files: files, stdlibPath: tempRoot.path)
            XCTAssertEqual(second, 1)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThanOrEqual(stats.stdlibHeaderMisses, 2)
        }
    }

    func testLRUEvictionKeepsCacheBoundedAndCompilationCorrect() async throws {
        let cache = LilaCompilationCache.shared
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [4, 1, 3]
            sort(values)
            println(values.get(0))
        }
        """
        let previous = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        cache.setDiskCacheDirectory(nil)
        cache.setEnabled(true)
        cache.resetUserCaches()
        cache.setMaxEntries(1)
        defer {
            cache.setMaxEntries(2048)
            cache.setEnabled(previous)
            cache.setDiskCacheDirectory(previousDisk)
            cache.resetUserCaches()
        }
        let first = try await LilaRunner.runAndCaptureOutput(source: source)
        let second = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(first, "4\n")
        XCTAssertEqual(second, "4\n")
        let stats = cache.snapshotStats()
        XCTAssertGreaterThan(stats.evictions, 0)
        XCTAssertLessThanOrEqual(stats.stdlibResolutionEntries, 1)
        XCTAssertLessThanOrEqual(stats.irChunkEntries, 1)
        XCTAssertLessThanOrEqual(stats.stdlibHeaderEntries, 1)
        XCTAssertLessThanOrEqual(stats.stdlibDeclEntries, 1)
        XCTAssertLessThanOrEqual(stats.typeSpecializationEntries, 1)
        XCTAssertLessThanOrEqual(stats.functionSpecializationEntries, 1)
        let formatted = cache.formatStats()
        XCTAssertTrue(formatted.contains("evictions="))
        XCTAssertTrue(formatted.contains("entries=(resolution:"))
    }

    func testDiskCachePersistsAcrossMemoryResetAndRecoversFromCorruption() async throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let previousChecked = cache.isCheckedProgramCacheEnabled
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-disk-cache-\(UUID().uuidString)")
        defer {
            cache.setCheckedProgramCacheEnabled(previousChecked)
            cache.resetUserCaches(clearStdlibHeader: true)
            cache.setEnabled(previousEnabled)
            cache.setDiskCacheDirectory(previousDisk)
            try? fm.removeItem(at: tempRoot)
        }
        cache.setDiskCacheDirectory(tempRoot)
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(false)
        cache.resetUserCaches(clearStdlibHeader: true)

        let source = """
        open std.collections { sort }
        open std.convert { intToString }
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            sort(values)
            println(intToString(values.count()))
        }
        """
        let first = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(first, "3\n")
        let headerDir = tempRoot.appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)/stdlibHeader")
        let headerFiles = (try? fm.contentsOfDirectory(at: headerDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertFalse(headerFiles.isEmpty, "expected persisted stdlib header disk entry")

        // Simulate a fresh process: clear memory (and stats), retain disk entries.
        cache.resetUserCaches(clearStdlibHeader: true)
        let second = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(second, first)
        let afterDiskHit = cache.snapshotStats()
        XCTAssertGreaterThan(afterDiskHit.diskHits, 0)
        XCTAssertGreaterThan(afterDiskHit.stdlibResolutionHits, 0)
        XCTAssertGreaterThan(afterDiskHit.stdlibHeaderHits, 0)
        XCTAssertGreaterThan(afterDiskHit.irModuleHits, 0)

        // Corrupt the header entry; decode/checksum validation must turn it into
        // a miss and rebuild it without changing compilation output.
        guard let headerFile = headerFiles.first else { return }
        try Data([0x00, 0xFF, 0x10, 0x20]).write(to: headerFile, options: .atomic)
        cache.resetUserCaches(clearStdlibHeader: true)
        let third = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(third, first)
        XCTAssertGreaterThan(cache.snapshotStats().diskCorrupt, 0)

        // The rebuild should have written a valid header entry again.
        cache.resetUserCaches(clearStdlibHeader: true)
        let fourth = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(fourth, first)
        XCTAssertGreaterThan(cache.snapshotStats().diskHits, 0)
    }

    func testDisabledCacheDoesNotWriteDiskEntries() async throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-disk-disabled-\(UUID().uuidString)")
        defer {
            cache.resetUserCaches()
            cache.setEnabled(previousEnabled)
            cache.setDiskCacheDirectory(previousDisk)
            try? fm.removeItem(at: tempRoot)
        }
        cache.setDiskCacheDirectory(tempRoot)
        cache.setEnabled(false)
        cache.resetUserCaches()
        let source = "fn main() { var a: Array<Int> := [1, 2]; println(a.count()) }"
        let first = try await LilaRunner.runAndCaptureOutput(source: source)
        let second = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(first, second)
        XCTAssertNil(try? fm.contentsOfDirectory(atPath: tempRoot.path).first)
        let stats = cache.snapshotStats()
        XCTAssertEqual(stats.diskHits, 0)
        XCTAssertEqual(stats.diskWriteFailures, 0)
    }

    func testDisableSwitchBypassesCache() async throws {
        let cache = LilaCompilationCache.shared
        let previous = cache.isEnabled
        cache.setEnabled(false)
        defer { cache.setEnabled(previous) }
        cache.resetUserCaches()
        let source = """
        fn main() {
            var a: Array<Int> := [1, 2]
            println(a.count())
        }
        """
        _ = try await LilaRunner.runAndCaptureOutput(source: source)
        _ = try await LilaRunner.runAndCaptureOutput(source: source)
        let stats = cache.snapshotStats()
        XCTAssertEqual(stats.stdlibHeaderHits, 0)
        XCTAssertEqual(stats.stdlibDeclHits, 0)
        XCTAssertEqual(stats.typeSpecializationHits, 0)
        XCTAssertEqual(stats.functionSpecializationHits, 0)
    }

    func testComptimeHostSensitiveEvaluationDisablesIRAndCArtifacts() async throws {
        let blockSource = """
        comptime {
            Debug.println("pass-block")
        }
        fn main() {
            println("main")
        }
        """
        let selectorSource = """
        comptime fn choose(tag: String, value: Bool) -> Bool {
            Debug.println("trace:" ++ tag)
            return value
        }
        fn main() {
            comptime if choose("if", true) {
                println("if")
            } else {
                println("else")
            }
        }
        """
        try await withCache(enabled: true) {
            let cache = LilaCompilationCache.shared
            let cases: [(source: String, expectedTrace: String)] = [
                (blockSource, "pass-block\n"),
                (selectorSource, "trace:if\n"),
            ]
            for testCase in cases {
                let parsed = try parseLilaWithSpans(source: testCase.source, fileName: "main.lila")
                let file = LilaParsedFile(
                    name: "main.lila",
                    statements: parsed.statements,
                    spans: parsed.spans,
                    source: testCase.source,
                    tokens: parsed.tokens
                )
                let boxA = CacheTestOutputBox()
                let hostA = LilaRuntimeHost(
                    output: { _ in },
                    errorOutput: { boxA.append("A:" + $0) },
                    programArgs: ["--host", "A"]
                )
                let checkedA = try LilaTypeChecker.checkAndLowerProgram(
                    files: [file],
                    requireEntryFile: true,
                    runtimeHost: hostA
                )
                XCTAssertNil(checkedA.lowered.cacheKey)
                let irA = try LilaIRLowerer.lowerProgram(checkedA.lowered)
                let cA = try LilaCBackend.emitC(from: irA, cacheKey: checkedA.lowered.cacheKey)

                let boxB = CacheTestOutputBox()
                let hostB = LilaRuntimeHost(
                    output: { _ in },
                    errorOutput: { boxB.append("B:" + $0) },
                    programArgs: ["--host", "B"]
                )
                let checkedB = try LilaTypeChecker.checkAndLowerProgram(
                    files: [file],
                    requireEntryFile: true,
                    runtimeHost: hostB
                )
                XCTAssertNil(checkedB.lowered.cacheKey)
                let irB = try LilaIRLowerer.lowerProgram(checkedB.lowered)
                let cB = try LilaCBackend.emitC(from: irB, cacheKey: checkedB.lowered.cacheKey)

                XCTAssertEqual(irA.dump(), irB.dump())
                XCTAssertEqual(cA, cB)
                XCTAssertEqual(boxA.read(), "A:" + testCase.expectedTrace)
                XCTAssertEqual(boxB.read(), "B:" + testCase.expectedTrace)
            }
            let stats = cache.snapshotStats()
            XCTAssertEqual(stats.irModuleEntries, 0)
            XCTAssertEqual(stats.irModuleHits, 0)
            XCTAssertEqual(stats.cArtifactEntries, 0)
            XCTAssertEqual(stats.cArtifactHits, 0)
        }
    }

    func testPureComptimeProgramStillHitsWholeModuleIRCache() async throws {
        let source = """
        comptime fn isEven(x: Int) -> Bool {
            return x mod 2 == 0
        }
        comptime {
            let total: Int := 40 + 2
            if total != 42 {
                compileError("bad folded constant")
            }
        }
        fn main() {
            comptime if isEven(4) {
                println("even")
            } else {
                println("odd")
            }
        }
        """
        try await withCache(enabled: true) {
            let first = try LilaRunner.dumpIR(source: source)
            let second = try LilaRunner.dumpIR(source: source)
            XCTAssertEqual(second, first)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irModuleHits, 0)
            XCTAssertGreaterThan(stats.irModuleEntries, 0)
        }
    }

    func testLoweredContentIdentityPreventsStaleIRForSharedCacheKey() async throws {
        func checkedProgram(_ source: String) throws -> LilaTypeChecker.CheckedProgram {
            let parsed = try parseLilaWithSpans(source: source, fileName: "main.lila")
            let file = LilaParsedFile(
                name: "main.lila",
                statements: parsed.statements,
                spans: parsed.spans,
                source: source,
                tokens: parsed.tokens
            )
            return try LilaTypeChecker.checkAndLowerProgram(files: [file], requireEntryFile: true)
        }
        let programA = try checkedProgram("fn main() { println(\"alpha\") }")
        let programB = try checkedProgram("fn main() { println(\"beta\") }")
        try await withCache(enabled: true) {
            var loweredA = programA.lowered
            var loweredB = programB.lowered
            // Simulate two host-dependent lowered results that share a stale source key.
            let staleKey = "shared-stale-source-key"
            loweredA.cacheKey = staleKey
            loweredA.cacheIdentity = nil
            loweredB.cacheKey = staleKey
            loweredB.cacheIdentity = nil

            let irA = try LilaIRLowerer.lowerProgram(loweredA)
            let irB = try LilaIRLowerer.lowerProgram(loweredB)
            XCTAssertNotEqual(irA.dump(), irB.dump())
            let irARepeat = try LilaIRLowerer.lowerProgram(loweredA)
            XCTAssertEqual(irARepeat.dump(), irA.dump())
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irModuleHits, 0)
            XCTAssertGreaterThanOrEqual(stats.irModuleMisses, 2)
        }
    }

    func testHostSensitiveIntrinsicClassification() {
        let sensitive: [IRIntrinsic] = [
            .debugPrintln,
            .ioWriteLine,
            .fsReadText,
            .envGet,
            .envArgs,
            .timeNowUnixNanos,
            .randUInt64,
            .spawnUnchecked,
            .channelBounded,
            .pipeSpawn,
        ]
        for op in sensitive {
            XCTAssertTrue(op.isHostSensitiveOrNondeterministic, "expected host-sensitive: \(op.rawValue)")
        }
        let deterministic: [IRIntrinsic] = [
            .strLen,
            .mathSqrt,
            .rngNext,
            .rngMix,
            .rngToUnitFloat,
            .bufAlloc,
            .formatValue,
            .builtinHash,
            .debugNoOp,
        ]
        for op in deterministic {
            XCTAssertFalse(op.isHostSensitiveOrNondeterministic, "expected deterministic: \(op.rawValue)")
        }
    }
}
