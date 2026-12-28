import XCTest
@testable import LilaCompiler

final class LilaParallelTests: LilaTestCase {
    private func run(_ source: String, buildMode: LilaBuildMode = .debug) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source, buildMode: buildMode)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            if !check(compileError) {
                XCTFail("Unexpected compile error: \(compileError)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    compileError.description.localizedCaseInsensitiveContains(substring),
                    "Expected error '\(compileError.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
            XCTAssertNotNil(compileError.span, "Expected diagnostic span, got \(compileError)", file: file, line: line)
        }
    }

    private func assertRuntimeTrap(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let runtimeError = error as? LilaRuntimeError,
                  case .trap(let msg) = runtimeError.kind else {
                XCTFail("Expected runtime trap, got \(error)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    msg.localizedCaseInsensitiveContains(substring),
                    "Expected trap message '\(msg)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    private let header = """
    open std.parallel
    open std.collections { Array, FixedArray }
    """ + "\n"

    // MARK: - Core: offload, collect, Pending<R> drop

    func testCoreOffloadCollectAndUncollectedPendingDrop() async throws {
        let source = header + """
        struct Work {
            n: Int
        }

        @sideEffects(Contained)
        fn compute(take w: single mut ptr Work) -> Int {
            return w.n * w.n
        }

        @sideEffects(Pure)
        fn failWork(x: Int) -> Int {
            if x == 0 {
                panic("boom-ignored")
            }
            return x + 1
        }

        fn main() {
            let w: single mut ptr Work := Work(n: 9)
            let p := offload(invocation compute(take w))
            println(collect(take p))

            // Dropping an uncollected failing Pending discards the trap cleanly.
            let _ := offload(invocation failWork(0))
            println("ok")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "81\nok\n")
    }

    // MARK: - Layer 1: join2-join4 & collectAll

    func testJoin2Join3Join4HeterogeneousAndOwnership() async throws {
        let source = header + """
        struct Config {
            factor: Int
        }

        struct BoxVal {
            v: Int
        }

        @sideEffects(Contained)
        fn makeBox(cfg: multiple const ptr Config, take raw: single mut ptr BoxVal) -> single mut ptr BoxVal {
            raw.v := raw.v * cfg.factor
            return take raw
        }

        @sideEffects(Pure)
        fn label(n: Int) -> String = "n=" ++ std.convert.intToString(n)

        @sideEffects(Pure)
        fn ratio(a: Float64, b: Float64) -> Float64 = a / b

        @sideEffects(Pure)
        fn isEven(n: Int) -> Bool = (n mod 2) == 0

        @sideEffects(Pure)
        fn joinInPure() -> (Int, String) {
            return join2(invocation addPure(3, 4), invocation label(7))
        }

        @sideEffects(Pure)
        fn addPure(a: Int, b: Int) -> Int = a + b

        fn main() {
            let cfg: multiple const ptr Config := Config(factor: 3)
            let raw: single mut ptr BoxVal := BoxVal(v: 14)

            let (p, s) := joinInPure()
            println(p)
            println(s)

            let (b, f, ok) := join3(
                invocation makeBox(cfg, take raw),
                invocation ratio(9.0, 2.0),
                invocation isEven(42)
            )
            println(b.v)
            println(f)
            println(ok)

            let (x1, x2, x3, x4) := join4(
                invocation addPure(1, 1),
                invocation label(2),
                invocation ratio(6.0, 2.0),
                invocation isEven(3)
            )
            println(x1)
            println(x2)
            println(x3)
            println(x4)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "7\nn=7\n42\n4.5\ntrue\n2\nn=2\n3.0\nfalse\n")
    }

    func testJoin2LeftToRightTrapDeterminism() async throws {
        let source = header + """
        @sideEffects(Pure)
        fn trapA() -> Int {
            var x := 0
            if x == 0 {
                panic("trap-from-A")
            }
            return 1
        }

        @sideEffects(Pure)
        fn trapB() -> Int {
            var x := 0
            if x == 0 {
                panic("trap-from-B")
            }
            return 2
        }

        fn main() {
            let (a, b) := join2(invocation trapA(), invocation trapB())
            println(a + b)
        }
        """
        await assertRuntimeTrap(source, containing: "trap-from-A")
    }

    func testCollectAllTakeHandlesLiteralEmptyNonCopyableAndPure() async throws {
        let source = header + """
        struct Item {
            id: Int
        }

        @sideEffects(Pure)
        fn heavyHash(seed: Int) -> Int = seed * 10 + 1

        @sideEffects(Contained)
        fn makeItem(id: Int) -> single mut ptr Item {
            return Item(id: id)
        }

        @sideEffects(Pure)
        fn computeAll(seeds: Array<Int>) -> Array<Int> {
            let handles: single mut ptr Array<single const ptr Pending<Int>> := []
            for seed in seeds {
                handles.add(offload(invocation heavyHash(seed)))
            }
            return collectAll(take handles)
        }

        @sideEffects(Pure)
        fn computePairComptime(a: Int, b: Int) -> Int {
            let (x, y) := join2(invocation heavyHash(a), invocation heavyHash(b))
            let p := offload(invocation heavyHash(x + y))
            return collect(take p)
        }

        fn main() {
            let seeds: Array<Int> := [1, 2, 3, 4]
            println(computeAll(seeds))

            let empty := collectAll<Int>([])
            println(empty.count())

            let lit := collectAll([
                offload(invocation heavyHash(5)),
                offload(invocation heavyHash(6)),
                offload(invocation heavyHash(7))
            ])
            println(lit)

            let items := collectAll([
                offload(invocation makeItem(10)),
                offload(invocation makeItem(20))
            ])
            println(items.at(0).id)
            println(items.at(1).id)

            println(comptime computePairComptime(2, 3))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[11, 21, 31, 41]\n0\n[51, 61, 71]\n10\n20\n521\n")
    }

    func testCollectAllLowestIndexTrapWinsAndZstDeinit() async throws {
        let trapSource = header + """
        @sideEffects(Pure)
        fn maybeFail(id: Int) -> Int {
            if id == 1 { panic("fail-index-1") }
            if id == 2 { panic("fail-index-2") }
            return id
        }

        fn main() {
            let handles: single mut ptr Array<single const ptr Pending<Int>> := [
                offload(invocation maybeFail(0)),
                offload(invocation maybeFail(1)),
                offload(invocation maybeFail(2)),
                offload(invocation maybeFail(3))
            ]
            let _ := collectAll(take handles)
        }
        """
        await assertRuntimeTrap(trapSource, containing: "fail-index-1")

        let zstSource = header + """
        object Token {
            @sideEffects(Contained)
            deinit {}
        }

        @sideEffects(Contained)
        fn makeToken(x: Int) -> Token {
            return Token()
        }

        fn main() {
            let tokens := collectAll([
                offload(invocation makeToken(1)),
                offload(invocation makeToken(2)),
                offload(invocation makeToken(3))
            ])
            println(tokens.count())
        }
        """
        let out = try await run(zstSource)
        XCTAssertEqual(out, "3\n")
    }

    // MARK: - Layer 2: Balanced Partitioning, mapChunks*, forEachChunkMut*, foldChunks*, map*, forEachMut*

    func testLayer2BalancedPartitioningBoundaries() async throws {
        let source = header + """
        @sideEffects(Pure)
        fn chunkLen(c: local Slice<Int>) -> Int = c.count()

        fn main() {
            let empty: Array<Int> := []
            println(mapChunks(empty.asSlice(), chunkLen, parts: 4))

            let small: Array<Int> := [10, 20]
            println(mapChunks(small.asSlice(), chunkLen, parts: 5))

            let exact: Array<Int> := [1, 2, 3, 4]
            println(mapChunks(exact.asSlice(), chunkLen, parts: 4))

            let uneven: Array<Int> := [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
            println(mapChunks(uneven.asSlice(), chunkLen, parts: 4))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[]\n[1, 1]\n[1, 1, 1, 1]\n[3, 3, 2, 2]\n")
    }

    func testLayer2InPlaceMutationSubSlicesFixedArrayAndNonCopyables() async throws {
        let source = header + """
        struct Item {
            value: Int
        }

        isolated object Cell {
            var v: Int
            @sideEffects(Contained)
            public fn init(v: Int) { self.v := v }
            @sideEffects(Contained)
            public mutating fn scale(k: Int) { self.v := self.v * k }
            @sideEffects(Pure)
            public fn get() -> Int = self.v
        }

        @sideEffects(Contained)
        fn scaleChunk(chunk: mut MutSlice<Float64>, factor: Float64) {
            for mut x in chunk {
                x := x * factor
            }
        }

        @sideEffects(Contained)
        fn doubleElem(x: mut Int) {
            x := x * 2
        }

        @sideEffects(Contained)
        fn bumpItem(item: mut single mut ptr Item) {
            item.value := item.value + 100
        }

        @sideEffects(Contained)
        fn scaleCell(c: mut Cell) {
            c.scale(3)
        }

        @sideEffects(Pure)
        fn localMutInPure() -> Int {
            var localArr: Array<Int> := [1, 2, 3, 4]
            {
                var ms := localArr.asMutSlice()
                forEachMut(mut ms, doubleElem)
            }
            return localArr.get(0) + localArr.get(3)
        }

        fn main() {
            var nums: Array<Float64> := [1.0, 2.0, 3.0, 4.0, 5.0]
            {
                var ms := nums.asMutSlice()
                let scale := 2.0
                forEachChunkMut(mut ms, fn [scale] (chunk) = scaleChunk(chunk, scale), parts: 3)
            }
            println(nums)

            var subNums: Array<Int> := [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
            {
                var sub := subNums.mutSlice(2, 10)
                forEachMut(mut sub, doubleElem)
            }
            println(subNums)

            var fixed: FixedArray<Int, 4> := [10, 20, 30, 40]
            {
                var fms := fixed.asMutSlice()
                forEachMut(mut fms, doubleElem, parts: 2)
            }
            println(fixed)

            var items: Array<single mut ptr Item> := [Item(value: 1), Item(value: 2), Item(value: 3)]
            {
                var ims := items.asMutSlice()
                forEachMut(mut ims, bumpItem, parts: 2)
            }
            println(items.at(0).value + items.at(1).value + items.at(2).value)

            var cells: Array<Cell> := [Cell(2), Cell(5), Cell(7)]
            {
                var cms := cells.asMutSlice()
                forEachMut(mut cms, scaleCell, parts: 2)
            }
            println(cells.at(0).get() + cells.at(1).get() + cells.at(2).get())

            println(localMutInPure())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[2.0, 4.0, 6.0, 8.0, 10.0]\n[0, 1, 4, 6, 8, 10, 12, 14, 16, 18, 10]\n[20, 40, 60, 80]\n306\n42\n10\n")
    }

    func testLayer2FoldChunksDeterminismComptimeAndSinglePtrAcc() async throws {
        let source = header + """
        struct Acc {
            total: Int
        }

        @sideEffects(Pure)
        fn sumFloatChunk(chunk: local Slice<Float64>) -> Float64 {
            var total := 0.0
            for view x in chunk {
                total := total * 1.0000001 + x
            }
            return total
        }

        @sideEffects(Pure)
        fn combineFloat(a: Float64, b: Float64) -> Float64 = (a * 1.0000001) + b

        @sideEffects(Pure)
        fn parallelSum(nums: Array<Float64>) -> Float64 {
            return foldChunks(nums.asSlice(), initial: 0.0, mapChunk: sumFloatChunk, combine: combineFloat, parts: 4)
        }

        @sideEffects(Contained)
        fn sumToBox(chunk: local Slice<Int>) -> single mut ptr Acc {
            var t := 0
            for view x in chunk { t := t + x }
            return Acc(total: t)
        }

        @sideEffects(Contained)
        fn combineBox(take a: single mut ptr Acc, take b: single mut ptr Acc) -> single mut ptr Acc {
            a.total := a.total + b.total
            return take a
        }

        struct BigTable {
            bias: Int
        }

        @sideEffects(Pure)
        fn sumWithBias(chunk: local Slice<Int>, tbl: multiple const ptr BigTable) -> Int {
            var t := 0
            for view x in chunk { t := t + x + tbl.bias }
            return t
        }

        @sideEffects(Pure)
        fn addInt(a: Int, b: Int) -> Int = a + b

        fn main() {
            let fs: Array<Float64> := [1.0, 1.0e16, 1.0, -1.0e16, 0.5, 0.25, 0.125, 0.0625]
            let runtimeRes := parallelSum(fs)
            let comptimeRes := comptime parallelSum([1.0, 1.0e16, 1.0, -1.0e16, 0.5, 0.25, 0.125, 0.0625])
            println(runtimeRes == comptimeRes)

            let xs: Array<Int> := [1, 2, 3, 4, 5, 6]
            let initAcc: single mut ptr Acc := Acc(total: 100)
            let acc := foldChunks(xs.asSlice(), initial: take initAcc, mapChunk: sumToBox, combine: combineBox, parts: 3)
            println(acc.total)

            let tbl: multiple const ptr BigTable := BigTable(bias: 10)
            let biased := foldChunks(xs.asSlice(), initial: 0, mapChunk: fn [tbl] (chunk) = sumWithBias(chunk, tbl), combine: addInt, parts: 3)
            println(biased)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "true\n121\n81\n")
    }

    func testLayer2MapWithAndDeadlockFreeNestingAndSynchronizedMonitor() async throws {
        let source = header + """
        struct ScaleCfg {
            mul: Int
            add: Int
        }

        @sideEffects(Pure)
        fn applyCfg(x: view Int, cfg: ScaleCfg) -> Int = (x * cfg.mul) + cfg.add

        @sideEffects(Pure)
        fn innerSquare(x: view Int) -> Int = x * x

        @sideEffects(Pure)
        fn outerMapRow(row: view Array<Int>) -> Int {
            let sq := map(row.asSlice(), innerSquare, parts: 4)
            var s := 0
            for v in sq { s := s + v }
            return s
        }

        @sideEffects(Pure)
        fn fibStep(n: Int) -> Int {
            if n <= 1 { return n }
            return n * n
        }

        @sideEffects(Contained)
        fn nestedJoin(x: view Int) -> Int {
            let v := Int(x)
            let (a, b) := join2(invocation fibStep(v), invocation fibStep(v + 1))
            return a + b
        }

        synchronized object ComputeGuard {
            var last: Int := 0
            public fn init() {}
            public mutating fn run(nums: Array<Int>) -> Int {
                let mapped := map(nums.asSlice(), innerSquare)
                var sum := 0
                for v in mapped { sum := sum + v }
                self.last := sum
                return sum
            }
        }

        fn main() {
            let nums: Array<Int> := [1, 2, 3, 4, 5]
            let cfg := ScaleCfg(mul: 10, add: 1)
            println(map(nums.asSlice(), fn [cfg] (x) = applyCfg(x, cfg)))

            let grid: Array<Array<Int>> := [
                [1, 2, 3],
                [4, 5, 6],
                [7, 8, 9],
                [10, 11, 12],
                [13, 14, 15],
                [16, 17, 18]
            ]
            println(map(grid.asSlice(), outerMapRow, parts: 6))

            let small: Array<Int> := [1, 2, 3, 4, 5, 6, 7, 8]
            println(map(small.asSlice(), nestedJoin, parts: 8))

            let g := ComputeGuard()
            println(g.run(nums))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[11, 21, 31, 41, 51]\n[14, 77, 194, 365, 590, 869]\n[5, 13, 25, 41, 61, 85, 113, 145]\n55\n")
    }

    func testLayer2ScopedTrapLowestIndexWins() async throws {
        let source = header + """
        @sideEffects(Pure)
        fn failChunks(c: local Slice<Int>) -> Int {
            let v := c.get(0)
            if v == 3 { panic("chunk-1-trap") }
            if v == 6 { panic("chunk-2-trap") }
            return v
        }

        fn main() {
            let xs: Array<Int> := [0, 1, 2, 3, 4, 5, 6, 7, 8]
            let _ := mapChunks(xs.asSlice(), failChunks, parts: 3)
        }
        """
        await assertRuntimeTrap(source, containing: "chunk-1-trap")
    }

    // MARK: - Runtime Traps (parts validation)

    func testRuntimePartsValidationTraps() async throws {
        let chunkZero = header + """
        @sideEffects(Pure) fn f(c: local Slice<Int>) -> Int = c.count()
        fn main() {
            let xs: Array<Int> := [1, 2, 3]
            let _ := mapChunks(xs.asSlice(), f, parts: 0)
        }
        """
        await assertRuntimeTrap(chunkZero, containing: "parts must be >= 1")

        let chunkNeg = header + """
        @sideEffects(Pure) fn f(c: local Slice<Int>) -> Int = c.count()
        fn main() {
            let xs: Array<Int> := [1, 2, 3]
            let _ := mapChunks(xs.asSlice(), f, parts: -1)
        }
        """
        await assertRuntimeTrap(chunkNeg, containing: "parts must be >= 1")

        let forEachChunkNeg = header + """
        @sideEffects(Contained) fn f(c: mut MutSlice<Int>) {}
        fn main() {
            var xs: Array<Int> := [1, 2, 3]
            var ms := xs.asMutSlice()
            forEachChunkMut(mut ms, f, parts: 0)
        }
        """
        await assertRuntimeTrap(forEachChunkNeg, containing: "parts must be >= 1")

        let mapNeg = header + """
        @sideEffects(Pure) fn f(x: view Int) -> Int = Int(x)
        fn main() {
            let xs: Array<Int> := [1, 2, 3]
            let _ := map(xs.asSlice(), f, parts: -1)
        }
        """
        await assertRuntimeTrap(mapNeg, containing: "parts must be >= 0")

        let forEachMutNeg = header + """
        @sideEffects(Contained) fn f(x: mut Int) {}
        fn main() {
            var xs: Array<Int> := [1, 2, 3]
            var ms := xs.asMutSlice()
            forEachMut(mut ms, f, parts: -1)
        }
        """
        await assertRuntimeTrap(forEachMutNeg, containing: "parts must be >= 0")
    }

    // MARK: - Compile-Time Rejections

    func testRejectsVoidOnJoinAndLayer2() async throws {
        await assertCompileError(header + """
        @sideEffects(Pure) fn doNothing() {}
        @sideEffects(Pure) fn one() -> Int = 1
        fn main() {
            let _ := join2(invocation doNothing(), invocation one())
        }
        """, matching: { if case .voidVariable = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn f(x: view Int) {}
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := map(xs.asSlice(), f)
        }
        """, matching: { if case .voidVariable = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })
    }

    func testRejectsAmbientEffectsAndPureExternalMutation() async throws {
        await assertCompileError(header + """
        @sideEffects(IO.Console) fn loud() -> Int { println("hi"); return 1 }
        @sideEffects(Pure) fn quiet() -> Int = 2
        fn main() {
            let _ := join2(invocation loud(), invocation quiet())
        }
        """, matching: { if case .sideEffectNotPermitted = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(IO.Console) fn loudMap(x: view Int) -> Int { println(x); return Int(x) }
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := map(xs.asSlice(), loudMap)
        }
        """, matching: { if case .sideEffectNotPermitted = $0.kind { return true }; if case .constraintNotSatisfied = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Contained) fn bump(x: mut Int) { x := x + 1 }
        @sideEffects(Pure) fn badPureMut(xs: mut Array<Int>) {
            var ms := xs.asMutSlice()
            forEachMut(mut ms, bump)
        }
        fn main() {}
        """, matching: { if case .pureViolation = $0.kind { return true }; return false })
    }

    func testRejectsInlineMutSliceTemporaryAndBadLabels() async throws {
        await assertCompileError(header + """
        @sideEffects(Contained) fn bump(x: mut Int) { x := x + 1 }
        fn main() {
            var xs: Array<Int> := [1, 2, 3]
            forEachMut(mut xs.asMutSlice(), bump)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn f(x: view Int) -> Int = Int(x)
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := map(xs.asSlice(), f, 2)
        }
        """, matching: { if case .defaultedParameterPassedPositionally = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn f(x: view Int) -> Int = Int(x)
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := map(parts: 2, data: xs.asSlice(), f: f)
        }
        """, matching: { if case .outOfOrderArgumentLabel = $0.kind { return true }; return false })
    }

    func testRejectsNonFrozenCtxBareIsolatedOutBadAccAndAmbientDeinit() async throws {
        await assertCompileError(header + """
        struct Cfg { x: Int }
        @sideEffects(Contained) fn f(x: view Int, take c: single mut ptr Cfg) -> Int = x + c.x
        fn main() {
            let xs: Array<Int> := [1, 2]
            var cfg: single mut ptr Cfg := Cfg(x: 1)
            let _ := map(xs.asSlice(), fn [take cfg] (x: view Int) -> Int = Int(x) + cfg.x)
        }
        """, matching: { if case .constraintNotSatisfied = $0.kind { return true }; return false })

        await assertCompileError(header + """
        isolated object Node {
            var v: Int
            @sideEffects(Contained)
            public fn init(v: Int) { self.v := v }
        }
        @sideEffects(Contained) fn makeNode(x: view Int) -> Node = Node(Int(x))
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := map(xs.asSlice(), makeNode)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "isolated")

        await assertCompileError(header + """
        struct BadAcc {
            v: Int
            deinit {}
        }
        @sideEffects(Contained) fn m(c: local Slice<Int>) -> BadAcc = BadAcc(v: c.count())
        @sideEffects(Contained) fn comb(take a: BadAcc, take b: BadAcc) -> BadAcc = BadAcc(v: a.v + b.v)
        fn main() {
            let xs: Array<Int> := [1, 2]
            let _ := foldChunks(xs.asSlice(), initial: BadAcc(v: 0), mapChunk: m, combine: comb, parts: 2)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "Copyable")

        await assertCompileError(header + """
        open std.channels.mpmc { MpmcSender }
        @sideEffects(Contained) fn touch(s: mut single mut ptr MpmcSender<Int>) {}
        fn main() {
            let (tx, rx) := std.channels.mpmc.bounded<Int>(4)
            var senders: Array<single mut ptr MpmcSender<Int>> := [take tx]
            var ms := senders.asMutSlice()
            forEachMut(mut ms, touch)
            std.channels.mpmc.closeReceiver(take rx)
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "ambient")
    }

    func testRejectsUnsealedLinkPendingAndPureReadConditions() async throws {
        await assertCompileError(header + """
        isolated object Graph {
            var nodes: Array<link Node>
            public fn init() { self.nodes := [] }
            @sideEffects(Contained)
            public mutating fn run() {
                let _ := map(self.nodes.asSlice(), fn (n: view (link Node)) -> Int = n.v)
            }
        } where {
            struct Node { v: Int }
        }
        fn main() {}
        """, matching: { if case .comptimeError = $0.kind { return true }; if case .isolationError = $0.kind { return true }; if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn work(x: Int) -> Int = x + 1
        @sideEffects(Contained) fn bad(take p: single const ptr Pending<Int>) -> Int = collect(take p)
        fn main() {
            let p := offload(invocation work(1))
            let _ := offload(invocation bad(take p))
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "Pending")

        await assertCompileError(header + """
        @sideEffects(Pure) fn work() -> Int = 1
        fn main() {
            let (a, b) := join2(invocation work(), invocation work())
            if join2(invocation work(), invocation work()).0 > 0 {
                println(a + b)
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn work(x: Int) -> Int = x + 1
        fn main() {
            let handles: single mut ptr Array<single const ptr Pending<Int>> := [offload(invocation work(1))]
            if collectAll(take handles).count() > 0 {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false })

        await assertCompileError(header + """
        struct Acc { v: Int }
        @sideEffects(Contained) fn m(c: local Slice<Int>) -> single mut ptr Acc = Acc(v: c.count())
        @sideEffects(Contained) fn comb(take a: single mut ptr Acc, take b: single mut ptr Acc) -> single mut ptr Acc {
            a.v := a.v + b.v
            return take a
        }
        fn main() {
            let xs: Array<Int> := [1, 2]
            let initAcc: single mut ptr Acc := Acc(v: 0)
            if foldChunks(xs.asSlice(), initial: take initAcc, mapChunk: m, combine: comb, parts: 2).v > 0 {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Contained) fn mutateAndCheck(ms: mut MutSlice<Int>) -> Bool {
            ms[0] := 99
            return true
        }
        fn main() {
            var xs: Array<Int> := [1, 2]
            var ms := xs.asMutSlice()
            if mutateAndCheck(mut ms) {
                println("bad")
            }
        }
        """, matching: { if case .pureReadConditionViolation = $0.kind { return true }; return false })
    }

    func testRejectsSyncInvocationThreadHandleLocalAndCapturingClosure() async throws {
        await assertCompileError(header + """
        synchronized object Counter {
            var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        @sideEffects(Contained) fn bad(c: sync const ptr Counter) -> Int = 1
        fn main() {
            let c := Counter()
            let _ := offload(invocation bad(c))
        }
        """, matching: { if case .sideEffectNotPermitted = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn one() -> Int = 1
        @sideEffects(Contained) fn badInv(take inv: single const ptr @sideEffects(Pure) Invocation<Int>) -> Int = execute(take inv)
        fn main() {
            let inv := invocation one()
            let _ := offload(invocation badInv(take inv))
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "invocation")

        await assertCompileError(header + """
        @sideEffects(Contained) fn badThread(take h: single const ptr LiThreadHandle<Int>) -> Int = 1
        @sideEffects(Pure) fn one() -> Int = 1
        fn main() {
            let h := std.threads.launch(invocation one())
            let _ := offload(invocation badThread(take h))
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "thread")

        await assertCompileError(header + """
        fn main() {
            let k := 5
            let xs: Array<Int> := [1, 2, 3]
            let f: @sideEffects(Pure) (view Int) -> Int := @sideEffects(Pure) fn [k] (x: view Int) -> Int = Int(x) + k
            let _ := map(xs.asSlice(), f)
        }
        """, matching: { if case .constraintNotSatisfied(_, _, let param) = $0.kind { return param == "F" }; return false })

        await assertCompileError(header + """
        fn main() {
            let k := 5
            let localView: view Int := k
            let xs: Array<Int> := [1, 2, 3]
            let f := @sideEffects(Pure) fn [localView] (x: view Int) -> Int = Int(x) + Int(localView)
            let _ := map(xs.asSlice(), f)
        }
        """, matching: { if case .pointerError(let msg) = $0.kind { return msg.contains("escapable-only type parameter 'F'") }; return false })
    }

    // MARK: - Scoped Fork-Join: scopedJoin2–4 & scopedRun2–4

    func testScopedRunDisjointBorrowsAndScopedJoinSharedReads() async throws {
        let source = header + """
        @sideEffects(Contained)
        fn fillWith(slice: mut MutSlice<Int>, base: Int) {
            var i := 0
            while i < slice.count() {
                slice.set(i, base + i)
                i := i + 1
            }
        }

        @sideEffects(Pure)
        fn sumView(s: view Slice<Int>) -> Int {
            var total := 0
            for x in s {
                total := total + x
            }
            return total
        }

        @sideEffects(Pure)
        fn countView(s: view Slice<Int>) -> Int {
            return s.count()
        }

        @sideEffects(Pure)
        fn runInPure() -> Int {
            var localA: Array<Int> := [0, 0, 0, 0]
            var localB: Array<Int> := [0, 0, 0, 0]
            {
                var ma := localA.asMutSlice()
                var mb := localB.asMutSlice()
                scopedRun2(
                    invocation fillWith(mut ma, 10),
                    invocation fillWith(mut mb, 100)
                )
            }
            let s := localA.asSlice()
            let (a, b) := scopedJoin2(
                invocation sumView(s),
                invocation countView(s)
            )
            return a + b + localB.get(0) + localB.get(3)
        }

        fn main() {
            println(runInPure())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "253\n")
    }

    func testScopedDisjointSplitAtMutAndPreBoundInvocations() async throws {
        let source = header + """
        @sideEffects(Contained)
        fn fillWith(slice: mut MutSlice<Int>, base: Int) {
            var i := 0
            while i < slice.count() {
                slice.set(i, base + i)
                i := i + 1
            }
        }

        fn main() {
            var nums: Array<Int> := [0, 0, 0, 0]
            {
                let (var left, var right) := nums.splitAtMut(2)
                let invA := invocation fillWith(mut left, 10)
                let invB := invocation fillWith(mut right, 20)
                scopedRun2(take invA, take invB)
            }
            println(nums)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[10, 11, 20, 21]\n")
    }

    func testScopedFieldDisjointLocalStructBorrows() async throws {
        let source = header + """
        struct Pair {
            left: Int
            right: Int
        }
        @sideEffects(Contained) fn bumpCell(x: mut Int) { x := x + 1 }
        fn main() {
            var pair := Pair(left: 0, right: 0)
            {
                scopedRun2(
                    invocation bumpCell(mut pair.left),
                    invocation bumpCell(mut pair.right)
                )
            }
            println(pair.left + pair.right)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n")
    }

    func testScopedRejectsOverlappingBorrowsInlineAndPreBound() async throws {
        await assertCompileError(header + """
        @sideEffects(Contained)
        fn fillWith(slice: mut MutSlice<Int>, base: Int) {
            var i := 0
            while i < slice.count() {
                slice.set(i, base + i)
                i := i + 1
            }
        }
        fn main() {
            var nums: Array<Int> := [0, 0]
            var a := nums.asMutSlice()
            scopedRun2(
                invocation fillWith(mut a, 1),
                invocation fillWith(mut a, 2)
            )
        }
        """, matching: { if case .pointerError = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false }, containing: "conflicting")

        await assertCompileError(header + """
        @sideEffects(Contained)
        fn fillWith(slice: mut MutSlice<Int>, base: Int) {
            var i := 0
            while i < slice.count() {
                slice.set(i, base + i)
                i := i + 1
            }
        }
        fn main() {
            var nums: Array<Int> := [0, 0]
            var a := nums.asMutSlice()
            let invA := invocation fillWith(mut a, 1)
            let invB := invocation fillWith(mut a, 2)
            scopedRun2(take invA, take invB)
        }
        """, matching: { if case .pointerError = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Contained) fn fillWith(slice: mut MutSlice<Int>, base: Int) -> Int { return base }
        @sideEffects(Pure) fn countIt(slice: view MutSlice<Int>) -> Int = slice.count()
        fn main() {
            var nums: Array<Int> := [0, 0]
            var a := nums.asMutSlice()
            let _ := scopedJoin2(
                invocation fillWith(mut a, 1),
                invocation countIt(a)
            )
        }
        """, matching: { if case .pointerError = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })
    }

    func testScopedRunRecursiveSplitAndThreeFourArities() async throws {
        let source = header + """
        @sideEffects(Contained)
        fn fillRec(slice: mut MutSlice<Int>, base: Int) {
            if slice.count() <= 1 {
                if slice.count() == 1 {
                    slice.set(0, base)
                }
                return
            }
            let (var left, var right) := slice.splitAtMut(slice.count() div 2)
            let leftCount := left.count()
            scopedRun2(
                invocation fillRec(mut left, base),
                invocation fillRec(mut right, base + leftCount)
            )
        }

        @sideEffects(Contained)
        fn bump(x: mut Int) { x := x + 1 }

        @sideEffects(Pure)
        fn addOne(x: view Int) -> Int = Int(x) + 1

        fn main() {
            var nums: Array<Int> := [0, 0, 0, 0, 0, 0, 0, 0]
            {
                var ms := nums.asMutSlice()
                fillRec(mut ms, 10)
            }
            println(nums)

            var a := 1
            var b := 2
            var c := 3
            var d := 4
            scopedRun4(
                invocation bump(mut a),
                invocation bump(mut b),
                invocation bump(mut c),
                invocation bump(mut d)
            )
            let (w, x, y) := scopedJoin3(
                invocation addOne(a),
                invocation addOne(b),
                invocation addOne(c)
            )
            let (p, q, r, s) := scopedJoin4(
                invocation addOne(a),
                invocation addOne(b),
                invocation addOne(c),
                invocation addOne(d)
            )
            println(w + x + y + p + q + r + s)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "[10, 11, 12, 13, 14, 15, 16, 17]\n30\n")
    }

    func testScopedRejectsNestedHandlesSyncAndAmbientDeinitCaptures() async throws {
        await assertCompileError(header + """
        @sideEffects(Pure) fn one() -> Int = 1
        @sideEffects(Contained) fn usePending(take p: single const ptr Pending<Int>) -> Int = collect(take p)
        fn main() {
            let p := offload(invocation one())
            let _ := scopedJoin2(invocation usePending(take p), invocation one())
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; return false }, containing: "Pending")

        await assertCompileError(header + """
        synchronized object Gate {
            var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        @sideEffects(Contained) fn touch(c: sync const ptr Gate) -> Int = 1
        fn main() {
            let gate := Gate()
            let _ := scopedJoin2(invocation touch(gate), invocation touch(gate))
        }
        """, matching: { if case .sideEffectNotPermitted = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        struct Noisy {
            deinit { println("ambient-drop") }
        }
        @sideEffects(Contained) fn consume(b: Noisy) {}
        fn main() {
            scopedRun2(invocation consume(Noisy()), invocation consume(Noisy()))
        }
        """, matching: { if case .comptimeError = $0.kind { return true }; if case .sideEffectNotPermitted = $0.kind { return true }; return false }, containing: "ambient")
    }

    func testScopedTrapPriorityAndPureMonitorComptime() async throws {
        let source = header + """
        @sideEffects(Pure)
        fn trapFirst() -> Int {
            panic("scoped-first")
            return 1
        }

        @sideEffects(Pure)
        fn trapSecond() -> Int {
            panic("scoped-second")
            return 2
        }

        @sideEffects(Pure)
        fn addOne(x: view Int) -> Int = Int(x) + 1

        @sideEffects(Contained)
        fn bumpOne(x: mut Int) { x := x + 1 }

        @sideEffects(Pure)
        fn runAtComptime() -> Int {
            var a := 10
            var b := 20
            scopedRun2(invocation bumpOne(mut a), invocation bumpOne(mut b))
            let (x, y) := scopedJoin2(invocation addOne(a), invocation addOne(b))
            return x + y
        }

        synchronized object Gate {
            var total: Int := 0
            public fn init() {}
            public mutating fn run() -> Int {
                var a := 1
                var b := 2
                scopedRun2(invocation bumpOne(mut a), invocation bumpOne(mut b))
                self.total := a + b
                return self.total
            }
        }

        fn main() {
            println(comptime runAtComptime())
            let gate := Gate()
            println(gate.run())
            let (a, b) := scopedJoin2(invocation trapFirst(), invocation trapSecond())
            println(a + b)
        }
        """
        await assertRuntimeTrap(source, containing: "scoped-first")
    }

    func testScopedRejectsPureParameterMutationForbiddenReturnsAndCaptures() async throws {
        await assertCompileError(header + """
        @sideEffects(Contained)
        fn fillWith(slice: mut MutSlice<Int>, base: Int) {
            var i := 0
            while i < slice.count() {
                slice.set(i, base + i)
                i := i + 1
            }
        }
        @sideEffects(Pure)
        fn bad(nums: mut Array<Int>) {
            var ms := nums.asMutSlice()
            scopedRun2(invocation fillWith(mut ms, 1), invocation fillWith(mut ms, 2))
        }
        fn main() {}
        """, matching: { if case .pureViolation = $0.kind { return true }; if case .pointerError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Pure) fn noValue() {}
        @sideEffects(Pure) fn one() -> Int = 1
        fn main() {
            let _ := scopedJoin2(invocation noValue(), invocation one())
        }
        """, matching: { if case .voidVariable = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(IO.Console) fn loud() -> Int { println("x"); return 1 }
        @sideEffects(Pure) fn quiet() -> Int = 2
        fn main() {
            let _ := scopedJoin2(invocation loud(), invocation quiet())
        }
        """, matching: { if case .sideEffectNotPermitted = $0.kind { return true }; if case .typeMismatch = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false })

        await assertCompileError(header + """
        @sideEffects(Contained) fn bump(x: mut Int) { x := x + 1 }
        @sideEffects(Pure) fn one() -> Int = 1
        fn main() {
            var x := 0
            let _ := scopedRun2(invocation bump(mut x), invocation bump(mut x))
        }
        """, matching: { if case .pointerError = $0.kind { return true }; if case .comptimeError = $0.kind { return true }; return false }, containing: "conflicting")
    }
}
