import Foundation
import XCTest
@testable import LilaCompiler

final class LilaModuleHealthRegressionTests: LilaTestCase {
    // MARK: - Effective Visibility & Module Tree

    func testEffectiveVisibilityFileRestrictedScopesCompareModuleSubtrees() {
        var tree = LilaModuleTree()
        tree.nodes.append(
            LilaModuleNode(
                id: 1,
                name: "A",
                path: ["A"],
                canonicalPrefix: "A",
                visibility: .public,
                parent: tree.rootID,
                isEntry: false,
                ownerFileID: 1
            )
        )
        tree.nodes.append(
            LilaModuleNode(
                id: 2,
                name: "B",
                path: ["A", "B"],
                canonicalPrefix: "A.B",
                visibility: .public,
                parent: 1,
                isEntry: false,
                ownerFileID: 1
            )
        )

        let wider = EffectiveVisibility.restrictedToFile(fileID: 1, moduleID: 1)
        let narrower = EffectiveVisibility.restrictedToFile(fileID: 1, moduleID: 2)
        XCTAssertTrue(tree.isEffectiveVisibility(wider, atLeastAsWideAs: narrower))
        XCTAssertFalse(tree.isEffectiveVisibility(narrower, atLeastAsWideAs: wider))
        XCTAssertFalse(
            tree.isEffectiveVisibility(
                EffectiveVisibility.restrictedToFile(fileID: 2, moduleID: 1),
                atLeastAsWideAs: narrower
            )
        )
    }

    func testFileprivateModuleMissingOwnerFileVisibilityIsConsistent() {
        var tree = LilaModuleTree()
        tree.nodes.append(
            LilaModuleNode(
                id: 1,
                name: "Malformed",
                path: ["Malformed"],
                canonicalPrefix: "Malformed",
                visibility: .fileprivate,
                parent: tree.rootID,
                isEntry: false,
                ownerFileID: nil
            )
        )

        XCTAssertFalse(tree.isModuleVisible(1, from: 1, viewerFileID: 1))
        let effective = tree.effectiveVisibility(ofModule: 1)
        XCTAssertEqual(effective, .restrictedTo(1))
        XCTAssertFalse(tree.isEffectiveVisibility(effective, atLeastAsWideAs: .programWide))
    }

    // MARK: - Stdlib File Loading Cache

    func testUnreadableStdlibFileThrowsAndDoesNotPoisonCache() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lila-stdlib-load-\(UUID().uuidString)")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let badURL = tempRoot.appendingPathComponent("bad.lila")
        try Data([0xFF, 0xFE, 0x00]).write(to: badURL)

        XCTAssertThrowsError(try LilaModuleLoader.cachedStdlibFiles(in: tempRoot, skippingPaths: [])) { error in
            XCTAssertEqual(
                error as? LilaSourceLoadError,
                .unreadableFile(badURL.standardizedFileURL.path)
            )
        }

        let validSource = "module bad\npublic fn value() -> Int = 1\n"
        try validSource.write(to: badURL, atomically: true, encoding: .utf8)
        let loaded = try LilaModuleLoader.cachedStdlibFiles(in: tempRoot, skippingPaths: [])
        XCTAssertEqual(loaded.map(\.name), [badURL.standardizedFileURL.path])
    }

    // MARK: - Where Modules & Associated Types

    func testNestedObjectInWhereRetainsEnclosingAssociatedTypeNames() async throws {
        let lib = """
        module Lib
        public struct Item {
            marker: Int
        }
        """
        let main = """
        open Lib

        object Wrapper {
            type Item = Int

            public fn run() -> Int = helper()
            where {
                object Inner {
                    public let value: Item
                    public fn init(value: Item) { self.value := value }
                    public fn get() -> Item = self.value
                }
                fn helper() -> Int {
                    let inner := Inner(value: 5)
                    return inner.get()
                }
            }
        }

        fn main() {
            println(Wrapper().run())
        }
        """
        let files = [
            LilaSourceFile(name: "lib.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        try await assertEqualAsync(
            try await LilaRunner.runAndCaptureOutput(files: files),
            "5\n"
        )
    }

    func testLocalBlockResolutionRetainsEnclosingAssociatedTypeNames() async throws {
        let lib = """
        module Lib
        public struct Item {
            marker: Int
        }
        """
        let main = """
        open Lib

        object Container {
            type Item = Int

            public fn compute() -> Int {
                let value: Item := 7
                struct LocalBox {
                    item: Item
                }
                object LocalObj {
                    public let item: Item
                    public fn init(item: Item) { self.item := item }
                    public fn get() -> Item = self.item
                }
                newtype Wrapped = Item
                union LocalChoice =
                    | A(v: Item)
                    | B
                let box := LocalBox(item: value)
                let obj := LocalObj(item: 2)
                let wrapped := Wrapped(3)
                let choice := LocalChoice.A(v: 4)
                var chosen := 0
                match choice {
                    A(v) => { chosen := v }
                    B => { chosen := 0 }
                }
                return box.item + obj.get() + Int(wrapped) + chosen
            }
        }

        fn main() {
            println(Container().compute())
        }
        """
        let files = [
            LilaSourceFile(name: "lib.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        try await assertEqualAsync(
            try await LilaRunner.runAndCaptureOutput(files: files),
            "16\n"
        )
    }

    // MARK: - Generic Alias Target Lookup

    func testGenericAliasTargetsIgnoreLocalValueBindings() async throws {
        let lib = """
        module util

        public struct Box<T> {
            value: T
        }

        @sideEffects(Pure)
        public fn id<T>(x: T) -> T = x
        """
        let main = """
        open util

        fn main() {
            let util := 10
            alias LocalBox = util.Box<Int>
            alias LocalId<T> = util.id<T>
            let b := Box<Int>(value: 7)
            println(b.value + LocalId<Int>(3))
            println(util)
        }
        """
        let files = [
            LilaSourceFile(name: "util.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        try await assertEqualAsync(
            try await LilaRunner.runAndCaptureOutput(files: files),
            "10\n10\n"
        )
    }

    func testGenericAliasDottedLookupFailureReportsUndefinedType() async throws {
        let lib = """
        module util
        public struct Box<T> {
            value: T
        }
        """
        let main = """
        fn main() {
            let util := 10
            alias Missing = util.Missing<Int>
            println(util)
        }
        """
        let files = [
            LilaSourceFile(name: "util.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(files: files)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("util.Missing"))
        }
    }

    // MARK: - Module Constant Dependency Sorting

    func testModuleConstantDependencySeesWhereNominalMemberBodies() async throws {
        let lib = """
        module Consts

        @sideEffects(Pure)
        fn getValue() -> Int = readBox()
        where {
            object Box {
                @sideEffects(Pure)
                public fn init() {}
                @sideEffects(Pure)
                public fn read() -> Int = BASE
            }
            @sideEffects(Pure)
            fn readBox() -> Int = Box().read()
        }

        public let RESULT := getValue()
        public let BASE := 42
        """
        let main = """
        fn main() {
            println(Consts.RESULT)
        }
        """
        let files = [
            LilaSourceFile(name: "consts.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(files: files), "42\n")
    }

    func testModuleConstantDependencySeesLocalNominalMemberBodies() async throws {
        let lib = """
        module Consts

        @sideEffects(Pure)
        fn getValue() -> Int {
            object LocalBox {
                @sideEffects(Pure)
                public fn init() {}
                @sideEffects(Pure)
                public fn read() -> Int = BASE
            }
            return LocalBox().read()
        }

        public let RESULT := getValue()
        public let BASE := 17
        """
        let main = """
        fn main() {
            println(Consts.RESULT)
        }
        """
        let files = [
            LilaSourceFile(name: "consts.lila", source: lib),
            LilaSourceFile(name: "main.lila", source: main),
        ]
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(files: files), "17\n")
    }

    // MARK: - Reflection Function Metadata

    private func makeFunctionSig(canonicalName: String) -> CheckedFunctionSig {
        CheckedFunctionSig(
            canonicalName: canonicalName,
            params: [],
            returnType: .int64
        )
    }

    func testReflectMetadataClearsShadowedFunctionsAndSeparatesCanonicalLookup() {
        var env = LilaTypeEnv()
        var outer = LilaTypeScope()
        outer.functions["shadowed"] = makeFunctionSig(canonicalName: "outerCanon")
        outer.functions["retarget"] = makeFunctionSig(canonicalName: "oldCanon")
        outer.functions["alpha"] = makeFunctionSig(canonicalName: "beta")
        outer.functions["target"] = makeFunctionSig(canonicalName: "targetCanon")
        outer.functionAliases["alias"] = makeFunctionSig(canonicalName: "targetCanon")

        var inner = LilaTypeScope()
        inner.structs["shadowed"] = CheckedStructDef(name: "shadowed", fields: [])
        inner.functions["retarget"] = makeFunctionSig(canonicalName: "newCanon")
        inner.functions["beta"] = makeFunctionSig(canonicalName: "gamma")
        inner.structs["alias"] = CheckedStructDef(name: "alias", fields: [])
        env.scopes = [outer, inner]

        let snapshot = env.exportReflectMetadata()
        XCTAssertNil(snapshot.functions["shadowed"])
        XCTAssertNil(snapshot.lookupFunctionByCanonical("outerCanon"))
        XCTAssertNil(snapshot.lookupFunctionByCanonical("oldCanon"))
        XCTAssertEqual(snapshot.functions["retarget"]?.canonicalName, "newCanon")
        XCTAssertEqual(snapshot.lookupFunctionByCanonical("newCanon")?.canonicalName, "newCanon")

        // A declared key colliding with another function's canonical name must
        // not overwrite that canonical entry.
        XCTAssertEqual(snapshot.lookupFunctionByCanonical("beta")?.canonicalName, "beta")
        XCTAssertEqual(snapshot.functions["beta"]?.canonicalName, "gamma")
        XCTAssertEqual(snapshot.lookupFunctionByCanonical("gamma")?.canonicalName, "gamma")
        XCTAssertEqual(snapshot.functions["alpha"]?.canonicalName, "beta")

        // Shadowing an alias removes only the alias key; its target canonical
        // metadata remains reachable through the still-visible target key.
        XCTAssertNil(snapshot.functions["alias"])
        XCTAssertEqual(snapshot.lookupFunctionByCanonical("targetCanon")?.canonicalName, "targetCanon")
        XCTAssertEqual(snapshot.functions["target"]?.canonicalName, "targetCanon")
    }
}
