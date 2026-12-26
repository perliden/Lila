import XCTest
@testable import LilaCompiler

final class LilaPortableIRChunkTests: LilaTestCase {
    private func withCache<T>(enabled: Bool, _ body: () async throws -> T) async rethrows -> T {
        let cache = LilaCompilationCache.shared
        let previous = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        cache.setDiskCacheDirectory(nil)
        cache.setEnabled(enabled)
        defer {
            cache.setEnabled(previous)
            cache.setDiskCacheDirectory(previousDisk)
            cache.resetUserCaches()
        }
        return try await body()
    }

    // MARK: - Cross-program chunk reuse

    func testCrossProgramStdlibDeclarationsReuseChunksWithIdenticalOutput() async throws {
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
        open std.convert { intToString }
        fn main() {
            var values: Array<Int> := [9, 4, 7]
            sort(values)
            println(intToString(values.count()))
        }
        """
        let uncachedA = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: sourceA, includeBytecode: true)
        }
        let uncachedB = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: sourceB, includeBytecode: true)
        }
        let uncachedCB = try await withCache(enabled: false) {
            try LilaCBackend.emitC(source: sourceB)
        }
        let uncachedOutputB = try await withCache(enabled: false) {
            try await LilaRunner.runAndCaptureOutput(source: sourceB)
        }

        try await withCache(enabled: true) {
            let cachedA = try LilaRunner.dumpIR(source: sourceA, includeBytecode: true)
            XCTAssertEqual(cachedA, uncachedA)
            let afterA = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(afterA.irChunkMisses, 0)
            XCTAssertGreaterThan(afterA.irChunkEntries, 0)

            let cachedB = try LilaRunner.dumpIR(source: sourceB, includeBytecode: true)
            XCTAssertEqual(cachedB, uncachedB)
            let afterB = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(afterB.irChunkHits, 0, "different programs should reuse shared stdlib declaration chunks")
            XCTAssertEqual(afterB.irChunkFallbacks, 0)

            let cachedCB = try LilaCBackend.emitC(source: sourceB)
            XCTAssertEqual(cachedCB, uncachedCB)
            let cachedOutputB = try await LilaRunner.runAndCaptureOutput(source: sourceB)
            XCTAssertEqual(cachedOutputB, uncachedOutputB)
        }
    }

    func testChunkReuseWithStdlibGlobalsOptionalsAndResults() async throws {
        let sourceA = """
        open std.math
        open std.optional as opt
        open std.result as res
        open std.convert { intToString }
        fn main() {
            let s: Optional<Int> := Some(4)
            let n: Optional<Int> := None
            let r: Result<Int, String> := Ok(8)
            let text := intToString(opt.unwrapOr(s, 0))
            println(text ++ ":" ++ intToString(res.unwrapOr(r, 0)))
            println(PI)
        }
        """
        let sourceB = """
        open std.math
        open std.optional as opt
        open std.string { toUpper }
        open std.convert { intToString }
        fn main() {
            let v: Optional<Int> := None
            println(intToString(opt.unwrapOr(v, 11)))
            println(toUpper("ok"))
            println(TAU)
        }
        """
        let uncachedA = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: sourceA, includeBytecode: true)
        }
        let uncachedB = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: sourceB, includeBytecode: true)
        }
        try await withCache(enabled: true) {
            let cachedA = try LilaRunner.dumpIR(source: sourceA, includeBytecode: true)
            XCTAssertEqual(cachedA, uncachedA)
            let cachedB = try LilaRunner.dumpIR(source: sourceB, includeBytecode: true)
            XCTAssertEqual(cachedB, uncachedB)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irChunkHits, 0)
            XCTAssertEqual(stats.irChunkFallbacks, 0)
        }
    }

    func testInvalidChunkFallsBackAndIsNotRetained() async throws {
        let source = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            sort(values)
            println(values.get(0))
        }
        """
        let uncached = try await withCache(enabled: false) {
            try LilaRunner.dumpIR(source: source)
        }
        try await withCache(enabled: true) {
            let (statements, spans, tokens) = try parseLilaWithSpans(source: source, fileName: "main.lila")
            let checked = try LilaTypeChecker.checkAndLowerProgram(
                files: [LilaParsedFile(
                    name: "main.lila",
                    statements: statements,
                    spans: spans,
                    source: source,
                    tokens: tokens
                )],
                requireEntryFile: true
            )
            let plans = LilaIRChunkPlanner.mergePlan(program: checked.lowered)
            guard let victim = plans.first(where: { $0.isChunkable && $0.key != nil && $0.kind == "func" }),
                  let key = victim.key,
                  let name = victim.name else {
                return XCTFail("expected at least one stdlib function chunk candidate")
            }
            let badChunk = PortableIRChunk(
                key: key,
                declarationName: name,
                declarationKind: "func",
                structs: [],
                unions: [],
                objects: [],
                globals: [],
                globalInitOrder: [],
                functions: [],
                bodyGroups: []
            )
            LilaCompilationCache.shared.storeIRChunk(key: key, chunk: badChunk)
            let cached = try LilaRunner.dumpIR(source: source)
            XCTAssertEqual(cached, uncached)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertGreaterThan(stats.irChunkFallbacks, 0)
            XCTAssertFalse(
                LilaCompilationCache.shared.allIRChunksForTesting().contains { $0.key == key },
                "invalid chunk must be removed and not retained as a good cache entry"
            )
        }
    }

    func testDisabledCacheBypassesChunkCache() async throws {
        let sourceA = """
        open std.collections { sort }
        fn main() {
            var values: Array<Int> := [2, 1]
            sort(values)
            println(values.count())
        }
        """
        let sourceB = """
        open std.collections { sort }
        open std.convert { intToString }
        fn main() {
            var values: Array<Int> := [5, 3, 4]
            sort(values)
            println(intToString(values.count()))
        }
        """
        try await withCache(enabled: false) {
            LilaCompilationCache.shared.resetUserCaches()
            _ = try LilaRunner.dumpIR(source: sourceA)
            _ = try LilaRunner.dumpIR(source: sourceB)
            let stats = LilaCompilationCache.shared.snapshotStats()
            XCTAssertEqual(stats.irChunkHits, 0)
            XCTAssertEqual(stats.irChunkMisses, 0)
            XCTAssertEqual(stats.irChunkEntries, 0)
        }
    }

    // MARK: - Symbolic chunk round-trip & linker

    private struct ChunkFixture {
        let module: IRModule
        let chunksByName: [String: PortableIRChunk]
        let orderedChunks: [PortableIRChunk]
    }

    private func makeFixture() throws -> ChunkFixture {
        var module = IRModule()

        // Nominal type whose finalized layout offsets/sizes must be stripped and
        // recomputed by the linker.
        module.structs.append(IRStructLayout(
            id: 0,
            name: "Box",
            fields: [
                IRStructFieldLayout(name: "value", type: .int64, irType: .int64),
                IRStructFieldLayout(name: "flag", type: .bool, irType: .bool),
            ]
        ))
        module.structIDByName["Box"] = 0

        // Functions: caller (id 0) calls callee (id 1) and nested helper child
        // (id 5); callee (id 1); makeBox (id 2); dropPtr (id 3); global init
        // stub (id 4); child (id 5).
        let caller = IRFunction(
            id: 0,
            name: "caller",
            params: [],
            returnType: .int64,
            returnIRType: .int64,
            effects: .contained,
            paramRegs: [],
            locals: [
                IRLocal(reg: 0, name: "a", type: .int64),
                IRLocal(reg: 1, name: "b", type: .int64),
                IRLocal(reg: 2, name: "sum", type: .int64),
            ],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [
                        .callDirect(dst: 0, funcID: 1, args: []),
                        .callDirect(dst: 1, funcID: 5, args: []),
                        .binary(dst: 2, op: .add, lhs: 0, rhs: 1),
                    ],
                    terminator: .returnValue(2)
                )
            ]
        )
        let callee = IRFunction(
            id: 1,
            name: "callee",
            params: [],
            returnType: .int64,
            returnIRType: .int64,
            effects: .contained,
            paramRegs: [],
            locals: [IRLocal(reg: 0, name: "r", type: .int64)],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [.loadConst(dst: 0, value: .int64(3))],
                    terminator: .returnValue(0)
                )
            ]
        )
        let makeBox = IRFunction(
            id: 2,
            name: "makeBox",
            params: [],
            returnType: .custom("Box"),
            returnIRType: .structType(0),
            effects: .contained,
            paramRegs: [],
            locals: [
                IRLocal(reg: 0, name: "v", type: .int64),
                IRLocal(reg: 1, name: "box", type: .structType(0)),
            ],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [
                        .loadConst(dst: 0, value: .int64(42)),
                        .constructStruct(dst: 1, typeID: 0, fields: [0, 0]),
                    ],
                    terminator: .returnValue(1)
                )
            ]
        )
        let pointerType: IRType = .pointer(.single(isMutable: false), .int64)
        let pointerDrop = IRDropRecord(
            type: pointerType,
            needsDrop: true,
            destructor: IRDestructorRecord(abi: .pointerBox, deinitFunc: nil, dropsFieldsAfterDeinit: false),
            representation: .heapBox,
            bufferLayout: nil
        )
        let dropPtr = IRFunction(
            id: 3,
            name: "dropPtr",
            params: [],
            returnType: .void,
            returnIRType: .void,
            effects: .contained,
            paramRegs: [],
            locals: [
                IRLocal(reg: 0, name: "ptr", type: pointerType),
                IRLocal(reg: 1, name: "void", type: .void),
            ],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [
                        .dropValue(src: 0, drop: pointerDrop),
                        .loadConst(dst: 1, value: .void),
                    ],
                    terminator: .returnValue(1)
                )
            ]
        )
        let globalInit = IRFunction(
            id: 4,
            name: "__global_init_counter",
            params: [],
            returnType: .int64,
            returnIRType: .int64,
            effects: .all,
            paramRegs: [],
            locals: [IRLocal(reg: 0, name: "value", type: .int64)],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [.loadConst(dst: 0, value: .int64(7))],
                    terminator: .returnValue(0)
                )
            ]
        )
        let child = IRFunction(
            id: 5,
            name: "caller.__nested_child_0",
            displayName: "child",
            params: [],
            returnType: .int64,
            returnIRType: .int64,
            effects: .contained,
            paramRegs: [],
            locals: [IRLocal(reg: 0, name: "r", type: .int64)],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [.loadConst(dst: 0, value: .int64(4))],
                    terminator: .returnValue(0)
                )
            ]
        )
        module.functions = [caller, callee, makeBox, dropPtr, globalInit, child]
        module.funcIDByName["caller"] = 0
        module.funcIDByName["callee"] = 1
        module.funcIDByName["makeBox"] = 2
        module.funcIDByName["dropPtr"] = 3
        module.globals = [
            IRGlobal(
                id: 0,
                name: "counter",
                type: .int64,
                irType: .int64,
                isMutable: true,
                initFunc: 4,
                needsDrop: false,
                destructor: .none,
                hasMovedState: true
            )
        ]
        module.globalIDByName["counter"] = 0
        module.globalInitOrder = [0]
        try module.finalizeABI()

        let chunkBox = try PortableIRChunk.capture(
            key: "chunk|Box",
            declarationName: "Box",
            declarationKind: "struct",
            module: module,
            structNames: ["Box"],
            unionNames: [],
            objectNames: [],
            globalNames: [],
            globalInitOrderNames: [],
            functionNames: [],
            bodyGroups: []
        )
        let chunkCaller = try PortableIRChunk.capture(
            key: "chunk|caller",
            declarationName: "caller",
            declarationKind: "func",
            module: module,
            structNames: [],
            unionNames: [],
            objectNames: [],
            globalNames: [],
            globalInitOrderNames: [],
            functionNames: ["caller", "caller.__nested_child_0"],
            bodyGroups: [
                PortableIRBodyGroup(
                    kind: .function("caller"),
                    functionNames: ["caller.__nested_child_0"]
                )
            ]
        )
        let chunkCallee = try PortableIRChunk.capture(
            key: "chunk|callee",
            declarationName: "callee",
            declarationKind: "func",
            module: module,
            structNames: [],
            unionNames: [],
            objectNames: [],
            globalNames: [],
            globalInitOrderNames: [],
            functionNames: ["callee"],
            bodyGroups: []
        )
        let chunkMakeBox = try PortableIRChunk.capture(
            key: "chunk|makeBox",
            declarationName: "makeBox",
            declarationKind: "func",
            module: module,
            structNames: [],
            unionNames: [],
            objectNames: [],
            globalNames: [],
            globalInitOrderNames: [],
            functionNames: ["makeBox"],
            bodyGroups: []
        )
        let chunkDropPtr = try PortableIRChunk.capture(
            key: "chunk|dropPtr",
            declarationName: "dropPtr",
            declarationKind: "func",
            module: module,
            structNames: [],
            unionNames: [],
            objectNames: [],
            globalNames: [],
            globalInitOrderNames: [],
            functionNames: ["dropPtr"],
            bodyGroups: []
        )
        let chunkGlobal = try PortableIRChunk.capture(
            key: "chunk|counter",
            declarationName: "counter",
            declarationKind: "var",
            module: module,
            structNames: [],
            unionNames: [],
            objectNames: [],
            globalNames: ["counter"],
            globalInitOrderNames: ["counter"],
            functionNames: ["__global_init_counter"],
            bodyGroups: [
                PortableIRBodyGroup(
                    kind: .globalInit("counter"),
                    functionNames: ["__global_init_counter"]
                )
            ]
        )
        let ordered = [chunkBox, chunkCaller, chunkCallee, chunkMakeBox, chunkDropPtr, chunkGlobal]
        let named = [
            "Box": chunkBox,
            "caller": chunkCaller,
            "callee": chunkCallee,
            "makeBox": chunkMakeBox,
            "dropPtr": chunkDropPtr,
            "counter": chunkGlobal,
        ]
        return ChunkFixture(module: module, chunksByName: named, orderedChunks: ordered)
    }

    func testSymbolicChunkRoundTripLinkEquivalence() throws {
        let fixture = try makeFixture()
        var linked = IRModule()
        try PortableIRChunkLinker.link(chunks: fixture.orderedChunks, into: &linked)
        XCTAssertEqual(linked, fixture.module)

        // Symbolic records carry names, not module-local numeric IDs or ABI layout state.
        let callerChunk = try XCTUnwrap(fixture.chunksByName["caller"])
        let caller = try XCTUnwrap(try callerChunk.functionMap()["caller"])
        guard case .callDirect(_, let targetName, _) = caller.blocks[0].instructions[0] else {
            return XCTFail("expected symbolic function reference in chunk instruction")
        }
        XCTAssertEqual(targetName, "callee")
    }

    func testLinkerReusesExistingSymbolsAndHandlesForwardReferences() throws {
        let fixture = try makeFixture()
        // Pre-seed a target module with `callee`; linking `caller` must reuse it.
        var preSeeded = IRModule()
        preSeeded.functions = [
            IRFunction(
                id: 0,
                name: "callee",
                params: [],
                returnType: .int64,
                returnIRType: .int64,
                effects: .contained,
                paramRegs: [],
                locals: [IRLocal(reg: 0, name: "r", type: .int64)],
                blocks: [
                    IRBasicBlock(
                        id: 0,
                        label: "entry",
                        instructions: [.loadConst(dst: 0, value: .int64(99))],
                        terminator: .returnValue(0)
                    )
                ]
            )
        ]
        let callerChunk = try XCTUnwrap(fixture.chunksByName["caller"])
        try PortableIRChunkLinker.link(chunks: [callerChunk], into: &preSeeded)
        let calleeIDs = preSeeded.functions.enumerated().compactMap { idx, fn in
            fn.name == "callee" ? idx : nil
        }
        XCTAssertEqual(calleeIDs, [0], "existing symbols must be reused, not duplicated")
        let callerID = try XCTUnwrap(preSeeded.funcIDByName["caller"])
        let caller = preSeeded.functions[callerID]
        guard case .callDirect(_, let calleeRef, _) = caller.blocks[0].instructions[0] else {
            return XCTFail("expected caller instruction to call callee")
        }
        XCTAssertEqual(calleeRef, 0)

        // Link chunks in the opposite declaration order: forward references are
        // still resolved by symbolic name and remapped to the new target IDs.
        var reversed = IRModule()
        let reversedChunks = [
            try XCTUnwrap(fixture.chunksByName["callee"]),
            try XCTUnwrap(fixture.chunksByName["caller"]),
        ]
        try PortableIRChunkLinker.link(chunks: reversedChunks, into: &reversed)
        let reversedCaller = try XCTUnwrap(reversed.functions.first(where: { $0.name == "caller" }))
        guard case .callDirect(_, let targetRef, _) = reversedCaller.blocks[0].instructions[0] else {
            return XCTFail("expected caller instruction to call callee")
        }
        XCTAssertEqual(reversed.functions[targetRef].name, "callee")
    }

    func testLinkerOutputIsDeterministic() throws {
        let fixture = try makeFixture()
        var first = IRModule()
        var second = IRModule()
        try PortableIRChunkLinker.link(chunks: fixture.orderedChunks, into: &first)
        try PortableIRChunkLinker.link(chunks: fixture.orderedChunks, into: &second)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.dump(), second.dump())
    }
}
