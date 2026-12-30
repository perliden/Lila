import XCTest
@testable import LilaCompiler

final class LilaCallablesAndInvocationsV2Tests: LilaTestCase {
    private func assertMatchesVM(
        _ source: String,
        expectedOutput: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source, strictness: strictness)
        if let expectedOutput {
            XCTAssertEqual(vmIO.stdout, expectedOutput, "VM stdout mismatch", file: file, line: line)
        }
        let cResult = try LilaCBackend.compileAndRun(source: source, strictness: strictness)
        XCTAssertEqual(
            cResult.exitCode,
            0,
            "C binary exited non-zero.\nstderr:\n\(cResult.stderr)\nstdout:\n\(cResult.stdout)",
            file: file,
            line: line
        )
        XCTAssertEqual(cResult.stdout, vmIO.stdout, "stdout mismatch between C backend and LilaVM", file: file, line: line)
        XCTAssertEqual(cResult.stderr, vmIO.stderr, "stderr mismatch between C backend and LilaVM", file: file, line: line)
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        expectedLine: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        do {
            try LilaRunner.checkOnly(
                files: [LilaSourceFile(name: "main.lila", source: source)],
                strictness: strictness
            )
            XCTFail("Expected compile error for source:\n\(source)", file: file, line: line)
        } catch let err as LilaCompileError {
            if let expectedLine {
                XCTAssertEqual(
                    err.span?.line,
                    expectedLine,
                    "Expected error on line \(expectedLine), got \(err.span?.line.description ?? "nil") for: \(err)",
                    file: file,
                    line: line
                )
            }
            check(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Positive §9.1: CallableOnce closures (take buf / graph / tx)

    func testCallableOnceDirectExecuteLaunchAndOffload() async throws {
        let source = """
        open std.parallel { offload, collect }
        open std.convert { intToString }

        isolated object Graph {
            var total: Int
            public fn init(total: Int) { self.total := total }
            @effects(Pure)
            public fn value() -> Int = self.total
        }

        struct Buf {
            n: Int
            deinit {
                println("buf-drop:" ++ intToString(self.n))
            }
        }

        @effects(IO.Console)
        fn takeBuf(take b: single mut ptr Buf) -> Int = b.n * 2

        @effects(Contained)
        fn takeGraph(take g: single mut ptr Graph) -> Int = g.value() + 1

        fn main() {
            // 1. Direct (take f)() moving [take buf]
            let b1: single mut ptr Buf := Buf(n: 10)
            let f1 := fn [take b1] () -> Int = takeBuf(take b1)
            println((take f1)())

            // 2. execute(...) moving [take graph]
            let g1: single mut ptr Graph := Graph(20)
            let f2 := fn [take g1] () -> Int = takeGraph(take g1)
            println(execute(take f2))

            // 3. std.threads.launch(...) moving [take tx]
            let (tx, rx) := std.channels.oneshot.create<Int>()
            let h := std.threads.launch(@effects(Channels.Send) fn [take tx] () -> Int {
                let _ := std.channels.oneshot.send(take tx, 77)
                return 7
            })
            let _ := std.threads.join(take h)
            match std.channels.oneshot.recv(take rx) {
                std.channels.RecvResult.Value(v) => { println(v) }
                std.channels.RecvResult.Closed => { println(-1) }
            }

            // 4. std.parallel.offload(...) moving [take graph]
            let g2: single mut ptr Graph := Graph(30)
            let f3 := @effects(Contained) fn [take g2] () -> Int = takeGraph(take g2)
            let p := offload(take f3)
            println(collect(take p))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "buf-drop:10\n20\n21\n77\n31\n")
    }

    // MARK: - Positive §9.2: invocation targets (named fn, Adapts generic, Callable, CallableMut, CallableOnce)

    func testInvocationAllTargetKinds() async throws {
        let source = """
        open std.parallel { offload, collect, scopedJoin2 }

        @effects(Pure)
        fn addTwo(a: Int, b: Int) -> Int = a + b

        @effects(Contained, Adapts)
        fn applyWith<T, F: Callable(T) -> T>(x: T, f: F) -> T = f(x)

        struct BoxNum { v: Int }

        @effects(Pure)
        fn triple(x: Int) -> Int = x * 3

        @effects(Threads, Blocking)
        fn runAll() -> Int {
            // Named fn
            let r1 := execute(invocation addTwo(3, 4))

            // Instantiated Adapts generic
            let r2 := execute(invocation applyWith<Int, @effects(Pure) (Int) -> Int>(5, triple))

            // Callable closure
            let k := 10
            let cb := fn [k] (x: Int) -> Int = x + k
            let r3 := execute(invocation cb(6))

            // CallableMut with [mut outer] in execute and scopedJoin2
            var outer := 1
            var mutLocal := fn [mut outer] (d: Int) -> Int {
                outer := outer + d
                return outer
            }
            let r4 := execute(invocation (take mutLocal)(4))

            var outer2 := 10
            var mutScoped := fn [mut outer2] (d: Int) -> Int {
                outer2 := outer2 + d
                return outer2
            }
            let (s1, s2) := scopedJoin2(
                invocation (take mutScoped)(5),
                invocation addTwo(1, 2)
            )

            // CallableMut with [var count := 0] crossing launch and offload
            var mutLaunch := @effects(Contained) fn [var count := 0] (d: Int) -> Int {
                count := count + d
                return count
            }
            let th := std.threads.launch(invocation (take mutLaunch)(8))
            let r5 := std.threads.join(take th)

            var mutOffload := @effects(Contained) fn [var count := 0] (d: Int) -> Int {
                count := count + d
                return count
            }
            let p := offload(invocation (take mutOffload)(9))
            let r6 := collect(take p)

            // CallableOnce
            let s: single mut ptr BoxNum := BoxNum(v: 12)
            let onceCb := fn [take s] (d: Int) -> Int = s.v + d
            let r7 := execute(invocation (take onceCb)(3))

            return r1 + r2 + r3 + r4 + s1 + s2 + r5 + r6 + r7
        }

        fn main() {
            println(runAll())
        }
        """
        // 7 + 15 + 16 + 5 + 15 + 3 + 8 + 9 + 15 = 93
        try await assertMatchesVM(source, expectedOutput: "93\n")
    }

    // MARK: - Positive §9.3: Addressable !Copyable auto-borrow vs fresh rvalue

    func testInvocationNonCopyableAutoBorrowAndFreshRvalue() async throws {
        let source = """
        open std.parallel { offload, collect, scopedJoin2 }

        isolated object Graph {
            let score: Int
            public fn init(score: Int) { self.score := score }
            @effects(Pure)
            public fn value() -> Int = self.score
        }

        @effects(Pure)
        fn inspect(g: view Graph) -> Int = g.value()

        @effects(Contained)
        fn inspectOwned(take g: single mut ptr Graph) -> Int = g.value()

        fn main() {
            let g := Graph(41)
            let r1 := execute(invocation inspect(g))
            let (s1, s2) := scopedJoin2(invocation inspect(g), invocation inspect(g))

            let th := std.threads.launch(invocation inspectOwned(Graph(5)))
            let r2 := std.threads.join(take th)

            let p := offload(invocation inspectOwned(Graph(7)))
            let r3 := collect(take p)

            println(r1 + s1 + s2 + r2 + r3)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "135\n")
    }

    // MARK: - Positive §9.4: Sync-capturing unboxed closures

    func testSyncCapturingUnboxedClosures() async throws {
        let source = """
        synchronized object Counter {
            var n: Int := 0
            public fn init() {}
            public mutating fn inc() -> Int {
                self.n := self.n + 1
                return self.n
            }
            public fn get() -> Int = self.n
        }

        @effects(Sync.Write)
        fn worker(c: sync mut ptr Counter) -> Int = c.inc()

        fn main() {
            var counter := Counter()
            let f := @effects(Sync.Write) fn [counter] () -> Int = counter.inc()
            let a := f()

            let h1 := std.threads.launch(f)
            let b := std.threads.join(take h1)

            let h2 := std.threads.launch(take f)
            let c := std.threads.join(take h2)

            let h3 := std.threads.launch(invocation worker(counter))
            let d := std.threads.join(take h3)

            println(a + b + c + d)
            println(counter.get())
        }
        """
        try await assertMatchesVM(source, expectedOutput: "10\n4\n")
    }

    // MARK: - Positive §9.5: scopedJoin2 / scopedRun2 without take comptime

    func testScopedJoinAndRunInlineClosuresWithoutTakeComptime() async throws {
        let source = """
        open std.parallel { scopedJoin2, scopedRun2 }

        struct Pair {
            left: Int
            right: Int
        }

        fn main() {
            var pair := Pair(left: 1, right: 2)
            scopedRun2(
                fn [mut pair.left] () { pair.left := pair.left + 10 },
                fn [mut pair.right] () { pair.right := pair.right + 20 }
            )
            let nums: Array<Int> := [1, 2, 3, 4]
            let slice := nums.asSlice()
            let (sum, cnt) := scopedJoin2(
                fn [slice] () -> Int {
                    var t := 0
                    for x in slice { t := t + x }
                    return t
                },
                fn [slice] () -> Int = slice.count()
            )
            println(pair.left)
            println(pair.right)
            println(sum + cnt)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "11\n22\n14\n")
    }

    // MARK: - Positive §9.6: CallableMut on var f, withSlice, withMutSlice, std.collections, pipe.forEach

    func testCallableMutAcrossSlicesCollectionsAndPipeForEach() async throws {
        let source = """
        open std.parallel.pipe as pipe
        open std.collections { Array, map, filter, fold, any, all, find, countWhere, sortBy }

        isolated object Graph {
            var count: Int
            public fn init() { self.count := 0 }
            @effects(Contained)
            public mutating fn push(v: Int) { self.count := self.count + v }
            @effects(Pure)
            public fn total() -> Int = self.count
        }

        struct BoxVal {
            total: Int
        }

        fn main() {
            // var f with [var count := 0]
            var acc := fn [var count := 0] (x: Int) -> Int {
                count := count + x
                return count
            }
            println(acc(2))
            println(acc(5))

            // [mut sum] on withSlice and withMutSlice
            var nums: Array<Int> := [1, 2, 3, 4]
            var sum := 0
            nums.withSlice(0, 4, fn [mut sum] (w) {
                for x in w { sum := sum + x }
            })
            println(sum)

            var writes := 0
            nums.withMutSlice(1, 3, fn [mut writes] (var w) {
                w.set(0, w.get(0) + 10)
                writes := writes + 1
            })
            println(nums.get(1) + writes)

            // [take graph] and [take singleMutPtr] in CallableMut
            let g: Graph := Graph()
            var pushFn := fn [take g] (v: Int) -> Int {
                g.push(v)
                return g.total()
            }
            println(pushFn(3))
            println(pushFn(4))

            var boxPtr: single mut ptr BoxVal := BoxVal(total: 0)
            var boxFn := fn [take boxPtr] (v: Int) -> Int {
                boxPtr.total := boxPtr.total + v
                return boxPtr.total
            }
            println(boxFn(6))
            println(boxFn(1))

            // All 8 std.collections helpers with CallableMut [var seen := 0]
            let items: Array<Int> := [3, 1, 2]
            let mapped := map(items, fn [var seen := 0] (x: Int) -> Int { seen := seen + 1; return x + seen })
            let filtered := filter(items, fn [var seen := 0] (x: Int) -> Bool { seen := seen + 1; return x >= 2 and seen <= 3 })
            let folded := fold(items, 0, fn [var seen := 0] (a: Int, x: Int) -> Int { seen := seen + 1; return a + x + seen })
            let hasBig := any(items, fn [var seen := 0] (x: Int) -> Bool { seen := seen + 1; return x == 2 and seen > 0 })
            let allPos := all(items, fn [var seen := 0] (x: Int) -> Bool { seen := seen + 1; return x > 0 and seen > 0 })
            let found := find(items, fn [var seen := 0] (x: Int) -> Bool { seen := seen + 1; return seen == 2 })
            let cnt := countWhere(items, fn [var seen := 0] (x: Int) -> Bool { seen := seen + 1; return x > 1 })
            let sorted := sortBy(items, fn [var seen := 0] (a: Int, b: Int) -> Int { seen := seen + 1; return a - b })
            println(mapped.get(2))
            println(filtered.count())
            println(folded)
            println(hasBig and allPos)
            println(found.unwrapOr(-1))
            println(cnt)
            println(sorted.get(0))

            // pipe.forEach with CallableMut [var localSum := 0]
            var pipeIn: single mut ptr Array<Int> := Array<Int>()
            pipeIn.add(10)
            pipeIn.add(20)
            pipeIn.add(30)
            var pipeSeen := 0
            take pipeIn
                |> pipe.from()
                |> pipe.forEach(fn [var c := 0, mut pipeSeen] (x) {
                    c := c + 1
                    pipeSeen := pipeSeen + x + c
                })
            println(pipeSeen)
        }
        """
        try await assertMatchesVM(source, expectedOutput: "2\n7\n10\n13\n3\n7\n6\n7\n5\n2\n12\ntrue\n1\n2\n1\n66\n")
    }

    // MARK: - Positive §9.7: Adapts propagation, Pure-Read Conditions & Callable*(view P)

    func testAdaptsPropagationPureReadConditionsAndViewCompatibility() async throws {
        let source = """
        open std.collections { Array, any, all, map, filter, find, countWhere, fold, sortBy }
        open std.optional as opt
        open std.result as res
        open std.parallel as par

        @effects(Pure)
        fn isPositive(x: Int) -> Bool = x > 0

        @effects(Pure)
        fn doubleVal(x: Int) -> Int = x * 2

        @effects(Pure)
        fn purePipeline() -> Int {
            let xs: Array<Int> := [1, 2, 3]
            let m := map(xs, fn (x: Int) -> Int = x + 1)
            let f := filter(m, isPositive)
            let total := fold(f, 0, fn (a: Int, b: Int) -> Int = a + b)
            let o1: Optional<Int> := Some(5)
            let o2 := opt.filter(o1, isPositive)
            let o3 := opt.map(o2, fn (x: Int) -> Int = x + 1)
            let r1: Result<Int, Int> := Ok(4)
            let r2 := res.map(r1, fn (x: Int) -> Int = x * 2)
            let r3 := res.unwrapOrElse(r2, fn (e: Int) -> Int = e)
            return total + opt.unwrapOr(o3, 0) + r3
        }

        @effects(IO.Console)
        fn ioPipeline() {
            let xs: Array<Int> := [1, 2]
            let _ := map(xs, fn (x: Int) -> Int {
                println(x)
                return x
            })
        }

        fn main() {
            println(purePipeline())
            ioPipeline()

            // Pure-Read Conditions
            let k := 2
            let xs: Array<Int> := [1, 2, 3]
            if any(xs, fn [k] (x: Int) -> Bool = x > k) {
                println("any-ok")
            }
            let optInt: Optional<Int> := Some(9)
            if optInt.filter(fn (x: Int) -> Bool = x > 0).isSome() {
                println("opt-filter-ok")
            }

            // Callable*(view P) rule with named functions
            let kept := optInt.filter(isPositive)
            println(kept.unwrapOr(-1))
            let parMapped := par.map(xs.asSlice(), doubleVal)
            println(parMapped.get(2))
        }
        """
        // purePipeline: (2+3+4) + 6 + 8 = 23
        try await assertMatchesVM(source, expectedOutput: "23\n1\n2\nany-ok\nopt-filter-ok\n9\n6\n")
    }

    // MARK: - Positive §9.8: Optional & Result methods with [take fallback] on !Copyable payloads

    func testOptionalAndResultMethodsWithOwnedTakeFallback() async throws {
        let source = """
        open std.optional as opt
        open std.result as res

        isolated object Graph {
            let v: Int
            public fn init(v: Int) { self.v := v }
            @effects(Pure)
            public fn value() -> Int = self.v
        }

        fn main() {
            let fb1: single mut ptr Graph := Graph(11)
            let noneOpt: Optional<single mut ptr Graph> := None
            let g1 := noneOpt.unwrapOrElse(fn [take fb1] () -> single mut ptr Graph = take fb1)
            println(g1.value())

            let fb2: single mut ptr Graph := Graph(22)
            let noneOpt2: Optional<single mut ptr Graph> := None
            let o2 := noneOpt2.orElse(fn [take fb2] () -> Optional<single mut ptr Graph> = Some(take fb2))
            println(o2.unwrapOrElse(fn () -> single mut ptr Graph = Graph(0)).value())

            let someOpt: Optional<single mut ptr Graph> := Some(Graph(33))
            let filt := someOpt.filter(fn (g: view single mut ptr Graph) -> Bool = g.value() > 10)
            println(filt.isSome())

            let fb3: single mut ptr Graph := Graph(44)
            let errRes: Result<single mut ptr Graph, Int> := Err(9)
            let g3 := errRes.unwrapOrElse(fn [take fb3] (e: Int) -> single mut ptr Graph = take fb3)
            println(g3.value())

            // std.optional & std.result module helpers
            let oMap := opt.map(Some(Graph(5)), fn (take g: Graph) -> Int = g.value() * 2)
            println(oMap.unwrapOr(0))
            let oThen := opt.andThen(Some(Graph(6)), fn (take g: Graph) -> Optional<Int> = Some(g.value() + 1))
            println(oThen.unwrapOr(0))
            let emptyInt: Optional<Int> := None
            let oOr := opt.orElse(emptyInt, fn () -> Optional<Int> = Some(7))
            println(oOr.unwrapOr(0))

            let errInt: Result<Int, Int> := Err(3)
            let rMapErr := res.mapErr(take errInt, fn (e: Int) -> Int = e + 10)
            println(res.expectErr(rMapErr, "expected err"))
            let okGraph: Result<Graph, Int> := Ok(Graph(8))
            let rThen := res.andThen(take okGraph, fn (take g: Graph) -> Result<Int, Int> = Ok(g.value() + 2))
            println(res.expect(rThen, "expected ok"))
            let errInt2: Result<Int, Int> := Err(1)
            let rOr := res.orElse(take errInt2, fn (e: Int) -> Result<Int, Int> = Ok(e + 99))
            println(res.expect(rOr, "expected ok"))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "11\n22\ntrue\n44\n10\n7\n7\n13\n10\n100\n")
    }

    // MARK: - Positive §9.9: Plain fn ptr (Frozen, NoDeinit, sync, link, channels) + Debt 2 regression

    func testPlainFunctionPointerAndDebt2ErasedSeparation() async throws {
        let source = """
        open std.parallel { offload, collect }

        @effects(Pure)
        fn inc(x: Int) -> Int = x + 1

        @effects(Pure)
        fn applyFrozen<F: Frozen & NoDeinit>(f: F) -> Int = 1

        @effects(Pure)
        fn callPlainView(f: view (@effects(Pure) (Int) -> Int), x: Int) -> Int = f(x)

        @effects(Contained)
        fn callPlainSingle(take f: single const ptr (@effects(Pure) (Int) -> Int), x: Int) -> Int = f(x)

        synchronized object FnBox {
            let f: @effects(Pure) (Int) -> Int
            public fn init(f: @effects(Pure) (Int) -> Int) { self.f := f }
            public fn run(x: Int) -> Int = self.f(x)
        }

        isolated object Holder {
            let head: link Node
            public fn init(f: @effects(Pure) (Int) -> Int) {
                self.head := Node(cb: f)
            }
            @effects(Pure)
            public fn run(x: Int) -> Int = self.head.cb(x)
        } where {
            struct Node {
                cb: @effects(Pure) (Int) -> Int
            }
        }

        @effects(Pure)
        fn runPlain(f: @effects(Pure) (Int) -> Int, x: Int) -> Int = f(x)

        fn main() {
            let f: @effects(Pure) (Int) -> Int := inc
            println(applyFrozen(f))

            let shared: multiple const ptr (@effects(Pure) (Int) -> Int) := inc
            println(shared(4))

            let sb := FnBox(f)
            println(sb.run(5))

            let h := Holder(f)
            println(h.run(6))

            // Cross launch, offload, and channel
            let th := std.threads.launch(invocation runPlain(f, 7))
            println(std.threads.join(take th))

            let p := offload(invocation runPlain(f, 8))
            println(collect(take p))

            let (tx, rx) := std.channels.oneshot.create<@effects(Pure) (Int) -> Int>()
            let _ := std.channels.oneshot.send(take tx, f)
            match std.channels.oneshot.recv(take rx) {
                std.channels.RecvResult.Value(got) => { println(got(9)) }
                std.channels.RecvResult.Closed => { println(-1) }
            }

            // Debt 2 regression: parenthesized view ((Int) -> Int) and single const ptr ((Int) -> Int)
            println(callPlainView(f, 10))
            let fSingle: single const ptr (@effects(Pure) (Int) -> Int) := inc
            println(callPlainSingle(take fSingle, 11))
        }
        """
        try await assertMatchesVM(source, expectedOutput: "1\n5\n6\n7\n8\n9\n10\n11\n12\n")

        // Verify C backend emits plain LilaFnPtr_ (not LilaClosure) for view ((Int) -> Int) and single const ptr ((Int) -> Int)
        let debt2Only = """
        @effects(Pure)
        fn inc(x: Int) -> Int = x + 1

        @effects(Pure)
        fn callPlainView(f: view (@effects(Pure) (Int) -> Int), x: Int) -> Int = f(x)

        @effects(Contained)
        fn callPlainSingle(take f: single const ptr (@effects(Pure) (Int) -> Int), x: Int) -> Int = f(x)

        fn main() {
            let f: @effects(Pure) (Int) -> Int := inc
            println(callPlainView(f, 1))
            let fSingle: single const ptr (@effects(Pure) (Int) -> Int) := inc
            println(callPlainSingle(take fSingle, 2))
        }
        """
        let emittedC = try LilaCBackend.emitC(source: debt2Only)
        XCTAssertTrue(emittedC.contains("LilaFnPtr_"), "Expected plain LilaFnPtr_ in emitted C for parenthesized function pointers")
        XCTAssertFalse(emittedC.contains("LilaClosure"), "Did not expect boxed LilaClosure in emitted C for parenthesized plain function pointers")
    }

    // MARK: - Positive §9.10: Heterogeneous erased arrays (5 expected-type contexts + explicit take job + reverse drop)

    func testHeterogeneousErasedArraysAndFiveInvocationContexts() async throws {
        let source = """
        open std.convert { intToString }

        struct Track {
            id: Int
            deinit {
                println("drop:" ++ intToString(self.id))
            }
        }

        @effects(IO.Console)
        fn evalInv(take inv: single const ptr @effects(IO.Console) Invocation<Int>) -> Int = execute(take inv)

        @effects(IO.Console)
        fn makeInv(x: Int) -> single const ptr @effects(IO.Console) Invocation<Int> {
            // Context 1: return expression
            let t: single mut ptr Track := Track(id: x)
            return @effects(IO.Console) fn [take t] () -> Int = t.id * 10
        }

        @effects(IO.Console)
        fn main() {
            // Heterogeneous Array<single const ptr (Int) -> Int> with [take]
            let t1: single mut ptr Track := Track(id: 1)
            let t2: single mut ptr Track := Track(id: 2)
            let cbs: Array<single const ptr @effects(IO.Console) (Int) -> Int> := [
                @effects(IO.Console) fn [take t1] (x: Int) -> Int = x + t1.id,
                @effects(IO.Console) fn [take t2] (x: Int) -> Int = x + t2.id
            ]
            let c0 := cbs.at(0)
            let c1 := cbs.at(1)
            println(c0(10) + c1(20))

            // Context 2: let/var binding
            let invA: single const ptr @effects(IO.Console) Invocation<Int> := @effects(IO.Console) fn () -> Int = 100
            println(execute(take invA))

            // Context 3: call argument
            println(evalInv(@effects(IO.Console) fn () -> Int = 200))

            // Context 1 result
            let invR := makeInv(3)
            println(execute(take invR))

            // Context 4: array literal + Context 5: explicit take job boxing + reverse drop
            let t3: single mut ptr Track := Track(id: 30)
            let job := @effects(IO.Console) fn [take t3] () -> Int = t3.id
            let t4: single mut ptr Track := Track(id: 40)
            let jobs: Array<single const ptr @effects(IO.Console) Invocation<Int>> := [
                take job,
                @effects(IO.Console) fn [take t4] () -> Int = t4.id
            ]
            println(jobs.count())
        }
        """
        // jobs drops in reverse element order (40 then 30) or cbs drops after main
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertTrue(vmIO.stdout.contains("33\n100\n200\ndrop:3\n30\n2\n"), "Unexpected stdout: \(vmIO.stdout)")
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, "C stderr: \(cResult.stderr)")
        XCTAssertEqual(cResult.stdout, vmIO.stdout)
    }

    // MARK: - Positive §9.11: comptime parity, reflect queries, Debt 3 regression

    func testComptimeReflectAndDebt3CallerEffectsCacheKeying() async throws {
        let source = """
        @effects(Pure)
        fn plainFn(x: Int) -> Int = x + 1

        @effects(Contained)
        fn checkReflectTypes<F1, F2, F3>(f1: F1, f2: F2, take f3: F3) -> Bool {
            comptime {
                if not reflect.isUnboxedCallable(F1) or reflect.isFunction(F1) {
                    compileError("plainFn item should be unboxed callable")
                }
                let fnPtrT := reflect.typeOf(@effects(Pure) (Int) -> Int)
                if reflect.kind(fnPtrT) != "function" or not reflect.isFunction(fnPtrT) {
                    compileError("plain fn ptr type should be function")
                }
                if not reflect.isUnboxedCallable(F2) or reflect.isFunction(F2) {
                    compileError("unboxed closure reflect mismatch")
                }
                if reflect.fields(F2).count() != 1 {
                    compileError("expected 1 capture field")
                }
                if not reflect.isUnboxedCallable(F3) {
                    compileError("expected unboxed invocation callable")
                }
                if not reflect.isInvocation(reflect.pointee(reflect.typeOf(single const ptr @effects(Pure) Invocation<Int>))) {
                    compileError("expected erased invocation pointee")
                }
                let eT := reflect.typeOf(single const ptr @effects(Pure) (Int) -> Int)
                if reflect.kind(reflect.pointee(eT)) != "erasedClosure" {
                    compileError("expected erasedClosure pointee")
                }
                if reflect.isFunction(reflect.pointee(eT)) {
                    compileError("erasedClosure must not report isFunction")
                }
            }
            return true
        }

        @effects(Contained)
        fn inspectReflect() -> Bool {
            let k := 3
            let unboxed := fn [k] (x: Int) -> Int = x + k
            let inv := invocation plainFn(5)
            return checkReflectTypes(plainFn, unboxed, take inv)
        }

        // Debt 3 helper: direct and transitive comptime fn calling callerPermitsSideEffect
        comptime fn permitsConsole() -> Bool = reflect.callerPermitsSideEffect(ReflectSideEffect.IOConsole)

        @effects(Contained)
        fn checkDirect<T>(x: T) -> Int {
            comptime if reflect.callerPermitsSideEffect(ReflectSideEffect.IOConsole) {
                return 2
            } else {
                return 1
            }
        }

        @effects(Contained)
        fn checkViaHelper<T>(x: T) -> Int {
            comptime if permitsConsole() {
                return 20
            } else {
                return 10
            }
        }

        @effects(Pure)
        fn callFromPure() -> Int = checkDirect(0) + checkViaHelper(0)

        @effects(IO.Console)
        fn callFromIO() -> Int = checkDirect(0) + checkViaHelper(0)

        fn main() {
            println(comptime inspectReflect())
            println(callFromPure())
            println(callFromIO())
        }
        """
        try await assertMatchesVM(source, expectedOutput: "true\n11\n22\n")

        // Debt 3 negative case: same generic called from IO.Console (ok) then Pure (must fail, no cache collision)
        await assertCompileError("""
        @effects(Contained)
        fn requireConsole<T>(x: T) -> Int {
            comptime {
                if not reflect.callerPermitsSideEffect(ReflectSideEffect.IOConsole) {
                    compileError("caller must permit IO.Console")
                }
            }
            return 1
        }

        @effects(IO.Console)
        fn okCaller() -> Int = requireConsole(0)

        @effects(Pure)
        fn badCaller() -> Int = requireConsole(0)

        fn main() {
            let _ := okCaller()
            let _ := badCaller()
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("IO.Console"), "Unexpected message: \(msg)")
        }
    }

    // MARK: - Bug 1 Regression: valid offload followed by invalid offload in same process

    func testBug1NoStaleComptimeDeclCacheAcrossDifferentInvocations() async throws {
        let validSource = """
        open std.parallel { offload, collect }
        @effects(Pure) fn okFn(x: Int) -> Int = x + 1
        fn main() {
            let p := offload(invocation okFn(41))
            println(collect(take p))
        }
        """
        try await assertMatchesVM(validSource, expectedOutput: "42\n")

        await assertCompileError("""
        open std.parallel { offload }
        @effects(Contained) fn callFn(take f: single const ptr @effects(Pure) (Int) -> Int) -> Int = f(1)
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            let _ := offload(invocation callFn(take f))
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("erased closure"), "Unexpected message: \(msg)")
        }
    }

    // MARK: - Negative §9 (all 14 categories)

    func testNegativeCallableOnceAndMutUsage() async {
        // 1. Calling CallableOnce twice
        await assertCompileError("""
        struct Val { v: Int }
        @effects(Contained) fn consumeVal(take p: single mut ptr Val) -> Int = p.v
        fn main() {
            let s: single mut ptr Val := Val(v: 1)
            let f := fn [take s] () -> Int = consumeVal(take s)
            let _ := (take f)()
            let _ := (take f)()
        }
        """, expectedLine: 7) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError for double CallableOnce call, got \(err)")
            }
        }

        // 2. Calling CallableOnce without take
        await assertCompileError("""
        struct Val { v: Int }
        @effects(Contained) fn consumeVal(take p: single mut ptr Val) -> Int = p.v
        fn main() {
            let s: single mut ptr Val := Val(v: 1)
            let f := fn [take s] () -> Int = consumeVal(take s)
            let _ := f()
        }
        """, expectedLine: 6) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError for calling CallableOnce without take, got \(err)")
            }
        }

        // 3. Calling CallableMut on immutable let binding
        await assertCompileError("""
        fn main() {
            let f := fn [var c := 0] () -> Int {
                c := c + 1
                return c
            }
            let _ := f()
        }
        """, expectedLine: 6) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError for CallableMut on let, got \(err)")
            }
        }

        // 4. Mutating plain [x] copy capture
        await assertCompileError("""
        fn main() {
            let x := 1
            var f := fn [x] () -> Int {
                x := x + 1
                return x
            }
            let _ := f()
        }
        """) { err in
            guard case .closureError = err.kind else {
                return XCTFail("Expected closureError for mutating plain copy capture, got \(err)")
            }
        }

        // 5. [take arr] on Copyable Array<Int>
        await assertCompileError("""
        fn main() {
            let arr: Array<Int> := [1, 2]
            let f := fn [take arr] () -> Int = arr.count()
            let _ := (take f)()
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError for [take] on Copyable Array, got \(err)")
            }
            XCTAssertTrue(msg.contains("non-copyable"), "Unexpected message: \(msg)")
        }

        // 6. invocation mutCb(a) without take on named CallableMut
        await assertCompileError("""
        fn main() {
            var mutCb := fn [var c := 0] (x: Int) -> Int {
                c := c + x
                return c
            }
            let _ := execute(invocation mutCb(3))
        }
        """) { err in
            guard case .invalidInvocation(let msg) = err.kind else {
                return XCTFail("Expected invalidInvocation for invocation mutCb without take, got \(err)")
            }
            XCTAssertTrue(msg.contains("requires 'take'"), "Unexpected message: \(msg)")
        }

        // 7. Copying CallableMut closure
        await assertCompileError("""
        fn main() {
            var a := fn [var c := 0] () -> Int {
                c := c + 1
                return c
            }
            let b := a
            let _ := b
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError for copying CallableMut closure, got \(err)")
            }
        }

        // 8. Assigning capturing closure to plain (Int) -> Int
        await assertCompileError("""
        fn main() {
            let k := 5
            let f: (Int) -> Int := fn [k] (x: Int) -> Int = x + k
            let _ := f(1)
        }
        """) { err in
            guard case .closureError(let msg) = err.kind else {
                return XCTFail("Expected closureError, got \(err)")
            }
            XCTAssertTrue(msg.contains("plain function pointer"), "Unexpected message: \(msg)")
        }
    }

    func testNegativeConcurrencyErasedSyncAndBorrows() async {
        // 9. Erased single const ptr Invocation<R> / erased closure rejected by launch/offload/channels
        await assertCompileError("""
        open std.parallel { offload }
        @effects(Pure) fn one() -> Int = 1
        @effects(Contained) fn runInv(take inv: single const ptr @effects(Pure) Invocation<Int>) -> Int = execute(take inv)
        fn main() {
            let inv: single const ptr @effects(Pure) Invocation<Int> := invocation one()
            let _ := offload(invocation runInv(take inv))
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("invocation"), "Unexpected message: \(msg)")
        }

        await assertCompileError("""
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            let (tx, rx) := std.channels.oneshot.create<single const ptr @effects(Pure) (Int) -> Int>()
            let _ := std.channels.oneshot.send(take tx, take f)
            let _ := std.channels.oneshot.recv(take rx)
        }
        """) { err in
            guard case .comptimeError(let msg) = err.kind else {
                return XCTFail("Expected comptimeError, got \(err)")
            }
            XCTAssertTrue(msg.contains("erased closure"), "Unexpected message: \(msg)")
        }

        // 10. Sync-capturing closure rejected by single const ptr / offload / Pure-Read Condition
        await assertCompileError("""
        synchronized object C {
            var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        fn main() {
            let c := C()
            let f := @effects(Sync.Read) fn [c] () -> Int = c.get()
            let _: single const ptr @effects(Sync.Read) () -> Int := f
        }
        """) { err in
            switch err.kind {
            case .closureError, .pointerError:
                break
            default:
                XCTFail("Expected closureError/pointerError for boxing sync-capturing closure, got \(err)")
            }
        }

        await assertCompileError("""
        synchronized object C {
            var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        fn main() {
            let c := C()
            let f := @effects(Sync.Read) fn [c] () -> Bool = c.get() == 0
            if f() {
                println("bad")
            }
        }
        """) { err in
            switch err.kind {
            case .pureReadConditionViolation, .sideEffectNotPermitted, .closureError, .pointerError:
                break
            default:
                XCTFail("Expected pure-read/sync rejection, got \(err)")
            }
        }

        // 11. Explicit (take f)(...) inside Pure-Read Condition rejected
        await assertCompileError("""
        @effects(Pure) fn isZero(x: Int) -> Bool = x == 0
        fn main() {
            let f := isZero
            if (take f)(0) {
                println("bad")
            }
        }
        """) { err in
            guard case .pureViolation(let msg) = err.kind else {
                return XCTFail("Expected pureViolation, got \(err)")
            }
            XCTAssertTrue(msg.contains("consuming"), "Unexpected message: \(msg)")
        }

        // 12. Addressable !Copyable auto-borrowed invocation rejected by launch/offload
        await assertCompileError("""
        open std.parallel { offload }
        isolated object Graph {
            let v: Int
            public fn init(v: Int) { self.v := v }
            @effects(Pure) public fn value() -> Int = self.v
        }
        @effects(Pure) fn inspect(g: view Graph) -> Int = g.value()
        fn main() {
            let g := Graph(1)
            let _ := offload(invocation inspect(g))
        }
        """) { err in
            guard case .pointerError = err.kind else {
                return XCTFail("Expected pointerError for non-escapable auto-borrow in offload, got \(err)")
            }
        }

        // 13. Overlapping borrows across sibling scopedRun2 args
        await assertCompileError("""
        open std.parallel { scopedRun2 }
        @effects(Contained) fn mutA(xs: mut Array<Int>) {}
        @effects(Pure) fn readA(xs: view Array<Int>) {}
        fn main() {
            var nums: Array<Int> := [1, 2]
            scopedRun2(invocation mutA(mut nums), invocation readA(nums))
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                return XCTFail("Expected pointerError for overlapping borrows, got \(err)")
            }
            XCTAssertTrue(msg.contains("conflicting"), "Unexpected message: \(msg)")
        }
    }

    func testNegativeDeinitCeilingNoDeinitAndViewCompatGuards() async {
        // 14. Erased-capture deinit ceiling enforcement
        await assertCompileError("""
        var dropped: Int := 0
        struct GlobalDrop {
            deinit { dropped := dropped + 1 }
        }
        fn main() {
            let g: single mut ptr GlobalDrop := GlobalDrop()
            let _: single const ptr @effects(Contained) () -> Int := @effects(Contained) fn [take g] () -> Int = 1
        }
        """) { err in
            switch err.kind {
            case .sideEffectNotPermitted, .pureViolation, .closureError, .pointerError:
                break
            default:
                XCTFail("Expected deinit ceiling rejection, got \(err)")
            }
        }

        // single const ptr (Int) -> Int rejected by NoDeinit
        await assertCompileError("""
        @effects(Pure) fn reqNoDeinit<F: NoDeinit>(f: F) {}
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        fn main() {
            let f: single const ptr @effects(Pure) (Int) -> Int := inc
            reqNoDeinit(f)
        }
        """) { err in
            guard case .constraintNotSatisfied(_, "NoDeinit", "F") = err.kind else {
                return XCTFail("Expected constraintNotSatisfied(NoDeinit, F), got \(err)")
            }
        }

        // single const ptr (Int) -> Int rejected in synchronized object field
        await assertCompileError("""
        synchronized object BadBox {
            let f: single const ptr @effects(Pure) (Int) -> Int
            public fn init(take f: single const ptr @effects(Pure) (Int) -> Int) {
                self.f := take f
            }
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError(let msg) = err.kind else {
                return XCTFail("Expected synchronizedObjectError, got \(err)")
            }
            XCTAssertTrue(msg.contains("NoDeinit"), "Unexpected message: \(msg)")
        }

        // Callable*(view P) guard: concrete callable taking by-value sync-bearing P rejected
        await assertCompileError("""
        synchronized object Gate {
            var n: Int := 0
            public fn init() {}
            public fn get() -> Int = self.n
        }
        @effects(Contained)
        fn callView<P, F: Callable(view P) -> Int>(x: view P, f: F) -> Int = f(x)
        @effects(Pure)
        fn takeSync(g: sync const ptr Gate) -> Int = 1
        fn main() {
            let g := Gate()
            let _ := callView(g, takeSync)
        }
        """) { err in
            switch err.kind {
            case .constraintNotSatisfied, .typeMismatch, .pointerError:
                break
            default:
                XCTFail("Expected Callable(view P) sync guard rejection, got \(err)")
            }
        }
    }
}
