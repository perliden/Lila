import XCTest
@testable import LilaCompiler

final class LilaModuleOverlayTests: LilaTestCase {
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

    private func compileError(
        files: [LilaSourceFile],
        cacheEnabled: Bool
    ) async -> LilaCompileError? {
        do {
            return try await withCache(enabled: cacheEnabled) {
                do {
                    _ = try await LilaRunner.runAndCaptureOutput(files: files)
                    return nil
                } catch let error as LilaCompileError {
                    return error
                }
            }
        } catch {
            XCTFail("expected LilaCompileError, got \(error)")
            return nil
        }
    }

    func testOverlayPublicOpenOfStdlibDeclarationsAndReexportsMatchesLegacy() async throws {
        let facade = LilaSourceFile(name: "facade.lila", source: """
        module Facade
        public open std.collections { sort }
        public open std.prelude { Array, println }
        public open std.convert as Conv
        """)
        let wrapper = LilaSourceFile(name: "wrapper.lila", source: """
        module Wrapper
        public open Facade
        """)
        let mainA = LilaSourceFile(name: "main.lila", source: """
        open Wrapper
        fn main() {
            let values: Array<Int> := [3, 1, 2]
            let ordered := sort(values)
            println(ordered.get(0))
            println(Conv.intToString(ordered.get(2)))
        }
        """)
        let mainB = LilaSourceFile(name: "main.lila", source: """
        open Wrapper
        fn main() {
            let values: Array<Int> := [10, 5]
            let ordered := sort(values)
            println(ordered.get(0))
        }
        """)

        let legacyA = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(files: [facade, wrapper, mainA])
        }
        let legacyB = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(files: [facade, wrapper, mainB])
        }
        XCTAssertEqual(legacyA, "1\n3\n")
        XCTAssertEqual(legacyB, "5\n")

        let overlayOutputs = try await withCache(enabled: true, clearStdlibResolution: true) {
            let firstA = try await LilaRunner.runAndCaptureOutput(files: [facade, wrapper, mainA])
            let firstB = try await LilaRunner.runAndCaptureOutput(files: [facade, wrapper, mainB])
            let secondA = try await LilaRunner.runAndCaptureOutput(files: [facade, wrapper, mainA])
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.stdlibResolutionMisses, 0)
            XCTAssertGreaterThan(stats.stdlibResolutionHits, 0)
            return (firstA, firstB, secondA)
        }
        XCTAssertEqual(overlayOutputs.0, legacyA)
        XCTAssertEqual(overlayOutputs.1, legacyB)
        XCTAssertEqual(overlayOutputs.2, legacyA)
    }

    func testOverlayPublicOpenDiagnosticsAndCyclesMatchLegacy() async throws {
        let invalidFiles = [
            LilaSourceFile(
                name: "facade.lila",
                source: "module Facade\npublic open std.prelude { missingItem }"
            ),
            LilaSourceFile(name: "main.lila", source: "fn main() {}"),
        ]
        let legacyInvalid = await compileError(files: invalidFiles, cacheEnabled: false)
        let overlayInvalid = await compileError(files: invalidFiles, cacheEnabled: true)
        XCTAssertEqual(overlayInvalid, legacyInvalid)
        guard let invalidKind = overlayInvalid?.kind else {
            XCTFail("expected invalidOpenItem diagnostic")
            return
        }
        guard case .invalidOpenItem(module: "std.prelude", item: "missingItem") = invalidKind else {
            XCTFail("expected invalidOpenItem for std.prelude, got \(invalidKind)")
            return
        }

        let cycleFiles = [
            LilaSourceFile(name: "a.lila", source: "module a\npublic open b"),
            LilaSourceFile(name: "b.lila", source: "module b\npublic open a"),
            LilaSourceFile(name: "facade.lila", source: "module Facade\npublic open std.prelude"),
            LilaSourceFile(name: "main.lila", source: "fn main() {}"),
        ]
        let legacyCycle = await compileError(files: cycleFiles, cacheEnabled: false)
        let overlayCycle = await compileError(files: cycleFiles, cacheEnabled: true)
        XCTAssertEqual(overlayCycle, legacyCycle)
        guard let cycleKind = overlayCycle?.kind else {
            XCTFail("expected circularReexport diagnostic")
            return
        }
        guard case .circularReexport(let cycle) = cycleKind else {
            XCTFail("expected circularReexport, got \(cycleKind)")
            return
        }
        XCTAssertEqual(cycle, ["a", "b", "a"])
    }

    func testOverlayReusesFrozenStdlibOpenBindingsAndReexports() async throws {
        let userSource = """
        open std.collections { sort }
        fn main() {}
        """
        let (statements, spans, tokens) = try parseLilaWithSpans(source: userSource, fileName: "main.lila")
        let parsedUser = LilaParsedFile(
            name: "main.lila",
            statements: statements,
            spans: spans,
            source: userSource,
            tokens: tokens
        )

        try await withCache(enabled: true) {
            let root = try XCTUnwrap(LilaModuleLoader.locateStandardLibrary())
            let rootPath = root.standardizedFileURL.path
            let std = try LilaModuleLoader.cachedStdlibSnapshot(in: root, skippingPaths: [])
            let snapshot = try XCTUnwrap(LilaModuleSystem.loadStdlibResolutionSnapshot(
                snapshotID: std.snapshotID,
                stdlibFiles: std.files,
                stdlibRootPath: rootPath,
                userFiles: []
            ))
            let frozenDirectives = try XCTUnwrap(snapshot.stdlibTree.resolvedOpenDirectives)
            XCTAssertFalse(frozenDirectives.isEmpty)

            let stdlibNodeCount = snapshot.stdlibTree.nodes.count
            let stdlibOpenScopeCount = snapshot.stdlibTree.openScopes.count
            let preludeID = try XCTUnwrap(snapshot.stdlibTree.preludeModuleID)
            let preludeScopeID = try XCTUnwrap(
                snapshot.stdlibTree.openScopes.first(where: { $0.moduleID == preludeID })?.id
            )
            let stdNodeID = try XCTUnwrap(
                snapshot.stdlibTree.nodes[snapshot.stdlibTree.rootID].childModules["std"]
            )

            // Sentinel entries can only survive if overlay resolution leaves the
            // frozen stdlib scopes and node reexport tables untouched.
            var baseTree = snapshot.stdlibTree
            let sentinelDecl = ModuleDeclEntry(
                name: "__overlay_sentinel",
                canonicalName: "\(baseTree.nodes[preludeID].canonicalPrefix).__overlay_sentinel",
                kind: .funcDecl,
                visibility: .public,
                ownerModule: preludeID,
                fileID: nil,
                unionVariantNames: [],
                hasDocComment: false
            )
            baseTree.nodes[preludeID].reexportedDecls["__overlay_sentinel"] = sentinelDecl
            baseTree.openScopes[preludeScopeID].bindings.moduleAliases["__overlay_sentinel_alias"] = [stdNodeID]

            for _ in 0..<2 {
                let overlaid = try LilaModuleSystem.buildModuleTreeOverlay(
                    baseTree: baseTree,
                    userFiles: [parsedUser],
                    requireEntryFile: true,
                    stdlibRootPath: rootPath
                )
                let tree = try XCTUnwrap(overlaid)
                XCTAssertEqual(tree.openScopes[preludeScopeID].bindings, baseTree.openScopes[preludeScopeID].bindings)
                XCTAssertEqual(tree.nodes[preludeID].reexportedDecls, baseTree.nodes[preludeID].reexportedDecls)
                for idx in 0..<stdlibOpenScopeCount {
                    XCTAssertEqual(tree.openScopes[idx].bindings, baseTree.openScopes[idx].bindings)
                }
                for idx in 0..<stdlibNodeCount {
                    XCTAssertEqual(tree.nodes[idx].reexportedDecls, baseTree.nodes[idx].reexportedDecls)
                    XCTAssertEqual(tree.nodes[idx].reexportedModules, baseTree.nodes[idx].reexportedModules)
                }
                XCTAssertEqual(tree.resolvedOpenDirectives?.count, frozenDirectives.count + 1)
                XCTAssertEqual(Array((tree.resolvedOpenDirectives ?? []).prefix(frozenDirectives.count)), frozenDirectives)
                XCTAssertEqual(tree.openScopes[stdlibOpenScopeCount].bindings.openedItems["sort"]?.count, 1)
            }

            // A tree decoded from an older snapshot without frozen edges must take
            // the legacy fallback path rather than re-resolving stdlib in overlay.
            var legacyBase = baseTree
            legacyBase.resolvedOpenDirectives = nil
            let fallback = try LilaModuleSystem.buildModuleTreeOverlay(
                baseTree: legacyBase,
                userFiles: [parsedUser],
                requireEntryFile: true,
                stdlibRootPath: rootPath
            )
            XCTAssertNil(fallback)
        }
    }
}
