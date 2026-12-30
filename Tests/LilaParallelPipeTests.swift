import XCTest
@testable import LilaCompiler

final class LilaParallelPipeTests: LilaTestCase {
    private func run(_ source: String, buildMode: LilaBuildMode = .debug) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source, buildMode: buildMode)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError, check(compileError) else {
                XCTFail("Unexpected compile error: \(error)", file: file, line: line)
                return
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

    private let pipeImports = """
    open std.parallel.pipe as pipe
    open std.channels { RecvResult, SendResult }
    open std.channels.mpmc as mpmc
    open std.channels.mpmc { MpmcSender, MpmcReceiver }
    open std.collections { Array }
    """ + "\n"

    // MARK: - Must Accept & Run Correctly

    func testEndToEndForwardPipeChainWithMixedArgs() async throws {
        let source = pipeImports + """
        @effects(Contained)
        fn expand(x: Int) -> single mut ptr Array<Int> {
            var out: single mut ptr Array<Int> := Array<Int>()
            out.add(x)
            out.add(x * 10)
            return take out
        }

        @effects(Pure)
        fn bump(x: Int) -> Int = x + 1

        @effects(Pure)
        fn keepEven(x: Int) -> Optional<Int> {
            if x mod 2 == 0 {
                return Some(x)
            }
            return None
        }

        @effects(Pure)
        fn negate(x: Int) -> Int = -x

        fn main() {
            var raw: single mut ptr Array<Int> := Array<Int>()
            raw.add(1)
            raw.add(2)
            raw.add(3)
            let results := take raw
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.flatMap(expand)
                |> pipe.stage(bump, workers: 4, ordered: true, buffer: 8)
                |> pipe.filterMap(keepEven, ordered: true)
                |> pipe.stage(negate)
                |> pipe.collect()
            var total := 0
            var i := 0
            while i < results.count() {
                total := total + results.get(i)
                i := i + 1
            }
            println(results.count())
            println(total)
        }
        """
        let out = try await run(source)
        // Input: 1,2,3 -> expand: [1,10],[2,20],[3,30] -> bump: [2,11],[3,21],[4,31]
        // -> keepEven: [2],[],[4] -> negate: -2,-4 -> count=2, total=-6
        XCTAssertEqual(out, "2\n-6\n")
    }

    func testZeroCopyNonCopyableSingleMutPtrAndIsolatedObject() async throws {
        let source = pipeImports + """
        struct PlainRes {
            id: Int
            deinit {}
        }

        struct Item {
            id: Int
            deinit {
                println("drop-" ++ std.convert.intToString(self.id))
            }
        }

        isolated object BoxedGraph {
            var value: Int
            @effects(Pure)
            public fn init(value: Int) {
                self.value := value
            }
            @effects(Pure)
            public fn get() -> Int = self.value
            @effects(Contained)
            public mutating fn scale(k: Int) {
                self.value := self.value * k
            }
        }

        @effects(Contained)
        fn doubleRes(take item: single mut ptr PlainRes) -> single mut ptr Array<single mut ptr PlainRes> {
            var out: single mut ptr Array<single mut ptr PlainRes> := Array<single mut ptr PlainRes>()
            let id := item.id
            out.add(take item)
            if id mod 2 == 0 {
                let extra: single mut ptr PlainRes := PlainRes(id: id + 100)
                out.add(take extra)
            }
            return take out
        }

        @effects(Contained)
        fn keepSmallRes(take item: single mut ptr PlainRes) -> Optional<single mut ptr PlainRes> {
            if item.id < 100 {
                return Some(take item)
            }
            return None
        }

        @effects(Contained)
        fn duplicateItemIO(take item: single mut ptr Item) -> single mut ptr Item {
            return take item
        }

        @effects(Contained)
        fn transformGraph(take g: single mut ptr BoxedGraph) -> single mut ptr BoxedGraph {
            g.scale(3)
            return take g
        }

        @effects(Contained)
        fn readGraph(take g: single mut ptr BoxedGraph) -> Int = g.get()

        fn main() {
            var ress: single mut ptr Array<single mut ptr PlainRes> := Array<single mut ptr PlainRes>()
            var r1: single mut ptr PlainRes := PlainRes(id: 1)
            var r2: single mut ptr PlainRes := PlainRes(id: 2)
            ress.add(take r1)
            ress.add(take r2)

            let survivingRes := take ress
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.flatMap(doubleRes)
                |> pipe.filterMap(keepSmallRes)
                |> pipe.rebatch(batchSize: 4)
                |> pipe.collect()
            println("surviving=" ++ std.convert.intToString(survivingRes.count()))

            var items: single mut ptr Array<single mut ptr Item> := Array<single mut ptr Item>()
            var a: single mut ptr Item := Item(id: 1)
            var b: single mut ptr Item := Item(id: 2)
            var c: single mut ptr Item := Item(id: 3)
            items.add(take a)
            items.add(take b)
            items.add(take c)

            let kept := take items
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.stageIO(duplicateItemIO)
                |> pipe.takeN(count: 2)
            println("kept=" ++ std.convert.intToString(kept.count()))

            var graphs: single mut ptr Array<single mut ptr BoxedGraph> := Array<single mut ptr BoxedGraph>()
            var g1: single mut ptr BoxedGraph := BoxedGraph(value: 4)
            var g2: single mut ptr BoxedGraph := BoxedGraph(value: 7)
            graphs.add(take g1)
            graphs.add(take g2)
            let vals := take graphs
                |> pipe.from(buffer: 8)
                |> pipe.stage(transformGraph)
                |> pipe.stage(readGraph)
                |> pipe.collect()
            println(vals.get(0) + vals.get(1))
        }
        """
        let out = try await run(source)
        // Item 3 is dropped during takeN cancellation; items 1 and 2 drop when `kept` drops.
        XCTAssertTrue(out.contains("surviving=2\n"), "Expected surviving=2, got:\n\(out)")
        XCTAssertTrue(out.contains("kept=2\n"), "Expected kept=2, got:\n\(out)")
        XCTAssertTrue(out.contains("33\n"), "Expected graph sum 33, got:\n\(out)")
        let lines = out.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.filter { $0 == "drop-1" }.count, 1, "Item 1 must drop exactly once:\n\(out)")
        XCTAssertEqual(lines.filter { $0 == "drop-2" }.count, 1, "Item 2 must drop exactly once:\n\(out)")
        XCTAssertEqual(lines.filter { $0 == "drop-3" }.count, 1, "Item 3 must drop exactly once:\n\(out)")
    }

    func testAutoMicroBatchingExplicitBatchingZstAndRebatchFlush() async throws {
        let source = pipeImports + """
        struct DropZst {
            deinit {
                println("zst-drop")
            }
        }
        struct PlainZst {}

        @effects(Pure)
        fn addOne(x: Int) -> Int = x + 1

        @effects(Pure)
        fn scaleF(x: Float64) -> Float64 = x * 2.0

        @effects(Pure)
        fn tagStr(s: String) -> String = s ++ "!"

        @effects(Pure)
        fn mapZst(z: PlainZst) -> Int = 1

        @effects(IO.Console)
        fn mapDropZst(take z: DropZst) -> Int = 1

        fn main() {
            // Auto-batched Int (512 default) + rebatch partial flush
            var nums: single mut ptr Array<Int> := Array<Int>()
            var i := 0
            while i < 600 {
                nums.add(i)
                i := i + 1
            }
            let outNums := take nums
                |> pipe.from(buffer: 8, batchSize: 0)
                |> pipe.stage(addOne)
                |> pipe.rebatch(batchSize: 128)
                |> pipe.collect()
            var sum := 0
            i := 0
            while i < outNums.count() {
                sum := sum + outNums.get(i)
                i := i + 1
            }
            println(sum)

            // Auto-batched Float64
            var fs: single mut ptr Array<Float64> := Array<Float64>()
            fs.add(1.5)
            fs.add(2.5)
            let outFs := take fs
                |> pipe.from(buffer: 8)
                |> pipe.stage(scaleF)
                |> pipe.collect()
            println(outFs.get(0) + outFs.get(1))

            // String defaults to Single
            var ss: single mut ptr Array<String> := Array<String>()
            ss.add("hi")
            ss.add("yo")
            let outSs := take ss
                |> pipe.from(buffer: 8)
                |> pipe.stage(tagStr)
                |> pipe.collect()
            println(outSs.get(0) ++ "," ++ outSs.get(1))

            // Explicit batchSize: 16 on ZST and ZST with deinit
            var zs: single mut ptr Array<PlainZst> := Array<PlainZst>()
            zs.add(PlainZst())
            zs.add(PlainZst())
            zs.add(PlainZst())
            let outZs := take zs
                |> pipe.from(buffer: 4, batchSize: 16)
                |> pipe.stage(mapZst)
                |> pipe.collect()
            println(outZs.count())

            var dzs: single mut ptr Array<DropZst> := Array<DropZst>()
            dzs.add(DropZst())
            dzs.add(DropZst())
            let outDzs := take dzs
                |> pipe.from(buffer: 4, batchSize: 16)
                |> pipe.stageIO(mapDropZst)
                |> pipe.collect()
            println(outDzs.count())
        }
        """
        let out = try await run(source)
        let lines = out.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains("180300"), "Expected sum 180300, got:\n\(out)")
        XCTAssertTrue(lines.contains("8.0"), "Expected float sum 8.0, got:\n\(out)")
        XCTAssertTrue(lines.contains("hi!,yo!"), "Expected tagged strings, got:\n\(out)")
        XCTAssertTrue(lines.contains("3"), "Expected 3 plain ZSTs, got:\n\(out)")
        XCTAssertTrue(lines.contains("2"), "Expected 2 drop ZSTs, got:\n\(out)")
        XCTAssertEqual(lines.filter { $0 == "zst-drop" }.count, 2, "DropZst must drop exactly twice:\n\(out)")
    }

    func testStageWithSharedFrozenStructAndMultipleConstPtr() async throws {
        let source = pipeImports + """
        struct Schema {
            factor: Int
            offset: Int
        }

        @effects(Pure)
        fn applyPtr(x: Int, schema: multiple const ptr Schema) -> Int = x * schema.factor + schema.offset

        @effects(Pure)
        fn applyVal(x: Int, schema: Schema) -> Int = x * schema.factor + schema.offset

        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            var i := 1
            while i <= 5 {
                a.add(i)
                i := i + 1
            }
            let ptrSchema: multiple const ptr Schema := Schema(factor: 3, offset: 2)
            let r1 := take a
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.stage(fn [ptrSchema] (x) = applyPtr(x, ptrSchema), workers: 4, ordered: true)
                |> pipe.collect()
            println(std.convert.intToString(r1.get(0)) ++ "," ++ std.convert.intToString(r1.get(4)))

            var b: single mut ptr Array<Int> := Array<Int>()
            i := 1
            while i <= 5 {
                b.add(i)
                i := i + 1
            }
            let valSchema := Schema(factor: 2, offset: 1)
            let r2 := take b
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.stage(fn [valSchema] (x) = applyVal(x, valSchema), workers: 4, ordered: true)
                |> pipe.collect()
            println(std.convert.intToString(r2.get(0)) ++ "," ++ std.convert.intToString(r2.get(4)))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "5,17\n3,11\n")
    }

    func testBoundedWindowOrderingWithDropsAndVariableLatency() async throws {
        let source = pipeImports + """
        @effects(Contained)
        fn variableStage(x: Int) -> Int {
            // Burn more work on item 0 to force out-of-order completion.
            var spin := 0
            if x == 0 {
                while spin < 50000 {
                    spin := spin + 1
                }
            }
            return x
        }

        @effects(Pure)
        fn keepMultiplesOfThree(x: Int) -> Optional<Int> {
            if x mod 3 == 0 {
                return Some(x)
            }
            return None
        }

        @effects(Contained)
        fn expandEvensOnly(x: Int) -> single mut ptr Array<Int> {
            var out: single mut ptr Array<Int> := Array<Int>()
            if x mod 2 == 0 {
                out.add(x)
                out.add(x + 100)
            }
            return take out
        }

        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            var i := 0
            while i < 24 {
                items.add(i)
                i := i + 1
            }
            let out := take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(variableStage, workers: 4, ordered: true, buffer: 4)
                |> pipe.filterMap(keepMultiplesOfThree, workers: 4, ordered: true, buffer: 4)
                |> pipe.flatMap(expandEvensOnly, workers: 4, ordered: true, buffer: 4)
                |> pipe.collect()
            var s := ""
            i := 0
            while i < out.count() {
                if i > 0 { s := s ++ "," }
                s := s ++ std.convert.intToString(out.get(i))
                i := i + 1
            }
            println(s)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "0,100,6,106,12,112,18,118\n")
    }

    func testTakeNCancellationFromArrayAndExternalReceiver() async throws {
        let source = pipeImports + """
        struct Tracked {
            id: Int
            deinit {}
        }

        @effects(Pure)
        fn idInt(x: Int) -> Int = x

        @effects(Contained)
        fn getId(take t: single mut ptr Tracked) -> Int = t.id

        fn main() {
            var many: single mut ptr Array<Int> := Array<Int>()
            var i := 0
            while i < 100 {
                many.add(i)
                i := i + 1
            }
            let first5 := take many
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(idInt, workers: 2, ordered: true)
                |> pipe.takeN(count: 5)
            println(first5.count())
            println(first5.get(4))

            var zeroArr: single mut ptr Array<Int> := Array<Int>()
            zeroArr.add(1)
            zeroArr.add(2)
            let empty := take zeroArr
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.takeN(count: 0)
            println(empty.count())

            // Live external MpmcReceiver where producer is never closed: takeN must abort cleanly!
            let (extTx, extRx) := mpmc.bounded<Int>(4)
            let _ := extTx.trySend(10)
            let _ := extTx.trySend(20)
            let _ := extTx.trySend(30)
            let got := take extRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(idInt)
                |> pipe.takeN(count: 3)
            println(got.get(0) + got.get(1) + got.get(2))
            mpmc.closeSender(take extTx)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "5\n4\n0\n60\n")
    }

    func testUnusedPipeDeinitDiscardsTrapAndJoinsCleanly() async throws {
        let source = pipeImports + """
        @effects(Pure)
        fn boom(x: Int) -> Int {
            if x == 1 {
                panic("abandoned-boom")
            }
            return x
        }

        fn buildAndAbandon() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(0)
            items.add(1)
            items.add(2)
            let _ := take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(boom, workers: 2)
            // Dropped here without calling a terminal: cancels, joins, discards worker trap.
        }

        fn main() {
            buildAndAbandon()
            println("survived")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "survived\n")
    }

    func testRuntimeTrapPropagationFromStageFlatMapAndStageIO() async throws {
        let stageTrap = pipeImports + """
        @effects(Pure)
        fn explode(x: Int) -> Int {
            if x == 2 {
                panic("stage-boom")
            }
            return x
        }
        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            items.add(2)
            items.add(3)
            let _ := take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(explode, workers: 2)
                |> pipe.collect()
        }
        """
        await assertRuntimeTrap(stageTrap, containing: "stage-boom")

        let flatMapTrap = pipeImports + """
        @effects(Contained)
        fn badExpand(x: Int) -> single mut ptr Array<Int> {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(x)
            let _ := a.get(5)
            return take a
        }
        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            let _ := take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.flatMap(badExpand)
                |> pipe.takeN(count: 1)
        }
        """
        await assertRuntimeTrap(flatMapTrap, containing: "bounds")

        let stageIOTrap = pipeImports + """
        @effects(IO.Console)
        fn badIO(x: Int) -> Int {
            panic("io-boom")
        }
        @effects(IO.Console)
        fn noop(x: Int) {}
        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stageIO(badIO)
                |> pipe.forEach(noop)
        }
        """
        await assertRuntimeTrap(stageIOTrap, containing: "io-boom")

        let sinkTrap = pipeImports + """
        @effects(Pure)
        fn id(x: Int) -> Int = x
        @effects(IO.Console)
        fn badSink(x: Int) {
            if x == 2 {
                panic("sink-boom")
            }
        }
        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            items.add(2)
            items.add(3)
            items.add(4)
            take items
                |> pipe.from(buffer: 2, batchSize: 1)
                |> pipe.stage(id, workers: 2)
                |> pipe.forEach(badSink)
        }
        """
        await assertRuntimeTrap(sinkTrap, containing: "sink-boom")
    }

    func testStageIOAndForEach() async throws {
        let source = pipeImports + """
        @effects(IO.Console)
        fn enrich(x: Int) -> String {
            return "v=" ++ std.convert.intToString(x * 2)
        }

        @effects(IO.Console)
        fn emit(line: String) {
            println(line)
        }

        fn main() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            items.add(2)
            items.add(3)
            take items
                |> pipe.from(buffer: 8, batchSize: 1)
                |> pipe.stageIO(enrich, workers: 2, ordered: true)
                |> pipe.forEach(emit)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "v=2\nv=4\nv=6\n")
    }

    func testFromReceiverStageToReceiverRoundTripAndCancelOnDrop() async throws {
        let source = pipeImports + """
        @effects(Pure)
        fn mul10(x: Int) -> Int = x * 10

        fn main() {
            let (inTx, inRx) := mpmc.bounded<Int>(8)
            let _ := inTx.trySend(1)
            let _ := inTx.trySend(2)
            let _ := inTx.trySend(3)
            mpmc.closeSender(take inTx)

            let outRx := take inRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(mul10, workers: 2, ordered: true)
                |> pipe.toReceiver(buffer: 4)
            var sum := 0
            while true {
                match outRx.recv() {
                    RecvResult.Value(v) => { sum := sum + v }
                    RecvResult.Closed => { break }
                }
            }
            println(sum)

            // Drop returned receiver while adapter is parked on an open external receiver.
            let (openTx, openRx) := mpmc.bounded<Int>(4)
            let cancelRx := take openRx
                |> pipe.fromReceiver(buffer: 4)
                |> pipe.stage(mul10)
                |> pipe.toReceiver(buffer: 4)
            mpmc.closeReceiver(take cancelRx)
            mpmc.closeSender(take openTx)
            println("cancelled-ok")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "60\ncancelled-ok\n")
    }

    func testReflectDeinitSideEffectsOnPipe() async throws {
        let source = pipeImports + """
        fn main() {
            let effs := comptime reflect.deinitSideEffects(pipe.Pipe<Int>)
            println(effs.count())
            println(effs.get(0) == ReflectSideEffect.Channels)
            println(effs.get(1) == ReflectSideEffect.Threads)
            println(effs.get(2) == ReflectSideEffect.Blocking)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "3\ntrue\ntrue\ntrue\n")
    }

    // MARK: - Must Reject (Compile-Time)

    func testRejectsAmbientCallbackInDefaultStage() async {
        let source = pipeImports + """
        @effects(IO.Console)
        fn bad(x: Int) -> Int {
            println(x)
            return x
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(bad) |> pipe.collect()
        }
        """
        await assertCompileError(source) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }
    }

    func testRejectsGlobalsCallbackInStageIOAndForEach() async {
        let source = pipeImports + """
        var counter: Int := 0
        @effects(Globals.Write)
        fn bad(x: Int) {
            counter := x
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            take a |> pipe.from() |> pipe.forEach(bad)
        }
        """
        await assertCompileError(source) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }
    }

    func testNarrowedCallerAllowsAdaptingForEachButRejectsStageIO() async throws {
        let forEachSource = pipeImports + """
        @effects(IO.Console)
        fn sink(x: Int) { println(x) }

        @effects(IO.Console, Channels, Threads, Blocking)
        fn narrow() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(1)
            take a |> pipe.from() |> pipe.forEach(sink)
        }
        fn main() { narrow() }
        """
        let out = try await run(forEachSource)
        XCTAssertEqual(out, "1\n")

        let stageIOSource = pipeImports + """
        @effects(IO.Console)
        fn sink(x: Int) -> Int { return x }

        @effects(IO.Console, Channels, Threads, Blocking)
        fn narrow() {
            var a: single mut ptr Array<Int> := Array<Int>()
            take a |> pipe.from() |> pipe.stageIO(sink) |> pipe.collect()
        }
        fn main() { narrow() }
        """
        await assertCompileError(stageIOSource) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }
    }

    func testRejectsNonFrozenCtxInStageWith() async {
        let source = pipeImports + """
        struct NotFrozen {
            items: Array<Int>
            deinit {}
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            var nf := NotFrozen(items: Array<Int>())
            let _ := take a |> pipe.from() |> pipe.stage(fn [take nf] (x) = x) |> pipe.collect()
        }
        """
        await assertCompileError(source) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind {
                return param == "F"
            }
            return false
        }
    }

    func testRejectsExcludedAndNonTransferableTypes() async {
        let syncElem = pipeImports + """
        synchronized object Counter {
            var n: Int
            public fn init() { self.n := 0 }
        }
        fn main() {
            var a: single mut ptr Array<sync mut ptr Counter> := Array<sync mut ptr Counter>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(syncElem) { error in
            if case .pointerError(let msg) = error.kind {
                return msg.contains("sync")
            }
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("sync")
            }
            if case .closureError(let msg) = error.kind {
                return msg.contains("sync")
            }
            return false
        }

        let nestedPipe = pipeImports + """
        fn main() {
            var a: single mut ptr Array<single mut ptr pipe.Pipe<Int>> := Array<single mut ptr pipe.Pipe<Int>>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(nestedPipe) { error in
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("thread handle") || msg.contains("cannot cross threads")
            }
            return false
        }
    }

    func testRejectsPipeInsidePureAndComptime() async {
        let inPure = pipeImports + """
        @effects(Pure)
        fn bad() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        fn main() { bad() }
        """
        await assertCompileError(inPure) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            if case .pureViolation = error.kind { return true }
            return false
        }
    }

    func testRejectsTransitiveDeinitEffectLeak() async {
        let source = pipeImports + """
        struct DropConsole {
            x: Int
            deinit {
                println(self.x)
            }
        }
        @effects(Channels, Threads, Blocking)
        fn bad() {
            var a: single mut ptr Array<DropConsole> := Array<DropConsole>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        fn main() { bad() }
        """
        await assertCompileError(source) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }
    }

    func testRejectsPipeEqualityAndPrint() async {
        let eqSrc = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            var b: single mut ptr Array<Int> := Array<Int>()
            let p1 := take a |> pipe.from()
            let p2 := take b |> pipe.from()
            println(p1 == p2)
        }
        """
        await assertCompileError(eqSrc) { error in
            if case .typeMismatch = error.kind { return true }
            return false
        }
    }

    // MARK: - Must Trap (Runtime)

    func testRuntimeParameterValidationTraps() async {
        let negBuffer = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from(buffer: -1) |> pipe.collect()
        }
        """
        await assertRuntimeTrap(negBuffer, containing: "buffer")

        let negBatch = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from(batchSize: -2) |> pipe.collect()
        }
        """
        await assertRuntimeTrap(negBatch, containing: "batchSize")

        let zeroWorkers = pipeImports + """
        @effects(Pure)
        fn id(x: Int) -> Int = x
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(id, workers: 0) |> pipe.collect()
        }
        """
        await assertRuntimeTrap(zeroWorkers, containing: "workers")

        let negTakeN = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.takeN(count: -1)
        }
        """
        await assertRuntimeTrap(negTakeN, containing: "count")
    }

    func testRejectsAmbientCallbacksAcrossDefaultMiddleStages() async {
        // Blocking in stage with inline capture
        let blockingStageCapture = pipeImports + """
        @effects(Time, Blocking)
        fn slow(x: Int, k: Int) -> Int {
            std.time.sleep(std.time.durationFromMilliseconds(0))
            return x + k
        }
        fn main() {
            let k := 1
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(fn [k] (x: Int) -> Int = slow(x, k)) |> pipe.collect()
        }
        """
        await assertCompileError(blockingStageCapture) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }

        // Channels in filterMap
        let channelsFilterMap = pipeImports + """
        @effects(Channels)
        fn f(x: Int) -> Optional<Int> {
            let (tx, rx) := mpmc.bounded<Int>(1)
            mpmc.closeSender(take tx)
            mpmc.closeReceiver(take rx)
            return Some(x)
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.filterMap(f) |> pipe.collect()
        }
        """
        await assertCompileError(channelsFilterMap) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }

        // Threads in flatMap
        let threadsFlatMap = pipeImports + """
        @effects(Pure)
        fn worker() -> Int = 1
        @effects(Threads, Blocking)
        fn f(x: Int) -> single mut ptr Array<Int> {
            let h := std.threads.launch(invocation worker())
            let v := std.threads.join(take h)
            var out: single mut ptr Array<Int> := Array<Int>()
            out.add(x + v)
            return take out
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.flatMap(f) |> pipe.collect()
        }
        """
        await assertCompileError(threadsFlatMap) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }

        // Sync in stage
        let syncStage = pipeImports + """
        @effects(Sync.Read)
        fn f(x: Int) -> Int = x
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(f) |> pipe.collect()
        }
        """
        await assertCompileError(syncStage) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }

        // Globals in stage
        let globalsStage = pipeImports + """
        var g: Int := 0
        @effects(Globals.Read)
        fn f(x: Int) -> Int = x + g
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(f) |> pipe.collect()
        }
        """
        await assertCompileError(globalsStage) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }
    }

    func testRejectsGlobalsAndNarrowedCallerInStageIO() async {
        let globalsStageIO = pipeImports + """
        var g: Int := 0
        @effects(Globals.Write)
        fn bad(x: Int) -> Int {
            g := x
            return x
        }
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stageIO(bad) |> pipe.collect()
        }
        """
        await assertCompileError(globalsStageIO) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind { return param == "F" }
            return false
        }

        let narrowStageIO = pipeImports + """
        @effects(IO.Console)
        fn ioFn(x: Int) -> Int {
            println(x)
            return x
        }
        @effects(IO.Console, Channels, Threads, Blocking)
        fn narrow() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stageIO(ioFn) |> pipe.collect()
        }
        fn main() { narrow() }
        """
        await assertCompileError(narrowStageIO) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }
    }

    func testRejectsMoreExcludedAndNonTransferableTypes() async {
        let voidElem = pipeImports + """
        @effects(Pure)
        fn dropToVoid(x: Int) -> Void {}
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(dropToVoid) |> pipe.collect()
        }
        """
        await assertCompileError(voidElem) { error in
            if case .typeMismatch(let expected, let actual) = error.kind {
                return expected == "non-Void type" && actual == "Void"
            }
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("Void")
            }
            return false
        }

        let localSliceElem = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Slice<Int>> := Array<Slice<Int>>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(localSliceElem) { error in
            if case .pointerError = error.kind { return true }
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("Escapable") || msg.contains("cannot cross threads")
            }
            return false
        }

        let linkElem = pipeImports + """
        struct Leaf {
            id: Int
        }
        fn main() {
            var a: single mut ptr Array<link Leaf> := Array<link Leaf>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(linkElem) { error in
            if case .isolationError = error.kind { return true }
            if case .pointerError = error.kind { return true }
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("link") || msg.contains("isolated") || msg.contains("cannot cross threads")
            }
            return false
        }

        let invElem = pipeImports + """
        fn main() {
            var a: single mut ptr Array<single const ptr Invocation<Int>> := Array<single const ptr Invocation<Int>>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(invElem) { error in
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("Invocation") || msg.contains("cannot cross threads")
            }
            return false
        }

        let threadHandleElem = pipeImports + """
        fn main() {
            var a: single mut ptr Array<single const ptr LiThreadHandle<Int>> := Array<single const ptr LiThreadHandle<Int>>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(threadHandleElem) { error in
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("thread handle") || msg.contains("cannot cross threads")
            }
            return false
        }

        let capturingClosurePtr = pipeImports + """
        fn main() {
            var a: single mut ptr Array<single const ptr (Int) -> Int> := Array<single const ptr (Int) -> Int>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(capturingClosurePtr) { error in
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("erased closure type")
            }
            return false
        }

        let capturingClosureStage = pipeImports + """
        fn main() {
            var k := 10
            let f: single const ptr @effects(Contained) (Int) -> Int := @effects(Contained) fn [k](x: Int) -> Int = x + k
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(f) |> pipe.collect()
        }
        """
        await assertCompileError(capturingClosureStage) { error in
            if case .constraintNotSatisfied(_, _, let param) = error.kind {
                return param == "F"
            }
            return false
        }

        let globalsDeinit = pipeImports + """
        var droppedCount: Int := 0
        struct GlobalDrop {
            deinit {
                droppedCount := droppedCount + 1
            }
        }
        fn main() {
            var a: single mut ptr Array<GlobalDrop> := Array<GlobalDrop>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        """
        await assertCompileError(globalsDeinit) { error in
            if case .comptimeError(let msg) = error.kind {
                return msg.contains("Globals")
            }
            return false
        }
    }

    func testRejectsPipeInContainedSyncObjectAndComptime() async {
        let inContained = pipeImports + """
        @effects(Contained)
        fn bad() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.collect()
        }
        fn main() { bad() }
        """
        await assertCompileError(inContained) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let inSyncObj = pipeImports + """
        synchronized object BadSync {
            public fn init() {}
            public fn run() {
                var a: single mut ptr Array<Int> := Array<Int>()
                let _ := take a |> pipe.from() |> pipe.collect()
            }
        }
        fn main() {}
        """
        await assertCompileError(inSyncObj) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            if case .synchronizedObjectError = error.kind { return true }
            return false
        }

        let inComptime = pipeImports + """
        @effects(Pure)
        fn compute() -> Int {
            var a: single mut ptr Array<Int> := Array<Int>()
            let r := take a |> pipe.from() |> pipe.collect()
            return r.count()
        }
        fn main() {
            let n := comptime compute()
            println(n)
        }
        """
        await assertCompileError(inComptime) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            if case .pureViolation = error.kind { return true }
            if case .comptimeError = error.kind { return true }
            return false
        }
    }

    func testRejectsTransitiveDeinitEffectLeakMpmcSender() async {
        let dropSenderPipe = pipeImports + """
        @effects(Channels.Recv, Threads, Blocking)
        fn bad() {
            var a: single mut ptr Array<single mut ptr MpmcSender<Int>> := Array<single mut ptr MpmcSender<Int>>()
            let _ := take a |> pipe.from()
        }
        fn main() { bad() }
        """
        await assertCompileError(dropSenderPipe) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }

        let stageOverSender = pipeImports + """
        @effects(Contained)
        fn senderTag(take tx: single mut ptr MpmcSender<Int>) -> Int = 1
        @effects(Channels.Recv, Threads, Blocking)
        fn bad(take p: single mut ptr pipe.Pipe<single mut ptr MpmcSender<Int>>) -> Int {
            let out := take p |> pipe.stage(senderTag) |> pipe.collect()
            return out.count()
        }
        fn main() {}
        """
        await assertCompileError(stageOverSender) { error in
            if case .sideEffectNotPermitted = error.kind { return true }
            return false
        }
    }

    func testRejectsPositionalDefaultsOutOfOrderLabelsAndPrintPipe() async {
        let posDefault = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from(8) |> pipe.collect()
        }
        """
        await assertCompileError(posDefault) { error in
            if case .defaultedParameterPassedPositionally(let param) = error.kind {
                return param == "buffer"
            }
            return false
        }

        let outOfOrder = pipeImports + """
        @effects(Pure)
        fn id(x: Int) -> Int = x
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(id, ordered: true, workers: 2) |> pipe.collect()
        }
        """
        await assertCompileError(outOfOrder) { error in
            if case .outOfOrderArgumentLabel(let label, let expectedBefore) = error.kind {
                return label == "workers" && expectedBefore == "ordered"
            }
            return false
        }

        let printPipe = pipeImports + """
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            let p := take a |> pipe.from()
            println(take p)
        }
        """
        await assertCompileError(printPipe) { error in
            if case .pointerError = error.kind { return true }
            return false
        }
    }

    func testRuntimeParameterValidationTrapsAllCombinators() async {
        let cases: [(String, String)] = [
            ("buffer", """
            let (_, rx) := mpmc.bounded<Int>(1)
            let _ := take rx |> pipe.fromReceiver(buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(id, buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            let k := 1
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(fn [k] (x: Int) -> Int = idWith(x, k), buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.filterMap(keep, buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.flatMap(expand, buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.rebatch(buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stageIO(id, buffer: -1) |> pipe.collect()
            """),
            ("buffer", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let r := take a |> pipe.from() |> pipe.toReceiver(buffer: -1)
            mpmc.closeReceiver(take r)
            """),
            ("batchSize", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.rebatch(batchSize: -1) |> pipe.collect()
            """),
            ("workers", """
            let k := 1
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stage(fn [k] (x: Int) -> Int = idWith(x, k), workers: 0) |> pipe.collect()
            """),
            ("workers", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.filterMap(keep, workers: -2) |> pipe.collect()
            """),
            ("workers", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.flatMap(expand, workers: 0) |> pipe.collect()
            """),
            ("workers", """
            var a: single mut ptr Array<Int> := Array<Int>()
            let _ := take a |> pipe.from() |> pipe.stageIO(id, workers: 0) |> pipe.collect()
            """),
        ]
        for (expected, body) in cases {
            let src = pipeImports + """
            @effects(Pure) fn id(x: Int) -> Int = x
            @effects(Pure) fn idWith(x: Int, k: Int) -> Int = x + k
            @effects(Pure) fn keep(x: Int) -> Optional<Int> = Some(x)
            @effects(Contained) fn expand(x: Int) -> single mut ptr Array<Int> {
                var o: single mut ptr Array<Int> := Array<Int>()
                o.add(x)
                return take o
            }
            fn main() {
            \(body)
            }
            """
            await assertRuntimeTrap(src, containing: expected)
        }
    }

    func testRuntimeTrapPropagationIntegerOverflow() async {
        let overflowTrap = pipeImports + """
        @effects(Pure)
        fn boomOverflow(x: Int) -> Int = x + 1
        fn main() {
            var a: single mut ptr Array<Int> := Array<Int>()
            a.add(9223372036854775807)
            let _ := take a
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.stage(boomOverflow, workers: 2)
                |> pipe.collect()
        }
        """
        await assertThrowsAsync(try await run(overflowTrap)) { error in
            guard let runtimeError = error as? LilaRuntimeError,
                  case .integerOverflow = runtimeError.kind else {
                XCTFail("Expected integerOverflow runtime error, got \(error)")
                return
            }
        }
    }
}
