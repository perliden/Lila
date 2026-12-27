import XCTest
@testable import LilaCompiler

final class LilaGeneralizedTakeAndConsumingMethodsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertMatchesVM(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmIO = try await LilaRunner.runAndCaptureIO(source: source)
        let cResult = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(cResult.exitCode, 0, "C binary exited non-zero.\nstderr:\n\(cResult.stderr)\nstdout:\n\(cResult.stdout)", file: file, line: line)
        XCTAssertEqual(cResult.stdout, vmIO.stdout, "stdout mismatch between C backend and LilaVM", file: file, line: line)
        XCTAssertEqual(cResult.stderr, vmIO.stderr, "stderr mismatch between C backend and LilaVM", file: file, line: line)
    }

    private func assertPointerError(
        _ source: String,
        containing substring: String? = nil,
        requireSpan: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pointerError(let msg) = typedErr.kind else {
                XCTFail("Expected pointerError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected pointerError containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
            if requireSpan {
                XCTAssertNotNil(typedErr.span, "Expected SourceSpan on pointerError: \(msg)", file: file, line: line)
            }
        }
    }

    private func assertTypeMismatch(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .typeMismatch = typedErr.kind else {
                XCTFail("Expected typeMismatch, got: \(error)", file: file, line: line)
                return
            }
        }
    }

    private func assertSyncError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .synchronizedObjectError(let msg) = typedErr.kind else {
                XCTFail("Expected synchronizedObjectError, got: \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    msg.contains(sub),
                    "Expected synchronizedObjectError containing '\(sub)', got: \(msg)",
                    file: file,
                    line: line
                )
            }
            XCTAssertNotNil(typedErr.span, "Expected SourceSpan on synchronizedObjectError", file: file, line: line)
        }
    }

    private func assertPureReadViolation(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .pureReadConditionViolation = typedErr.kind else {
                XCTFail("Expected pureReadConditionViolation, got: \(error)", file: file, line: line)
                return
            }
            XCTAssertNotNil(typedErr.span, "Expected SourceSpan on pureReadConditionViolation: \(typedErr)", file: file, line: line)
        }
    }

    // MARK: - Positive Tests

    func testStackMovableIsolatedObjectReturnBoxAndChannel() async throws {
        let source = """
        open std.channels { channel, RecvResult }

        isolated object Graph {
            var count: Int := 0
            public mutating fn addNode() {
                self.count := self.count + 1
            }
            public fn size() -> Int = self.count
        }

        fn buildGraph() -> Graph {
            var g: Graph := Graph()
            g.addNode()
            g.addNode()
            return take g
        }

        fn readBoxed(p: view Graph) -> Int = p.size()

        fn main() {
            var g := buildGraph()
            let boxed: single mut ptr Graph := take g
            println(readBoxed(boxed))

            let (var tx, var rx) := channel.bounded<Graph>(1)
            let g2 := buildGraph()
            let _ := tx.send(take g2)
            match rx.recv() {
                RecvResult.Value(got) => { println(got.size()) }
                RecvResult.Closed => { println(-1) }
            }
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n2\n")
        try await assertMatchesVM(source)
    }

    func testBareIsolatedObjectAcrossThreads() async throws {
        let source = """
        isolated object Payload {
            var v: Int := 0
            public mutating fn bump(n: Int) { self.v := self.v + n }
            public fn get() -> Int = self.v
        }

        fn worker(take p: Payload) -> Payload {
            var mp := take p
            mp.bump(30)
            return take mp
        }

        fn main() {
            let p := Payload(v: 12)
            let h := std.threads.launch(invocation worker(take p))
            let done := std.threads.join(take h)
            println(done.get())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "42\n")
        try await assertMatchesVM(source)
    }

    func testDeinitStructWholeValueTakeTupleDestructureAndTryTake() async throws {
        let source = """
        open std.convert { intToString }

        struct Token {
            id: Int,
            deinit {
                println("drop:" ++ intToString(self.id))
            }
        }

        struct IoErr { code: Int }

        fn consumeToken(take t: Token) -> Int = t.id

        fn openToken(ok: Bool, id: Int) -> Result<Token, IoErr> {
            if ok {
                return Ok(Token(id: id))
            }
            return Err(IoErr(code: 99))
        }

        fn tryTakeFlow(ok: Bool) -> Result<Int, IoErr> {
            let res := openToken(ok, 7)
            let tok := try (take res)
            return Ok(consumeToken(take tok))
        }

        fn tryTakeUnparenFlow(ok: Bool) -> Result<Int, IoErr> {
            let res := openToken(ok, 8)
            let tok := try take res
            return Ok(consumeToken(take tok))
        }

        fn main() {
            let pair := (Token(id: 1), Token(id: 2))
            let (a, b) := take pair
            println(consumeToken(take a) + consumeToken(take b))

            match tryTakeFlow(true) {
                Ok(v) => { println("ok:" ++ intToString(v)) }
                Err(e) => { println("err:" ++ intToString(e.code)) }
            }
            match tryTakeFlow(false) {
                Ok(v) => { println("ok:" ++ intToString(v)) }
                Err(e) => { println("err:" ++ intToString(e.code)) }
            }
            match tryTakeUnparenFlow(true) {
                Ok(v) => { println("ok2:" ++ intToString(v)) }
                Err(e) => { println("err2:" ++ intToString(e.code)) }
            }
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "drop:1\ndrop:2\n3\ndrop:7\nok:7\nerr:99\ndrop:8\nok2:8\n")
        try await assertMatchesVM(source)
    }

    func testConditionalMoveDropFlagsNormalEarlyReturnAndBreak() async throws {
        let source = """
        open std.convert { intToString }

        object Guard {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            deinit { println("drop:" ++ intToString(self.id)) }
        }

        fn sink(take g: Guard) {
            println("sink:" ++ intToString(g.id))
        }

        fn normalExit(cond: Bool, id: Int) {
            let g := Guard(id: id)
            if cond {
                sink(take g)
            }
        }

        fn earlyReturn(cond: Bool, id: Int) -> Int {
            let g := Guard(id: id)
            if cond {
                sink(take g)
                return 1
            }
            return 0
        }

        fn breakExit(cond: Bool, id: Int) {
            var i := 0
            while i < 1 {
                let g := Guard(id: id)
                if cond {
                    sink(take g)
                    break
                }
                break
            }
        }

        fn main() {
            normalExit(true, 1)
            normalExit(false, 2)
            let _ := earlyReturn(true, 3)
            let _ := earlyReturn(false, 4)
            breakExit(true, 5)
            breakExit(false, 6)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "sink:1\ndrop:1\ndrop:2\nsink:3\ndrop:3\ndrop:4\nsink:5\ndrop:5\ndrop:6\n")
        try await assertMatchesVM(source)
    }

    func testConditionalMoveDropFlagOnRuntimeTrap() async throws {
        let source = """
        open std.convert { intToString }
        open std.assert { panic }

        object Guard {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            deinit { println("drop:" ++ intToString(self.id)) }
        }
        fn sink(take g: Guard) { println("sink:" ++ intToString(g.id)) }
        fn runCase(cond: Bool) {
            let g := Guard(id: 9)
            if cond {
                sink(take g)
            }
            panic("boom")
        }
        fn main() {
            runCase(false)
        }
        """
        // Safe because `buffer` is exclusively accessed while holding `lock`.
        final class OutputCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = ""
            func append(_ text: String) {
                lock.lock(); defer { lock.unlock() }
                buffer.append(text)
            }
            func value() -> String {
                lock.lock(); defer { lock.unlock() }
                return buffer
            }
        }

        func runExpectingTrap(_ code: String) async -> String {
            let outCollector = OutputCapture()
            let host = LilaRuntimeHost(output: { text in outCollector.append(text) })
            let runner = LilaRunner(runtimeHost: host)
            await assertThrowsAsync(try await runner.run(source: code)) { error in
                XCTAssertTrue(error is LilaRuntimeError, "Expected LilaRuntimeError, got: \(error)")
            }
            return outCollector.value()
        }

        let vmLiveOut = await runExpectingTrap(source)
        XCTAssertEqual(vmLiveOut, "drop:9\n")
        let cLive = try LilaCBackend.compileAndRun(source: source)
        XCTAssertNotEqual(cLive.exitCode, 0)

        let movedSource = source.replacingOccurrences(of: "runCase(false)", with: "runCase(true)")
        let vmMovedOut = await runExpectingTrap(movedSource)
        XCTAssertEqual(vmMovedOut, "sink:9\ndrop:9\n")
        let cMoved = try LilaCBackend.compileAndRun(source: movedSource)
        XCTAssertNotEqual(cMoved.exitCode, 0)
    }

    func testLoopReassignmentAfterTake() async throws {
        let source = """
        open std.convert { intToString }

        object Item {
            public let v: Int
            public fn init(v: Int) { self.v := v }
            deinit { println("drop:" ++ intToString(self.v)) }
        }
        fn takeItem(take x: Item) -> Int = x.v
        fn main() {
            var cur := Item(v: 1)
            var i := 2
            var total := 0
            while i <= 4 {
                total := total + takeItem(take cur)
                cur := Item(v: i)
                i := i + 1
            }
            total := total + takeItem(take cur)
            println("total:" ++ intToString(total))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "drop:1\ndrop:2\ndrop:3\ndrop:4\ntotal:10\n")
        try await assertMatchesVM(source)
    }

    func testDestructiveOptionalPrecedenceAndInDeinit() async throws {
        let source = """
        open std.convert { intToString }

        object Handle {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            deinit { println("close:" ++ intToString(self.id)) }
        }

        fn closeHandle(take h: Optional<Handle>) {
            match take h {
                Some(inner) => { println("closing:" ++ intToString(inner.id)) }
                None => { println("empty") }
            }
        }

        object Owner {
            var slot: Optional<Handle>
            public fn init(id: Int) {
                self.slot := Some(Handle(id: id))
            }
            deinit {
                closeHandle(take self.slot)
            }
        }

        fn main() {
            var opt: Optional<Handle> := Some(Handle(id: 10))
            let extracted := take opt
            println(opt.isNone())
            closeHandle(take extracted)
            let _ := Owner(id: 20)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "true\nclosing:10\nclose:10\nclosing:20\nclose:20\n")
        try await assertMatchesVM(source)
    }

    func testConsumingMethodsOnObjectsUnionsAndOptionalResult() async throws {
        let source = """
        open std.string { length }

        object Ticket {
            var code: Int
            @sideEffects(Pure) public fn init(code: Int) { self.code := code }
            @sideEffects(Contained) deinit {}
            public fn getCode() -> Int = self.code
            public take fn upgrade(delta: Int) -> Ticket {
                self.code := self.code + delta
                return take self
            }
            public take fn redeem() -> Int {
                let upgraded := (take self).upgrade(100)
                return upgraded.getCode()
            }
        }

        object Cache {
            var cached: Optional<Ticket>
            public fn init(code: Int) {
                self.cached := Some(Ticket(code: code))
            }
            public mutating fn takeCode() -> Int {
                return (take self.cached).expect("cached").redeem()
            }
            public fn isEmpty() -> Bool = self.cached.isNone()
        }

        fn openTicket(ok: Bool) -> Result<Ticket, String> {
            if ok { return Ok(Ticket(code: 5)) }
            return Err("nope")
        }

        fn main() {
            let t := Ticket(code: 1)
            println((take t).redeem())

            var c := Cache(code: 7)
            println(c.takeCode())
            println(c.isEmpty())

            let r := openTicket(true)
            println((take r).expect("ok").redeem())
            println(openTicket(true).expect("fresh").redeem())
            let rErr := openTicket(false)
            println((take rErr).expectErr("err"))

            let optNone: Optional<Ticket> := None
            let fallback := (take optNone).orElse(@sideEffects(Pure) fn () -> Optional<Ticket> = Some(Ticket(code: 3)))
            println((take fallback).expect("orElse").redeem())

            let rFallback := openTicket(false)
            let recovered := (take rFallback).unwrapOrElse(@sideEffects(Pure) fn (e: String) -> Ticket = Ticket(code: length(e)))
            println((take recovered).redeem())

            let okOpt := openTicket(true).ok()
            println((take okOpt).expect("okOpt").redeem())
            let errOpt := openTicket(false).err()
            println((take errOpt).expect("errOpt"))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "101\n107\ntrue\n105\n105\nnope\n103\n104\n105\nnope\n")
        try await assertMatchesVM(source)
    }

    func testConsumingMethodInBehavioralTypespecAndUnion() async throws {
        let source = """
        typespec Consumable = object {
            take fn finish() -> Int
        }

        union Packet implements Consumable =
            | Empty
            | Data(val: Int)
        {
            public take fn finish() -> Int {
                match take self {
                    Empty => { return 0 }
                    Data(v) => { return v }
                }
            }
        }

        fn consumeAny<T: Consumable>(take item: T) -> Int = (take item).finish()

        fn main() {
            let p := Packet.Data(val: 19)
            println(consumeAny(take p))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "19\n")
        try await assertMatchesVM(source)
    }

    func testPureLocalTakeFnAllowed() async throws {
        let source = """
        object Counter {
            public let n: Int
            @sideEffects(Pure)
            public fn init(n: Int) { self.n := n }
            @sideEffects(Pure)
            public take fn intoInt() -> Int = self.n
        }

        @sideEffects(Pure)
        fn compute() -> Int {
            let c := Counter(n: 88)
            return (take c).intoInt()
        }

        fn main() {
            println(compute())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "88\n")
        try await assertMatchesVM(source)
    }

    func testCopyableErgonomicsAndGenericTake() async throws {
        let source = """
        object Box {
            public let v: Int
            public fn init(v: Int) { self.v := v }
            deinit {}
        }

        fn id<T>(take x: T) -> T {
            return take x
        }

        fn main() {
            let optInt: Optional<Int> := Some(42)
            println(optInt.expect("int"))
            println(optInt.expect("still live"))
            println(id(42))
            let b := Box(v: 9)
            let b2 := id(take b)
            println(b2.v)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "42\n42\n42\n9\n")
        try await assertMatchesVM(source)
    }

    func testFirstClassTakeFunctionTypesAndCompatibility() async throws {
        let source = """
        isolated object Graph {
            let n: Int
            public fn init(n: Int) { self.n := n }
            public fn get() -> Int = self.n
        }
        struct Val { x: Int }
        fn consume(take g: Graph) -> Int = g.get()
        fn apply(take g: Graph, f: (take Graph) -> Int) -> Int = f(take g)

        fn applyGeneric<T>(take x: T, f: (take T) -> Int) -> Int = f(take x)
        fn readInt(x: Int) -> Int = x + 1

        fn consumePtr(take p: single mut ptr Val) -> Int = p.x
        fn applyPtr(take p: single mut ptr Val, f: (single mut ptr Val) -> Int) -> Int = f(take p)

        fn main() {
            let g := Graph(n: 55)
            println(apply(take g, consume))
            println(applyGeneric(41, readInt))
            let p: single mut ptr Val := Val(x: 7)
            println(applyPtr(take p, consumePtr))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "55\n42\n7\n")
        try await assertMatchesVM(source)
    }

    func testPipeTakeWithLocalComposite() async throws {
        let source = """
        local object Plan {
            let v: mut Int
            public fn init(v: mut Int) { self.v := v }
            public fn read() -> Int = self.v + 0
        }
        fn consumePlan(take p: Plan) -> Int = p.read()
        fn main() {
            var x := 77
            let mx: mut Int := mut x
            let p := Plan(v: mx)
            let out := take p |> consumePlan()
            println(out)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "77\n")
    }

    func testUnexecutedInvocationDropsBareDeinitArgsInReverseOrder() async throws {
        let source = """
        open std.convert { intToString }

        object Log {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            deinit { println("drop:" ++ intToString(self.id)) }
        }
        fn work(take a: Log, take b: Log) -> Int = a.id + b.id
        fn main() {
            let a := Log(id: 1)
            let b := Log(id: 2)
            let _ := invocation work(take a, take b)
            println("end")
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "end\ndrop:2\ndrop:1\n")
        try await assertMatchesVM(source)
    }

    func testZeroOverheadDropFlagsInIR() async throws {
        let source = """
        object Res {
            public let id: Int
            public fn init(id: Int) { self.id := id }
            deinit {}
        }
        fn sink(take r: Res) {}

        fn alwaysLiveFn() -> Int {
            let r := Res(id: 1)
            return r.id
        }

        fn alwaysMovedFn() {
            let r := Res(id: 2)
            sink(take r)
        }

        fn maybeMovedFn(cond: Bool) {
            let r := Res(id: 3)
            if cond {
                sink(take r)
            }
        }

        fn main() {
            let _ := alwaysLiveFn()
            alwaysMovedFn()
            maybeMovedFn(true)
        }
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: [LilaParsedFile(name: "main.lila", statements: parsed)],
            requireEntryFile: false
        )
        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        XCTAssertNoThrow(try IRVerifier.verify(ir))
        let liveFn = try XCTUnwrap(ir.functions.first(where: { $0.displayName == "alwaysLiveFn" }))
        let movedFn = try XCTUnwrap(ir.functions.first(where: { $0.displayName == "alwaysMovedFn" }))
        let maybeFn = try XCTUnwrap(ir.functions.first(where: { $0.displayName == "maybeMovedFn" }))
        XCTAssertEqual(liveFn.locals.filter(\.isMoveFlag).count, 0, "Statically Live binding should emit 0 move flags")
        XCTAssertEqual(movedFn.locals.filter(\.isMoveFlag).count, 0, "Statically Moved binding should emit 0 move flags")
        XCTAssertEqual(maybeFn.locals.filter(\.isMoveFlag).count, 1, "MaybeMoved binding should emit 1 move flag")
    }

    // MARK: - Negative Tests

    func testUseAfterMoveRejected() async {
        // Read after move
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn takeG(take g: G) {}
        fn main() {
            let g := G()
            takeG(take g)
            println(g.get())
        }
        """, containing: "use of moved", requireSpan: true)

        // MaybeMoved use after conditional move
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn takeG(take g: G) {}
        fn f(cond: Bool) {
            let g := G()
            if cond { takeG(take g) }
            println(g.get())
        }
        fn main() { f(false) }
        """, containing: "use of moved", requireSpan: true)

        // Field write after move
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            var g := G()
            takeG(take g)
            g.v := 2
        }
        """, containing: "use of moved", requireSpan: true)

        // View borrow after move
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            let g := G()
            takeG(take g)
            let _ : view G := g
        }
        """, containing: "use of moved", requireSpan: true)

        // Mut borrow after move
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            var g := G()
            takeG(take g)
            let _ : mut G := g
        }
        """, containing: "use of moved", requireSpan: true)

        // Second take after move
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            let g := G()
            takeG(take g)
            takeG(take g)
        }
        """, containing: "use of moved", requireSpan: true)
    }

    func testPartialStructAndTupleMovesRejected() async {
        await assertPointerError("""
        struct Item {
            id: Int
            buf: single mut ptr Int
        }
        fn consume(take p: single mut ptr Int) {}
        fn main() {
            let w := Item(id: 1, buf: 2)
            consume(take w.buf)
        }
        """, containing: "partial move", requireSpan: true)

        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            let pair := (G(), G())
            takeG(take pair.0)
        }
        """, containing: "partial move", requireSpan: true)
    }

    func testGlobalBorrowAndImmutableOptionalTakeRejected() async {
        // Whole-value take on global
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        var globalG: G := G()
        fn takeG(take g: G) {}
        fn main() {
            takeG(take globalG)
        }
        """, containing: "global", requireSpan: true)

        // Take on bare mut borrow
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn bad(g: mut G) {
            takeG(take g)
        }
        fn main() {}
        """, requireSpan: true)

        // Take on bare view borrow
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn bad(g: view G) {
            takeG(take g)
        }
        fn main() {}
        """, requireSpan: true)

        // Concrete Copyable non-generic take parameter rejected
        await assertPointerError("""
        fn bad(take x: Int) {}
        fn main() {}
        """, requireSpan: true)

        // let opt: Optional<G> moves as whole value so opt.isNone() fails
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn sink(take o: Optional<G>) {}
        fn main() {
            let opt: Optional<G> := Some(G())
            sink(take opt)
            println(opt.isNone())
        }
        """, containing: "use of moved", requireSpan: true)
    }

    func testFirstClassTakeFunctionTypeMismatchRejected() async {
        await assertTypeMismatch("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn consume(take g: G) -> Int = g.get()
        fn run(f: (G) -> Int) -> Int = f(G())
        fn main() {
            let _ := run(consume)
        }
        """)

        // Reverse mismatch: (G) -> Int passed where (take G) -> Int is expected
        await assertTypeMismatch("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn inspect(g: G) -> Int = g.get()
        fn run(f: (take G) -> Int) -> Int = f(G())
        fn main() {
            let _ := run(inspect)
        }
        """)
    }

    func testBehavioralTypespecConsumingMismatchRejected() async {
        let source = """
        typespec Consumable = object {
            take fn finish() -> Int
        }
        object Wrong implements Consumable {
            public fn finish() -> Int = 1
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(source)) { error in
            guard let typedErr = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got: \(error)")
                return
            }
            XCTAssertNotNil(typedErr.span)
        }
    }

    func testBareResultExpectAndTryWithoutTakeRejected() async {
        await assertPointerError("""
        isolated object G { let v: Int := 1 }
        fn main() {
            let res: Result<G, String> := Ok(G())
            let _ := res.expect("bad")
        }
        """, containing: "requires 'take'", requireSpan: true)

        await assertPointerError("""
        isolated object G { let v: Int := 1 }
        fn f() -> Result<G, String> {
            let res: Result<G, String> := Ok(G())
            let g := try res
            return Ok(take g)
        }
        fn main() {}
        """, containing: "try (take", requireSpan: true)
    }

    func testConsumingMethodBansRejected() async {
        // synchronized object
        await assertSyncError("""
        synchronized object Counter {
            var n: Int := 0
            public take fn destroy() -> Int = self.n
        }
        fn main() {}
        """, containing: "take fn")

        // Calling take fn through view borrow
        await assertPointerError("""
        isolated object G {
            let v: Int := 1
            public take fn consume() -> Int = self.v
        }
        fn f(g: view G) -> Int = g.consume()
        fn main() {}
        """, containing: "pointer or borrow", requireSpan: true)

        // Calling take fn through mut borrow
        await assertPointerError("""
        isolated object G {
            var v: Int := 1
            public take fn consume() -> Int = self.v
        }
        fn f(g: mut G) -> Int = g.consume()
        fn main() {}
        """, containing: "pointer or borrow", requireSpan: true)

        // Calling take fn through single const ptr
        await assertPointerError("""
        isolated object G {
            let v: Int := 1
            public take fn consume() -> Int = self.v
        }
        fn f(take p: single const ptr G) -> Int = p.consume()
        fn main() {}
        """, containing: "pointer or borrow", requireSpan: true)

        // Calling take fn through single mut ptr
        await assertPointerError("""
        isolated object G {
            var v: Int := 1
            public take fn consume() -> Int = self.v
        }
        fn f(take p: single mut ptr G) -> Int = p.consume()
        fn main() {}
        """, containing: "pointer or borrow", requireSpan: true)

        // Calling take fn on self inside fn
        await assertPointerError("""
        isolated object G {
            let v: Int := 1
            public take fn consume() -> Int = self.v
            public fn bad() -> Int = self.consume()
        }
        fn main() {}
        """, containing: "borrowed 'self'", requireSpan: true)

        // Calling take fn on self inside mutating fn
        await assertPointerError("""
        isolated object G {
            var v: Int := 1
            public take fn consume() -> Int = self.v
            public mutating fn bad() -> Int = self.consume()
        }
        fn main() {}
        """, containing: "borrowed 'self'", requireSpan: true)

        // Calling take fn on self inside init
        await assertPointerError("""
        isolated object G {
            var v: Int := 1
            public take fn consume() -> Int = self.v
            public fn init() {
                let _ := self.consume()
            }
        }
        fn main() {}
        """, containing: "borrowed 'self'", requireSpan: true)

        // Calling take fn on self inside deinit
        await assertPointerError("""
        isolated object G {
            var v: Int := 1
            public take fn consume() -> Int = self.v
            deinit {
                let _ := self.consume()
            }
        }
        fn main() {}
        """, containing: "borrowed 'self'", requireSpan: true)
    }

    func testBorrowLockAndOverlapConflictsRejected() async {
        // take while active view lock is in scope
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn takeG(take g: G) {}
        fn main() {
            let g := G()
            let v: view G := g
            takeG(take g)
            println(v.get())
        }
        """, requireSpan: true)

        // take while active mut lock is in scope
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn takeG(take g: G) {}
        fn main() {
            var g := G()
            let m: mut G := g
            takeG(take g)
            println(m.get())
        }
        """, requireSpan: true)

        // Same-call overlap
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn two(take a: G, b: view G) -> Int = a.get() + b.get()
        fn main() {
            let g := G()
            let _ := two(take g, g)
        }
        """, containing: "overlapping path", requireSpan: true)

        // invocation overlap
        await assertPointerError("""
        isolated object G { var v: Int := 1; public fn get() -> Int = self.v }
        fn two(take a: G, b: view G) -> Int = a.get() + b.get()
        fn main() {
            let g := G()
            let _ := invocation two(take g, g)
        }
        """, containing: "overlapping path", requireSpan: true)

        // Tuple literal overlap
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn bad() {
            let g := G()
            let _ := (take g, g)
        }
        fn main() {}
        """, requireSpan: true)
    }

    func testMovingOuterBindingInsideLoopRejected() async {
        await assertPointerError("""
        isolated object G { var v: Int := 1 }
        fn takeG(take g: G) {}
        fn main() {
            let g := G()
            var i := 0
            while i < 2 {
                takeG(take g)
                i := i + 1
            }
        }
        """, requireSpan: true)
    }

    func testPureReadConditionAndSnapshotFirstRejected() async {
        // if condition
        await assertPureReadViolation("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let res: Result<G, String> := Ok(G())
            if (take res).expect("ok").get() == 1 {
                println("yes")
            }
        }
        """)

        // else if condition
        await assertPureReadViolation("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let res: Result<G, String> := Ok(G())
            if false {
                println("no")
            } else if (take res).expect("ok").get() == 1 {
                println("yes")
            }
        }
        """)

        // match guard
        await assertPureReadViolation("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let res: Result<G, String> := Ok(G())
            let opt: Optional<Int> := Some(1)
            match opt {
                Some(n) if (take res).expect("ok").get() == n => { println("yes") }
                _ => { println("no") }
            }
        }
        """)

        // and RHS
        await assertPureReadViolation("""
        isolated object G { let v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let res: Result<G, String> := Ok(G())
            let flag := true and ((take res).expect("ok").get() == 1)
            println(flag)
        }
        """)

        // Snapshot-First: Optional<sync const ptr Box>
        await assertPureReadViolation("""
        synchronized object Box { var v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let opt: Optional<sync const ptr Box> := Some(Box())
            if opt.expect("box").get() == 1 {
                println("yes")
            }
        }
        """)

        // Snapshot-First: Result<sync const ptr Box, String>
        await assertPureReadViolation("""
        synchronized object Box { var v: Int := 1; public fn get() -> Int = self.v }
        fn main() {
            let res: Result<sync const ptr Box, String> := Ok(Box())
            if res.expect("box").get() == 1 {
                println("yes")
            }
        }
        """)
    }

    func testNonEscapableOptionalResultUnwrapRejected() async {
        await assertPointerError("""
        fn main() {
            let x := 1
            let vx: view Int := x
            let opt: Optional<view Int> := Some(vx)
            let _ := opt.expect("local")
        }
        """, containing: "local payload", requireSpan: true)

        await assertPointerError("""
        fn main() {
            var x := 1
            let mx: mut Int := mut x
            let res: Result<mut Int, String> := Ok(mx)
            let _ := res.ok()
        }
        """, containing: "local payload", requireSpan: true)
    }
}
