import XCTest
@testable import LilaCompiler

private final class MoveSliceOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func append(_ s: String) { lock.lock(); text += s; lock.unlock() }
    func read() -> String { lock.lock(); defer { lock.unlock() }; return text }
}

final class LilaMoveSliceTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertMatchesVM(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vm = try await LilaRunner.runAndCaptureIO(source: source)
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, "C exited \(c.exitCode)\nstderr:\n\(c.stderr)\nstdout:\n\(c.stdout)", file: file, line: line)
        XCTAssertEqual(c.stdout, vm.stdout, "stdout mismatch VM/C", file: file, line: line)
        XCTAssertEqual(c.stderr, vm.stderr, "stderr mismatch VM/C", file: file, line: line)
    }

    private func assertCompileError(
        _ source: String,
        kind check: (LilaCompileError.Kind) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try LilaRunner.checkOnly(
            files: [LilaSourceFile(name: "main.lila", source: source)]
        ), file: file, line: line) { error in
            guard let ce = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertNotNil(ce.span, "Expected SourceSpan on \(ce)", file: file, line: line)
            XCTAssertTrue(check(ce.kind), "Unexpected compile error kind: \(ce)", file: file, line: line)
        }
    }

    private func assertRuntimeTrapWithOutput(
        _ source: String,
        expectedOutput: String,
        expectedMessage: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let box = MoveSliceOutputBox()
        let runner = LilaRunner(output: { box.append($0) })
        do {
            _ = try await runner.run(source: source)
            XCTFail("Expected runtime trap", file: file, line: line)
        } catch let error as LilaRuntimeError {
            XCTAssertTrue(error.description.contains(expectedMessage), "Unexpected trap: \(error)", file: file, line: line)
            XCTAssertEqual(box.read(), expectedOutput, file: file, line: line)
        } catch {
            XCTFail("Expected LilaRuntimeError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Positive

    func testSequentialFIFODrainAndSourceEmpty() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        isolated object Graph {
            var n: Int := 0
            public mutating fn add(n: Int) { self.n := self.n + n }
            @effects(Pure)
            public fn size() -> Int = self.n
        }

        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4]
            var total := 0
            for x in takeMove(mut nums) {
                total := total + x
            }
            println(total)
            println(nums.isEmpty())

            var jobs: Array<single mut ptr Res> := [Res(1), Res(2), Res(3)]
            for job in takeMove(mut jobs) {
                println(job.id)
            }
            println(jobs.isEmpty())

            var graphs: Array<Graph> := [Graph(), Graph()]
            graphs.atMut(0).add(3)
            graphs.atMut(1).add(5)
            var gsum := 0
            for g in takeMove(mut graphs) {
                gsum := gsum + g.size()
            }
            println(gsum)
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "10\ntrue\n1\ndrop:1\n2\ndrop:2\n3\ndrop:3\ntrue\n8\n")
    }

    func testEmptyTakeMovePartialDrainAndSourceReuse() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        fn main() {
            var empty: Array<Int> := []
            let em := takeMove(mut empty)
            println(em.remaining())
            println(em.isEmpty())
            empty.add(7)
            println(empty)

            var jobs: Array<Res> := [Res(1), Res(2), Res(3)]
            for job in takeMove(mut jobs) {
                println("got:" ++ std.convert.toString(job.id))
                if job.id == 2 { break }
            }
            println("after")
            println(jobs.isEmpty())
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "0\ntrue\n[7]\ngot:1\ndrop:1\ngot:2\ndrop:2\ndrop:3\nafter\ntrue\n")
    }

    func testSplitBalancedAndSplitAtShapesAndOrder() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("d:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn drainSizes(take ms: MoveSlice<Int>) -> Array<Int> {
            var parts := splitBalanced(take ms, 4)
            var sizes := Array<Int>()
            while not parts.isEmpty() {
                var p := parts.remove(at: 0)
                let n := p.remaining()
                sizes.add(n)
                for _ in take p {}
            }
            return sizes
        }

        fn main() {
            var a: Array<Int> := [1,2,3,4,5,6,7,8,9,10]
            println(drainSizes(takeMove(mut a)))

            var b: Array<Int> := [1,2]
            var pb := splitBalanced(takeMove(mut b), 5)
            println(pb.count())
            var sizesB := Array<Int>()
            while not pb.isEmpty() {
                let p := pb.remove(at: 0)
                sizesB.add(p.remaining())
            }
            println(sizesB)

            var e: Array<Int> := []
            var pe := splitBalanced(takeMove(mut e), 4)
            println(pe.count())

            var c: Array<Int> := [1,2,3,4,5]
            let (var l, var r) := splitAt(takeMove(mut c), 0)
            println(l.isEmpty())
            println(r.remaining())
            var c2: Array<Int> := [1,2,3,4,5]
            let (var l2, var r2) := splitAt(takeMove(mut c2), 5)
            println(l2.remaining())
            println(r2.isEmpty())
            var c3: Array<Int> := [1,2,3,4,5]
            let (var l3, var r3) := splitAt(takeMove(mut c3), 2)
            println(l3.remaining())
            println(r3.remaining())

            var res: Array<Res> := [Res(1), Res(2), Res(3)]
            let (var rl, var rr) := splitAt(takeMove(mut res), 1)
            for _ in take rl {}
            for _ in take rr {}
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "[3, 3, 2, 2]\n2\n[1, 1]\n0\ntrue\n5\n5\ntrue\n2\n3\nd:1\nd:2\nd:3\n")
    }

    func testConsumeEachViewCallableMutAndNormalParity() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        fn main() {
            var arr: Array<Res> := [Res(1), Res(2), Res(3)]
            var total := 0
            consumeEachView(takeMove(mut arr), fn [var c := 0, mut total](x) {
                c := c + 1
                total := total + x.id + c
            })
            println(total)

            var plain: Array<Int> := [10, 20]
            var sum := 0
            consumeEachView(takeMove(mut plain), fn [mut sum](x) {
                sum := sum + x
            })
            println(sum)
        }
        """
        try await assertMatchesVM(source)
        // 1+2+3 + (1+2+3 for c) = 12
        let out = try await run(source)
        XCTAssertEqual(out, "drop:1\ndrop:2\ndrop:3\n12\n30\n")
    }

    func testZeroSizedTypesDrainSplitAndCleanup() async throws {
        let source = """
        open std.collections

        struct Empty {}
        struct EmptyDrop {
            deinit { println("ed") }
        }

        fn main() {
            var a: Array<Empty> := []
            a.add(Empty())
            a.add(Empty())
            var ms := takeMove(mut a)
            println(ms.remaining())
            var n := 0
            while not ms.isEmpty() {
                match ms.next() {
                    Some(_) => { n := n + 1 }
                    None => {}
                }
            }
            println(n)

            var b: Array<EmptyDrop> := []
            b.add(EmptyDrop())
            b.add(EmptyDrop())
            b.add(EmptyDrop())
            let parts := splitBalanced(takeMove(mut b), 2)
            println(parts.count())

            var c: Array<EmptyDrop> := []
            c.add(EmptyDrop())
            c.add(EmptyDrop())
            c.add(EmptyDrop())
            var cc := 0
            consumeEachView(takeMove(mut c), fn [mut cc](_x) {
                cc := cc + 1
            })
            println(cc)
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        // three EmptyDrop elements dropped once each via split cleanup; then three once via consumeEachView
        XCTAssertEqual(out, "2\n2\n2\ned\ned\ned\n3\ned\ned\ned\n")
    }

    func testErasedClosureCaptureReleasesOwnedRange() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        fn use(take f: single const ptr () -> Int) -> Int { return f() }

        fn main() {
            var arr: Array<Res> := [Res(1), Res(2)]
            let ms := takeMove(mut arr)
            let f: single const ptr () -> Int := fn [take ms]() -> Int = 1
            println(use(take f))
            println("after")
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "drop:2\ndrop:1\n1\nafter\n")
    }

    func testParallelWorkersThreadsAndChannelsWithMoveSlice() async throws {
        let source = """
        open std.collections
        open std.parallel
        open std.channels { RecvResult }
        open std.channels.mpmc as mpmc

        struct Work { id: Int }

        @effects(Contained)
        fn sumMove(take ms: MoveSlice<single mut ptr Work>) -> Int {
            var n := 0
            for w in take ms { n := n + w.id }
            return n
        }

        @effects(Contained)
        fn sumPlain(take ms: MoveSlice<Work>) -> Int {
            var n := 0
            for w in take ms { n := n + w.id }
            return n
        }

        fn main() {
            var ws: Array<single mut ptr Work> := [Work(id: 1), Work(id: 2), Work(id: 3), Work(id: 4)]
            let (var l1, var r1) := splitAt(takeMove(mut ws), 2)
            let h1 := offload(invocation sumMove(take l1))
            let h2 := offload(invocation sumMove(take r1))
            println(collect(take h1) + collect(take h2))

            var ps: Array<Work> := [Work(id: 5), Work(id: 6), Work(id: 7), Work(id: 8)]
            var parts := splitBalanced(takeMove(mut ps), 4)
            while not parts.isEmpty() {
                let p := parts.remove(at: 0)
                let h := std.threads.launch(invocation sumPlain(take p))
                println(std.threads.join(take h))
            }

            let (tx, rx) := mpmc.bounded<MoveSlice<Work>>(2)
            var cs: Array<Work> := [Work(id: 10), Work(id: 20)]
            let (var cl, var cr) := splitAt(takeMove(mut cs), 1)
            let _ := tx.send(take cl)
            let _ := tx.send(take cr)
            match rx.recv() {
                RecvResult.Value(part) => { println(sumPlain(take part)) }
                RecvResult.Closed => { println(-1) }
            }
            match rx.recv() {
                RecvResult.Value(part) => { println(sumPlain(take part)) }
                RecvResult.Closed => { println(-1) }
            }
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "10\n5\n6\n7\n8\n10\n20\n")
    }

    func testMoveSliceInStructFieldsAndChannelTransferWithSyncOrIsolatedElements() async throws {
        let source = """
        open std.collections
        open std.channels { RecvResult }
        open std.channels.mpmc as mpmc

        synchronized object Ctx {
            public let limit: Int := 1
        }
        struct Mixed {
            metrics: sync mut ptr Ctx,
            env: String
        }
        isolated object Graph {
            var n: Int := 0
            public mutating fn add(x: Int) { self.n := self.n + x }
            @effects(Pure)
            public fn size() -> Int = self.n
        }
        struct Holder {
            ms: MoveSlice<Int>
        }

        fn main() {
            var nums: Array<Int> := [1, 2, 3]
            let h := Holder(ms: takeMove(mut nums))
            println(h.ms.remaining())

            let (txm, rxm) := mpmc.bounded<MoveSlice<Mixed>>(1)
            var marr: Array<Mixed> := [Mixed(metrics: Ctx(), env: "a")]
            let _ := txm.send(takeMove(mut marr))
            match rxm.recv() {
                RecvResult.Value(part) => { println(part.isEmpty()) }
                RecvResult.Closed => { println("closed") }
            }

            let (txg, rxg) := mpmc.bounded<MoveSlice<Graph>>(1)
            var garr: Array<Graph> := [Graph(), Graph()]
            garr.atMut(0).add(4)
            garr.atMut(1).add(9)
            let _ := txg.send(takeMove(mut garr))
            match rxg.recv() {
                RecvResult.Value(part) => {
                    var total := 0
                    for g in take part { total := total + g.size() }
                    println(total)
                }
                RecvResult.Closed => { println("closed") }
            }
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "3\nfalse\n13\n")
    }

    func testParallelOffloadAcceptsMoveSliceOfBareIsolatedObject() async throws {
        let source = """
        open std.collections
        open std.parallel

        isolated object Graph {
            var n: Int := 0
            public mutating fn add(x: Int) { self.n := self.n + x }
            @effects(Pure)
            public fn size() -> Int = self.n
        }

        @effects(Contained)
        fn sumGraphs(take ms: MoveSlice<Graph>) -> Int {
            var total := 0
            for g in take ms { total := total + g.size() }
            return total
        }

        fn main() {
            var arr: Array<Graph> := [Graph(), Graph()]
            arr.atMut(0).add(4)
            arr.atMut(1).add(9)
            let h := offload(invocation sumGraphs(takeMove(mut arr)))
            println(collect(take h))
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "13\n")
    }

    func testReflectionCapabilitiesAndPureRules() async throws {
        let source = """
        open std.collections

        struct Plain { x: Int }

        comptime {
            assert(reflect.kind(MoveSlice<Plain>) == "object", "kind")
            assert(reflect.isEscapable(MoveSlice<Plain>), "escapable")
            assert(not reflect.isLocal(MoveSlice<Plain>), "local")
            assert(not reflect.isCopyable(MoveSlice<Plain>), "copyable")
            assert(not reflect.isNoDeinit(MoveSlice<Plain>), "nodeinit")
            assert(reflect.hasDeinit(MoveSlice<Plain>), "hasdeinit")
            assert(not reflect.isFrozen(MoveSlice<Plain>), "frozen")
            assert(reflect.isMoveSlice(MoveSlice<Plain>), "ismoveslice")
            assert(reflect.elementType(MoveSlice<Plain>) == reflect.typeOf(Plain), "elementType")
            let eff := reflect.deinitSideEffects(MoveSlice<Plain>)
            assert(eff.count() == 1, "effcount")
            assert(eff[0] == ReflectSideEffect.Contained, "deinitSideEffects")
        }

        @effects(Pure)
        fn pureFlow() -> Int {
            var arr: Array<Plain> := [Plain(x: 1), Plain(x: 2), Plain(x: 3), Plain(x: 4)]
            let ms := takeMove(mut arr)
            var parts := splitBalanced(take ms, 2)
            var total := 0
            while not parts.isEmpty() {
                var p := parts.remove(at: 0)
                while not p.isEmpty() {
                    match p.next() {
                        Some(v) => { total := total + v.x }
                        None => {}
                    }
                }
            }
            var arr2: Array<Plain> := [Plain(x: 5), Plain(x: 6)]
            consumeEachView(takeMove(mut arr2), fn [mut total](v) {
                total := total + v.x
            })
            return total
        }

        fn main() {
            println(pureFlow())
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            if not ms.isEmpty() and ms.remaining() == 2 {
                println("cond-ok")
            }
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "21\ncond-ok\n")
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0)
        XCTAssertEqual(c.stdout, "21\ncond-ok\n")
    }

    func testComptimeExecutionAndIRVerifier() async throws {
        let source = """
        open std.collections

        struct Plain { x: Int }

        comptime fn sumAll() -> Int {
            var arr: Array<Plain> := [Plain(x: 1), Plain(x: 2), Plain(x: 3)]
            var parts := splitBalanced(takeMove(mut arr), 2)
            var total := 0
            while not parts.isEmpty() {
                var p := parts.remove(at: 0)
                while not p.isEmpty() {
                    match p.next() {
                        Some(v) => { total := total + v.x }
                        None => {}
                    }
                }
            }
            return total
        }

        fn main() {
            println(comptime sumAll())
            var arr: Array<Int> := [1, 2, 3]
            var total := 0
            consumeEachView(takeMove(mut arr), fn [mut total](x) {
                total := total + x
            })
            println(total)
        }
        """
        let verified = try await SoundnessTestSupport.runAndVerify(source)
        XCTAssertEqual(verified.stdout, "6\n6\n")
        let out = try await run(source)
        XCTAssertEqual(out, "6\n6\n")
    }

    // MARK: - Runtime Traps

    func testRuntimeTrapsCleanSuffixInReverseOrder() async throws {
        let base = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        """
        let sb0 = base + """
        fn main() {
            var arr: Array<Res> := [Res(1), Res(2), Res(3)]
            let parts := splitBalanced(takeMove(mut arr), 0)
            println(parts.count())
        }
        """
        await assertRuntimeTrapWithOutput(sb0, expectedOutput: "drop:3\ndrop:2\ndrop:1\n", expectedMessage: "splitBalanced")
        let c0 = try LilaCBackend.compileAndRun(source: sb0)
        XCTAssertNotEqual(c0.exitCode, 0)
        XCTAssertEqual(c0.stdout, "drop:3\ndrop:2\ndrop:1\n")

        let sbNeg = base + """
        fn main() {
            var arr: Array<Res> := [Res(4), Res(5)]
            let parts := splitBalanced(takeMove(mut arr), -1)
            println(parts.count())
        }
        """
        await assertRuntimeTrapWithOutput(sbNeg, expectedOutput: "drop:5\ndrop:4\n", expectedMessage: "splitBalanced")

        let saNeg = base + """
        fn main() {
            var arr: Array<Res> := [Res(6), Res(7)]
            let (l, r) := splitAt(takeMove(mut arr), -1)
        }
        """
        await assertRuntimeTrapWithOutput(saNeg, expectedOutput: "drop:7\ndrop:6\n", expectedMessage: "splitAt")

        let saHigh = base + """
        fn main() {
            var arr: Array<Res> := [Res(8), Res(9)]
            let (l, r) := splitAt(takeMove(mut arr), 5)
        }
        """
        await assertRuntimeTrapWithOutput(saHigh, expectedOutput: "drop:9\ndrop:8\n", expectedMessage: "splitAt")
        let cHigh = try LilaCBackend.compileAndRun(source: saHigh)
        XCTAssertNotEqual(cHigh.exitCode, 0)
        XCTAssertEqual(cHigh.stdout, "drop:9\ndrop:8\n")
    }

    func testConsumeEachViewTrapCleanup() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        fn main() {
            var arr: Array<Res> := [Res(1), Res(2), Res(3)]
            consumeEachView(takeMove(mut arr), fn (x) {
                println("v:" ++ std.convert.toString(x.id))
                if x.id == 2 { panic("boom") }
            })
        }
        """
        await assertRuntimeTrapWithOutput(
            source,
            expectedOutput: "v:1\ndrop:1\nv:2\ndrop:3\ndrop:2\n",
            expectedMessage: "boom"
        )
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertNotEqual(c.exitCode, 0)
        XCTAssertEqual(c.stdout, "v:1\ndrop:1\nv:2\ndrop:3\ndrop:2\n")
        XCTAssertTrue(c.stderr.contains("boom"), "Unexpected C stderr: \(c.stderr)")
    }

    func testTakeMoveSourceArrayDropEffects() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn lift() -> MoveSlice<Res> {
            var arr: Array<Res> := [Res(1)]
            let ms := takeMove(mut arr)
            let empty := arr.isEmpty()
            if not empty { panic("expected empty source") }
            return take ms
        }

        fn main() {
            let ms := lift()
            println(ms.remaining())
            for r in take ms {
                println(r.id)
            }
        }
        """
        try await assertMatchesVM(source)
        let out = try await run(source)
        XCTAssertEqual(out, "1\n1\ndrop:1\n")

        // Re-populating the source array after takeMove makes its scope-exit
        // drop own the new elements again, so narrow effects must reject it.
        await assertCompileError("""
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn leaky() -> MoveSlice<Res> {
            var arr: Array<Res> := [Res(1)]
            let ms := takeMove(mut arr)
            arr.add(Res(2))
            return take ms
        }

        fn main() {}
        """) { kind in
            if case .sideEffectNotPermitted = kind { return true }
            return false
        }

        // A conditional repopulation also invalidates the emptied proof.
        await assertCompileError("""
        open std.collections

        struct Res {
            id: Int,
            deinit { println("drop:" ++ std.convert.toString(self.id)) }
        }

        @effects(Contained)
        fn maybeLeaky(flag: Bool) -> MoveSlice<Res> {
            var arr: Array<Res> := [Res(1)]
            let ms := takeMove(mut arr)
            if flag {
                arr.add(Res(2))
            }
            return take ms
        }

        fn main() {}
        """) { kind in
            if case .sideEffectNotPermitted = kind { return true }
            return false
        }
    }

    // MARK: - Negative Compile Time

    func testConsumeEachViewRejectsSyncElements() async throws {
        let base = """
        open std.collections

        synchronized object Ctx {
            public let limit: Int := 1
        }

        """
        let direct = base + """
        fn main() {
            var arr: Array<sync mut ptr Ctx> := [Ctx()]
            consumeEachView(takeMove(mut arr), fn (x) {})
        }
        """
        await assertCompileError(direct) { kind in
            if case .pointerError = kind { return true }
            return false
        }
        let structCase = """
        open std.collections

        synchronized object Ctx {
            public let limit: Int := 1
        }

        struct Mixed {
            metrics: sync mut ptr Ctx,
            env: String
        }
        fn main() {
            var arr: Array<Mixed> := [Mixed(metrics: Ctx(), env: "a")]
            consumeEachView(takeMove(mut arr), fn (x) { println(x.env) })
        }
        """
        await assertCompileError(structCase) { kind in
            if case .pointerError = kind { return true }
            return false
        }
        let arrayCase = """
        open std.collections

        synchronized object Ctx {
            public let limit: Int := 1
        }

        fn main() {
            var inner: Array<sync mut ptr Ctx> := [Ctx()]
            var outer: Array<Array<sync mut ptr Ctx>> := [inner]
            consumeEachView(takeMove(mut outer), fn (x) {})
        }
        """
        await assertCompileError(arrayCase) { kind in
            if case .pointerError = kind { return true }
            return false
        }
    }

    func testTakeMoveParameterArrayInPureRejected() async throws {
        await assertCompileError("""
        open std.collections
        @effects(Pure)
        fn bad(arr: Array<Int>) -> Int {
            let ms := takeMove(mut arr)
            return ms.remaining()
        }
        fn main() {}
        """) { kind in
            if case .pointerError = kind { return true }
            return false
        }
        await assertCompileError("""
        open std.collections
        @effects(Pure)
        fn bad(arr: mut Array<Int>) -> Int {
            let ms := takeMove(mut arr)
            return ms.remaining()
        }
        fn main() {}
        """) { kind in
            if case .pureViolation = kind { return true }
            return false
        }
    }

    func testTransitiveDropEffectsForMoveSlice() async throws {
        await assertCompileError("""
        open std.collections
        open std.channels.mpmc { MpmcSender }
        @effects(Contained)
        fn bad(take ms: MoveSlice<single mut ptr MpmcSender<Int>>) -> Int {
            return ms.remaining()
        }
        fn main() {}
        """) { kind in
            if case .sideEffectNotPermitted = kind { return true }
            return false
        }
        // With the required ambient effect the drop is accepted.
        _ = try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: """
        open std.collections
        open std.channels.mpmc { MpmcSender }
        @effects(Channels.Send)
        fn ok(take ms: MoveSlice<single mut ptr MpmcSender<Int>>) -> Int {
            return ms.remaining()
        }
        fn main() {}
        """)])
        // And offload rejects MoveSlice<T> when T has ambient deinit effects.
        await assertCompileError("""
        open std.collections
        open std.parallel
        open std.channels.mpmc { MpmcSender }
        @effects(Contained)
        fn pass(take ms: MoveSlice<single mut ptr MpmcSender<Int>>) -> MoveSlice<single mut ptr MpmcSender<Int>> {
            return take ms
        }
        fn main() {
            let (tx, rx) := std.channels.mpmc.bounded<Int>(1)
            var arr: Array<single mut ptr MpmcSender<Int>> := []
            arr.add(take tx)
            let ms := takeMove(mut arr)
            let h := offload(invocation pass(take ms))
            let got := collect(take h)
            println(got.isEmpty())
        }
        """) { kind in
            if case .sideEffectNotPermitted = kind { return true }
            if case .pureViolation = kind { return true }
            if case .typeMismatch = kind { return true }
            if case .comptimeError = kind { return true }
            return false
        }
        // Offload rejects containsSync element types inside MoveSlice.
        await assertCompileError("""
        open std.collections
        open std.parallel

        synchronized object Ctx {
            public let limit: Int := 1
        }

        struct Mixed {
            metrics: sync mut ptr Ctx,
            env: String
        }
        @effects(Contained)
        fn eat(take ms: MoveSlice<Mixed>) -> Int { return ms.remaining() }
        fn main() {
            var arr: Array<Mixed> := [Mixed(metrics: Ctx(), env: "a")]
            let ms := takeMove(mut arr)
            let h := offload(invocation eat(take ms))
            println(collect(take h))
        }
        """) { kind in
            if case .sideEffectNotPermitted = kind { return true }
            if case .pointerError = kind { return true }
            if case .comptimeError = kind { return true }
            return false
        }
    }

    func testCompileTimeExclusionsAndDiagnostics() async throws {
        let exclusions = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            let p: multiple const ptr MoveSlice<Int> := ms
        }
        """
        await assertCompileError(exclusions) { kind in
            if case .pointerError = kind { return true }
            return false
        }
        let syncField = """
        open std.collections
        synchronized object S { public let ms: MoveSlice<Int> }
        fn main() {}
        """
        await assertCompileError(syncField) { kind in
            if case .synchronizedObjectError = kind { return true }
            return false
        }
        let printErr = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            println(ms)
        }
        """
        await assertCompileError(printErr) { kind in
            if case .typeMismatch = kind { return true }
            return false
        }
        let fmtErr = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            println(fmt"{ms}")
        }
        """
        await assertCompileError(fmtErr) { kind in
            if case .typeMismatch = kind { return true }
            return false
        }
        let debugErr = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            Debug.println(ms)
        }
        """
        await assertCompileError(debugErr) { kind in
            if case .typeMismatch = kind { return true }
            return false
        }
        let eqErr = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            let ms := takeMove(mut arr)
            if ms == ms { println("eq") }
        }
        """
        await assertCompileError(eqErr) { kind in
            if case .typeMismatch = kind { return true }
            return false
        }
        let pureReadNext = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            var ms := takeMove(mut arr)
            if ms.next().isSome() { println("x") }
        }
        """
        await assertCompileError(pureReadNext) { kind in
            if case .pureReadConditionViolation = kind { return true }
            return false
        }
        let pureReadTakeMove = """
        open std.collections
        fn main() {
            var arr: Array<Int> := [1, 2]
            if takeMove(mut arr).isEmpty() { println("x") }
        }
        """
        await assertCompileError(pureReadTakeMove) { kind in
            if case .pureReadConditionViolation = kind { return true }
            return false
        }
        let pureAmbientDrop = """
        open std.collections
        struct Res {
            id: Int,
            deinit { println("d") }
        }
        @effects(Pure)
        fn bad() -> Int {
            var arr: Array<Res> := [Res(id: 1)]
            let ms := takeMove(mut arr)
            return ms.remaining()
        }
        fn main() {}
        """
        await assertCompileError(pureAmbientDrop) { kind in
            if case .pureViolation = kind { return true }
            return false
        }
    }
}
