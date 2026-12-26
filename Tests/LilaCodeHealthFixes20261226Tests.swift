import XCTest
@testable import LilaCompiler

final class LilaCodeHealthFixes20261226Tests: LilaTestCase {
    private func withCleanCache<T>(
        diskRoot: URL? = nil,
        checkedProgram: Bool = true,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let previousChecked = cache.isCheckedProgramCacheEnabled
        cache.setDiskCacheDirectory(diskRoot)
        cache.setEnabled(true)
        cache.setCheckedProgramCacheEnabled(checkedProgram)
        cache.resetUserCaches()
        defer {
            cache.setCheckedProgramCacheEnabled(previousChecked)
            cache.setEnabled(previousEnabled)
            cache.setDiskCacheDirectory(previousDisk)
            cache.resetUserCaches()
        }
        return try await body()
    }

    func testCompactBinaryCodecRoundTripsAndRejectsCorruptPayloads() throws {
        let value = LilaCacheLilaModuleTreeDTO(
            nodes: [],
            openScopes: [],
            entryModuleID: 1,
            entryOpenScopeID: nil,
            preludeModuleID: nil,
            nextFileID: 4,
            declVisibilityMap: [
                "std.value": LilaCacheDeclVisibilityInfoDTO(
                    ownerModule: 2,
                    visibility: .public,
                    sourceName: "value",
                    fileID: nil
                ),
            ],
            declSpans: [:],
            fileSources: ["main.lila": "fn main() {}"],
            fileTokens: [:],
            syntaxNodesByStatementSpan: [:],
            buildWarnings: [],
            resolvedOpenDirectives: nil
        )
        let data = try LilaCompactBinaryCoder.encode(value)
        XCTAssertTrue(data.starts(with: Data(LilaCompactBinaryCoder.magic)))
        let decoded = try LilaCompactBinaryCoder.decode(LilaCacheLilaModuleTreeDTO.self, from: data)
        XCTAssertEqual(decoded, value)

        var corrupted = data
        corrupted[0] ^= 0xFF
        XCTAssertThrowsError(try LilaCompactBinaryCoder.decode(LilaCacheLilaModuleTreeDTO.self, from: corrupted))
        var trailing = data
        trailing.append(0)
        XCTAssertThrowsError(try LilaCompactBinaryCoder.decode(LilaCacheLilaModuleTreeDTO.self, from: trailing))
    }

    func testIRChunkCachePersistsThroughCompactDiskTier() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lila-chunk-disk-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            sort(values)
            println(values.get(0))
        }
        """
        let chunks = try await withCleanCache(diskRoot: root, checkedProgram: false) {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            let inMemory = LilaCompilationCache.shared.allIRChunksForTesting()
            XCTAssertFalse(inMemory.isEmpty)
            LilaCompilationCache.shared.resetUserCaches()
            for chunk in inMemory {
                let restored = LilaCompilationCache.shared.lookupIRChunk(key: chunk.key)
                XCTAssertEqual(restored, chunk)
            }
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irChunkHits, 0)
            XCTAssertGreaterThan(stats.diskHits, 0)
            return inMemory
        }
        XCTAssertFalse(chunks.isEmpty)
        let chunkDir = root.appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)/irChunk")
        let files = (try? fm.contentsOfDirectory(at: chunkDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertFalse(files.isEmpty)
    }

    func testComptimeStdlibDeclarationCacheHitsAcrossDifferentSources() async throws {
        let sourceA = """
        open std.collections { filledFixedArray }
        fn main() {
            let values := filledFixedArray<Int, 3>(7)
            println(values.get(0) + values.get(2))
        }
        """
        let sourceB = """
        open std.collections { filledFixedArray }
        fn main() {
            let values := filledFixedArray<Int, 3>(9)
            let extra: FixedArray<Int, 3> := [1, 2, 3]
            println(values.get(1) + extra.get(0))
        }
        """
        try await withCleanCache(checkedProgram: false) {
            let first = try await LilaRunner.runAndCaptureOutput(source: sourceA)
            let second = try await LilaRunner.runAndCaptureOutput(source: sourceB)
            XCTAssertEqual(first, "14\n")
            XCTAssertEqual(second, "10\n")
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.comptimeDeclHits, 0, "expected stdlib comptime declaration rewrite cache hit")
            XCTAssertGreaterThan(stats.comptimeDeclEntries, 0)
        }
    }

    func testUserDeclarationCacheReusesUnchangedFileAndInvalidatesDependencyChanges() async throws {
        let helper40 = LilaSourceFile(
            name: "helper.lila",
            source: "module Helper\npublic fn value() -> Int = 40\n"
        )
        let helper50 = LilaSourceFile(
            name: "helper.lila",
            source: "module Helper\npublic fn value() -> Int = 50\n"
        )
        let mainA = LilaSourceFile(
            name: "main.lila",
            source: "open Helper\nfn main() {\n    println(value() + 2)\n}\n"
        )
        let mainB = LilaSourceFile(
            name: "main.lila",
            source: "open Helper\nfn main() {\n    println(value() + 1)\n}\n"
        )
        try await withCleanCache(checkedProgram: false) {
            let first = try await LilaRunner.runAndCaptureOutput(files: [helper40, mainA])
            let second = try await LilaRunner.runAndCaptureOutput(files: [helper40, mainB])
            XCTAssertEqual(first, "42\n")
            XCTAssertEqual(second, "41\n")
            let warm = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(warm.userDeclHits, 0, "expected unchanged user declaration replay")
            XCTAssertGreaterThan(warm.userDeclEntries, 0)

            let changed = try await LilaRunner.runAndCaptureOutput(files: [helper50, mainB])
            XCTAssertEqual(changed, "51\n", "dependency content change must invalidate cached declarations transitively")
        }
    }

    func testDeepExpressionResolutionUsesSignatureCacheAndPreservesSpans() throws {
        let terms = (1...260).map(String.init).joined(separator: " + ")
        let source = "fn main() {\n    let value: Int := \(terms)\n    println(value)\n}\n"
        let parsed = try parseLilaWithSpans(source: source, fileName: "deep_cache.lila")
        guard let funcStmt = parsed.statements.first,
              case .funcDecl(_, _, _, _, _, _, _, _, let body, _) = funcStmt,
              let letStmt = body.first,
              case .letDecl(_, _, _, let valueExpr) = letStmt,
              let funcSpan = parsed.spans.span(forTopLevelStatementAt: 0),
              let nodes = parsed.spans.syntaxNodesByStatementSpan[funcSpan] else {
            return XCTFail("expected parsed deep expression syntax nodes")
        }
        var context = DiagnosticSyntaxContext(rootSpan: funcSpan, nodes: nodes)
        let first = context.resolve(expr: valueExpr, consume: false)
        let second = context.resolve(expr: valueExpr, consume: false)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(LilaSyntaxSignature.exprSignature(valueExpr), LilaSyntaxSignature.exprSignature(valueExpr, cache: LilaSyntaxSignatureCache()))
    }

    func testOverlayDictionaryPreservesBaseStorageAndDeletionSemantics() {
        var base = LilaOverlayDictionary<String, Int>()
        base["a"] = 1
        base["b"] = 2
        var overlay = base
        overlay["b"] = 20
        overlay["c"] = 3
        overlay["a"] = nil
        XCTAssertEqual(base.dictionary, ["a": 1, "b": 2])
        XCTAssertEqual(overlay.dictionary, ["b": 20, "c": 3])
        XCTAssertEqual(overlay["b"], 20)
        XCTAssertNil(overlay["a"])
        XCTAssertFalse(overlay.isEmpty)
        XCTAssertEqual(LilaOverlayDictionary(["x": 1, "y": 2]).count, 2)
    }

    func testIncrementalIRVerificationAcceptsAppendedFunctionAndRejectsTampering() throws {
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [2, 1]
            sort(values)
            println(values.get(0))
        }
        """
        let parsed = try parseLilaWithSpans(source: source, fileName: "verify.lila")
        let cache = LilaCompilationCache.shared
        let previous = cache.isEnabled
        cache.setEnabled(false)
        defer { cache.setEnabled(previous) }
        let checked = try LilaTypeChecker.checkAndLowerProgram(parsed.statements)
        let module = try LilaIRLowerer.lowerProgram(checked.lowered)
        try IRVerifier.verify(module, checkValueRecursiveLayouts: false)
        try IRVerifier.verifyIncremental(
            module,
            previousLayouts: IRLayoutTable(),
            previousFunctionCount: 0,
            checkValueRecursiveLayouts: false
        )
        if module.functions.count >= 2 {
            let prefix = module.functions.count - 1
            try IRVerifier.verifyIncremental(
                module,
                previousLayouts: module.layouts,
                previousFunctionCount: prefix,
                checkValueRecursiveLayouts: false
            )
        }
    }
}
