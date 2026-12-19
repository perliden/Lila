import XCTest
@testable import LilaCompiler

final class LilaConcurrencyTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    // `@unchecked Sendable`: all mutable state is guarded by `lock`.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelCount = 0

        func markCancelled() {
            lock.lock()
            cancelCount += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return cancelCount
        }
    }

    private func assertCompileError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            if let substring {
                XCTAssertTrue(
                    compileError.description.contains(substring),
                    "Expected '\(compileError.description)' to contain '\(substring)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertPointerError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case LilaCompileError.pointerError = error else {
                XCTFail("Expected pointerError, got \(error)", file: file, line: line)
                return
            }
        }
    }

    // MARK: - 1. Invocations & execute

    func testInvocationCreationLeftToRightEvalAndExecute() async throws {
        let source = """
        @sideEffects(IO.Console, Blocking)
        fn trace(label: String, val: Int) -> Int {
            println("eval:" ++ label)
            return val
        }

        @sideEffects(IO.Console, Blocking)
        fn combine(a: Int, b: Int) -> Int {
            println("body")
            return a + b
        }

        @sideEffects(IO.Console, Blocking)
        fn ping(msg: String) {
            println("ping:" ++ msg)
        }

        fn main() {
            let inv := invocation combine(trace("first", 10), trace("second", 32))
            println("created")
            let sum := execute(take inv)
            println(sum)

            let voidInv: single const ptr @sideEffects(IO.Console, Blocking) Invocation<Void> := invocation ping("ok")
            execute(take voidInv)
        }
        """
        let expected = """
        eval:first
        eval:second
        created
        body
        42
        ping:ok
        """ + "\n"
        try await assertEqualAsync(try await run(source), expected)
    }

    func testInvocationEvalBeforeTransferFailureCleansUpEarlierTemps() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println(id) }
        }

        fn failNow() -> Int {
            panic("boom")
            return 0
        }

        fn takeOne(take r: single const ptr Res, n: Int) {}

        fn main() {
            let _ := invocation takeOne(Res(id: 77), failNow())
        }
        """
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var text = ""
            func append(_ chunk: String) {
                lock.lock()
                text.append(chunk)
                lock.unlock()
            }
            var value: String {
                lock.lock()
                defer { lock.unlock() }
                return text
            }
        }
        let box = OutputBox()
        let interpreter = LilaRunner { chunk in
            box.append(chunk)
        }
        await assertThrowsAsync(try await interpreter.run(source: source)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .trap("boom"))
        }
        XCTAssertEqual(box.value, "77\n")
    }

    func testUnconsumedInvocationCleansUpResourcesInReverseOrder() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println(id) }
        }

        fn consumeTwo(take a: single const ptr Res, take b: single const ptr Res) {}

        fn main() {
            let r1: single const ptr Res := Res(id: 1)
            let r2: single const ptr Res := Res(id: 2)
            let inv := invocation consumeTwo(take r1, take r2)
            println("before-scope-exit")
        }
        """
        try await assertEqualAsync(try await run(source), "before-scope-exit\n2\n1\n")
    }

    func testInvocationSingleUseAndNoCopyRejected() async throws {
        let doubleUse = """
        @sideEffects(Pure) fn work() -> Int { return 1 }
        fn main() {
            let inv := invocation work()
            println(execute(take inv))
            println(execute(take inv))
        }
        """
        await assertPointerError(doubleUse)

        let copyAttempt = """
        @sideEffects(Pure) fn work() -> Int { return 1 }
        fn main() {
            let inv := invocation work()
            let invCopy := inv
            println(execute(take invCopy))
        }
        """
        await assertPointerError(copyAttempt)

        let multiplePtrInv = """
        @sideEffects(Pure) fn work() -> Int { return 1 }
        fn takeMul(p: multiple const ptr @sideEffects(Pure) Invocation<Int>) {}
        fn main() {}
        """
        await assertPointerError(multiplePtrInv)

        let multiplePtrHandle = """
        fn takeMul(h: multiple const ptr LiThreadHandle<Int>) {}
        fn main() {}
        """
        await assertPointerError(multiplePtrHandle)
    }

    func testInvocationEffectsSubtypingAndAnnotationPlacement() async throws {
        let validEffects = """
        @sideEffects(Pure) fn p() -> Int { return 5 }

        @sideEffects(IO.Console, Blocking)
        fn log(msg: String) { println(msg) }

        @sideEffects(Contained) fn runPure(take inv: single const ptr @sideEffects(Pure) Invocation<Int>) -> Int {
            return execute(take inv)
        }

        @sideEffects(IO, Blocking)
        fn runIO(take inv: single const ptr @sideEffects(IO, Blocking) Invocation<Void>) {
            execute(take inv)
        }

        fn main() {
            let i1: single const ptr @sideEffects(Pure) Invocation<Int> := invocation p()
            let i2: single const ptr @sideEffects(IO.Console, Blocking) Invocation<Int> := invocation p()
            println(runPure(take i1))
            println(execute(take i2))

            let i3 := invocation log("subtyped")
            runIO(take i3)
        }
        """
        try await assertEqualAsync(try await run(validEffects), "5\n5\nsubtyped\n")

        let pureRejectsIO = """
        @sideEffects(IO.Console, Blocking) fn say() { println("hi") }
        @sideEffects(Pure) fn bad() {
            let inv := invocation say()
            execute(take inv)
        }
        fn main() {}
        """
        await assertCompileError(pureRejectsIO)

        let noneRejectsIO = """
        @sideEffects(IO.Console, Blocking) fn say() { println("hi") }
        fn bad(inv: single const ptr @sideEffects(IO.Console, Blocking) Invocation<Void>) {
            execute(take inv)
        }
        fn main() {}
        """
        await assertCompileError(noneRejectsIO, containing: "IO.Console")

        // Effect annotations on pointer modifiers MUST fail syntax check
        for badSyntax in [
            "fn f(p: @sideEffects(Pure) single const ptr Invocation<Int>) {} fn main() {}",
            "fn f(p: @sideEffects(IO) view Int) {} fn main() {}",
            "fn f(p: @sideEffects(Pure) single const ptr Int) {} fn main() {}"
        ] {
            await assertThrowsAsync(try await run(badSyntax)) { err in
                XCTAssertTrue(err is LilaParseError, "Expected LilaParseError for '\(badSyntax)', got \(err)")
            }
        }
    }

    func testInvocationViewTaintAndEscapePrevention() async throws {
        let sameScopeOk = """
        struct Box { val: Int }
        fn read(d: view Box) -> Int { return d.val }
        fn main() {
            let x := Box(val: 21)
            let inv := invocation read(x)
            println(execute(take inv))
        }
        """
        try await assertEqualAsync(try await run(sameScopeOk), "21\n")

        let returnLocalInvocation = """
        struct Box { val: Int }
        fn read(d: view Box) -> Int { return d.val }
        fn makeLocalInv() -> single const ptr Invocation<Int> {
            let x := Box(val: 21)
            let inv := invocation read(x)
            return inv
        }
        fn main() {}
        """
        await assertPointerError(returnLocalInvocation)
    }

    func testInvocationEqualityPrintingAndIsolationBan() async throws {
        let eqRejected = """
        @sideEffects(Pure) fn f() -> Int { return 1 }
        fn main() {
            let a := invocation f()
            let b := invocation f()
            println(a == b)
        }
        """
        await assertCompileError(eqRejected)

        let printRejected = """
        @sideEffects(Pure) fn f() -> Int { return 1 }
        fn main() {
            let a := invocation f()
            println(a)
        }
        """
        await assertCompileError(printRejected)

        let isolatedBanned = """
        struct SecretBox { p: single const ptr Int }
        object Vault {
            isolated var secret: SecretBox := SecretBox(p: 42)
            public fn work() -> single const ptr Invocation<Int> {
                return invocation peek(self.secret)
            }
        }
        fn peek(x: view SecretBox) -> Int { return 1 }
        fn main() {}
        """
        await assertCompileError(isolatedBanned, containing: "isolated")
    }

    // MARK: - 2. take comptime & Static Uniqueness

    func testTakesComptimeSpecializationAndForwarding() async throws {
        let source = """
        @sideEffects(Pure) fn add(a: Int, b: Int) -> Int { return a + b }
        @sideEffects(Pure) fn square(n: Int) -> Int { return n * n }

        @sideEffects(Contained)
        fn forwardExec<R>(take comptime job: single const ptr @sideEffects(Pure) Invocation<R>) -> R {
            return execute(take job)
        }

        @sideEffects(IO.Console, Blocking)
        fn logAndExec<R>(take comptime job: single const ptr @sideEffects(Pure) Invocation<R>) -> R {
            comptime {
                let args := reflect.args(job)
                let retName := reflect.returnType(job).name()
                if retName != "Int64" or args.count() < 1 or not reflect.isPure(job) {
                    compileError("unexpected invocation metadata")
                }
            }
            println(comptime reflect.args(job).count())
            return forwardExec(take job)
        }

        fn main() {
            let j1 := invocation add(10, 20)
            let j2 := invocation square(7)
            println(logAndExec(take j1))
            println(logAndExec(take j2))
        }
        """
        try await assertEqualAsync(try await run(source), "2\n30\n1\n49\n")
    }

    func testTakesComptimeRejectsInvalidSignaturesAndUniqueness() async throws {
        let wrongKeywordOrder = """
        fn bad(comptime take job: single const ptr Invocation<Int>) -> Int {
            return execute(take job)
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(wrongKeywordOrder)) { err in
            XCTAssertTrue(err is LilaParseError, "Expected LilaParseError, got \(err)")
        }

        let comptimeOnNonInvocation = """
        fn bad(take comptime x: Int) -> Int { return x }
        fn main() {}
        """
        await assertPointerError(comptimeOnNonInvocation)

        let branchDivergence = """
        @sideEffects(Pure) fn f1() -> Int { return 1 }
        @sideEffects(Pure) fn f2() -> Int { return 2 }
        fn inspect(take comptime job: single const ptr @sideEffects(Pure) Invocation<Int>) -> Int {
            return execute(take job)
        }
        fn runBranch(cond: Bool) -> Int {
            var inv := invocation f1()
            if cond {
                inv := invocation f2()
            }
            return inspect(take inv)
        }
        fn main() {}
        """
        await assertCompileError(branchDivergence)

        let nonComptimeParamPassedToComptime = """
        fn inspect(take comptime job: single const ptr Invocation<Int>) -> Int {
            return execute(take job)
        }
        fn relay(job: single const ptr Invocation<Int>) -> Int {
            return inspect(take job)
        }
        fn main() {}
        """
        await assertCompileError(nonComptimeParamPassedToComptime)
    }

    // MARK: - 3. Extended reflect.* API (Option B)

    func testExtendedReflectApiOptionB() async throws {
        let source = """
        newtype UserId = Int64

        struct Pair {
            a: Int
            b: String
        }

        union Choice =
            | One(x: Int)
            | Two(y: String, z: Bool)

        @sideEffects(Contained) fn calc(take v: single const ptr Pair, mul: multiple const ptr Int, loc: view UserId) -> Choice {
            return Choice.One(v.a)
        }

        comptime {
            let retType := reflect.returnType(calc)
            if retType.name() != "Choice" {
                compileError("expected Choice returnType")
            }
            if not reflect.isUnion(retType) or reflect.isStruct(retType) {
                compileError("Choice should be union")
            }
            let vars := reflect.variants(retType)
            if vars.count() != 2 {
                compileError("expected 2 variants")
            }
            if vars.get(1).fieldCount() != 2 or vars.get(1).fieldTypeHandle(1).name() != "Bool" {
                compileError("variant fieldTypeHandle mismatch")
            }

            let fields := reflect.fields(Pair)
            if fields.count() != 2 or fields.get(0).type().name() != "Int64" {
                compileError("struct field type() mismatch")
            }

            let ps := reflect.params(calc)
            if not reflect.isPointer(ps.get(0).type()) or reflect.pointerAccess(ps.get(0).type()) != ReflectPointerAccess.Single {
                compileError("param 0 pointer reflection mismatch")
            }
            if reflect.pointerAccess(ps.get(1).type()) != ReflectPointerAccess.Multiple or reflect.isPointerMutable(ps.get(1).type()) {
                compileError("param 1 pointer reflection mismatch")
            }
            if reflect.pointerAccess(ps.get(2).type()) != ReflectPointerAccess.Local {
                compileError("param 2 pointer reflection mismatch")
            }
            if not reflect.isNewtype(reflect.pointee(ps.get(2).type())) {
                compileError("pointee should be newtype UserId")
            }
            if reflect.underlyingType(reflect.pointee(ps.get(2).type())).name() != "Int64" {
                compileError("underlyingType of UserId should be Int64")
            }
        }

        fn inspectInv(take comptime inv: single const ptr Invocation<Choice>) -> String {
            let argCnt := comptime reflect.args(inv).count()
            let rName := comptime reflect.returnType(inv).name()
            let a0Access := comptime reflect.args(inv).get(0).access()
            let a0Trans := comptime reflect.args(inv).get(0).isTransferred()
            let a2Access := comptime reflect.args(inv).get(2).access()
            if argCnt == 3 and a0Trans and a0Access == "single" and a2Access == "local" {
                return "3->" ++ rName
            }
            return "bad"
        }

        fn main() {
            var p: single const ptr Pair := Pair(a: 1, b: "ok")
            let m: multiple const ptr Int := 2
            let u: UserId := UserId(9)
            let inv := invocation calc(take p, m, u)
            println(inspectInv(take inv))
        }
        """
        try await assertEqualAsync(try await run(source), "3->Choice\n")
    }

    // MARK: - 4. std.threads.launch, LiThreadHandle<R>, std.threads.join & Transferability

    func testLiThreadLaunchJoinAndResourceTransfer() async throws {
        let source = """
        struct Packet {
            id: Int
            deinit { println(id) }
        }

        @sideEffects(Pure) fn compute(x: Int) -> Int { return x * 3 }

        fn bump(take p: single const ptr Packet) -> single const ptr Packet {
            return Packet(id: p.id + 10)
        }

        @sideEffects(IO.Console, Blocking)
        fn logWorker(msg: String) {
            println(msg)
        }

        fn main() {
            let inv1 := invocation compute(14)
            let h1 := std.threads.launch(take inv1)
            let h2 := std.threads.launch(invocation logWorker("worker-log"))
            let pkt: single const ptr Packet := Packet(id: 5)
            let h3 := std.threads.launch(invocation bump(take pkt))

            let r1 := std.threads.join(take h1)
            std.threads.join(take h2)
            let r3 := std.threads.join(take h3)

            println(r1)
            println(r3.id)
        }
        """
        // Packet(id: 5) deinits inside bump() when bump finishes (printing "5"),
        // then r3 deinits at end of main (printing "15").
        let out = try await run(source)
        XCTAssertTrue(out.contains("worker-log\n"))
        XCTAssertTrue(out.contains("42\n"))
        XCTAssertTrue(out.contains("15\n"))
        XCTAssertTrue(out.contains("5\n"))
    }

    func testDetachedThreadCleansUpOrphanedResult() async throws {
        let source = """
        struct Res {
            tag: String
            deinit { println("cleaned:" ++ tag) }
        }

        @sideEffects(Pure) fn makeResFast() -> single const ptr Res {
            return Res(tag: "fast")
        }

        @sideEffects(Pure) fn makeResSlow() -> single const ptr Res {
            var i := 0
            while i < 2000 {
                i := i + 1
            }
            return Res(tag: "slow")
        }

        fn spawnDetachedFast() {
            let _ := std.threads.launch(invocation makeResFast())
            var i := 0
            while i < 5000 {
                i := i + 1
            }
        }

        fn spawnDetachedSlow() {
            let _ := std.threads.launch(invocation makeResSlow())
        }

        fn main() {
            spawnDetachedFast()
            spawnDetachedSlow()
            var k := 0
            while k < 15000 {
                k := k + 1
            }
            println("done")
        }
        """
        let out = try await run(source)
        XCTAssertTrue(out.contains("cleaned:fast\n"), "Expected fast detached thread result cleanup, got: \(out)")
        XCTAssertTrue(out.contains("done\n"))
    }

    func testLiThreadTransferabilityAndEffectRejections() async throws {
        let stateRejected = """
        var counter := 0
        @sideEffects(Globals) fn bump() { counter := counter + 1 }
        fn main() {
            let _ := std.threads.launch(invocation bump())
        }
        """
        await assertThrowsAsync(try await run(stateRejected)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .typeMismatch(let expected, let actual) = compileErr else {
                XCTFail("expected typeMismatch from @forbidSideEffects(Globals) on std.threads.launch, got \(err)")
                return
            }
            XCTAssertTrue(actual.contains("Globals"), "expected Globals in actual type, got expected='\(expected)' actual='\(actual)'")
        }

        let globalsReadRejected = """
        var counter := 0
        @sideEffects(Globals.Read) fn peek() -> Int { return counter }
        fn main() {
            let _ := std.threads.launch(invocation peek())
        }
        """
        await assertThrowsAsync(try await run(globalsReadRejected)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .typeMismatch(_, let actual) = compileErr else {
                XCTFail("expected typeMismatch for Globals.Read invocation, got \(err)")
                return
            }
            XCTAssertTrue(actual.contains("Globals.Read"), "actual: \(actual)")
        }

        let globalsWriteRejected = """
        var counter := 0
        @sideEffects(Globals.Write) fn overwrite() { counter := 1 }
        fn main() {
            let _ := std.threads.launch(invocation overwrite())
        }
        """
        await assertThrowsAsync(try await run(globalsWriteRejected)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .typeMismatch(_, let actual) = compileErr else {
                XCTFail("expected typeMismatch for Globals.Write invocation, got \(err)")
                return
            }
            XCTAssertTrue(actual.contains("Globals.Write"), "actual: \(actual)")
        }

        let localRejected = """
        struct Box { val: Int }
        fn read(p: view Box) -> Int { return p.val }
        fn main() {
            let x := Box(val: 10)
            let h := std.threads.launch(invocation read(x))
            println(std.threads.join(take h))
        }
        """
        await assertCompileError(localRejected, containing: "local borrow cannot cross threads")

        let mutableMulRejected = """
        struct Box { val: Int }
        fn tweak(p: multiple mut ptr Box) { p.val := 1 }
        fn main() {
            var p: multiple mut ptr Box := Box(val: 0)
            let _ := std.threads.launch(invocation tweak(mut p))
        }
        """
        await assertCompileError(mutableMulRejected, containing: "multiple mut ptr")

        let immutableMulAllowed = """
        struct Box { val: Int }
        fn readMul(p: multiple const ptr Box) -> Int { return p.val }
        fn main() {
            let p: multiple const ptr Box := Box(val: 88)
            let h := std.threads.launch(invocation readMul(p))
            println(std.threads.join(take h))
        }
        """
        try await assertEqualAsync(try await run(immutableMulAllowed), "88\n")

        let cyclicUnionNonTransferable = """
        isolated object IsoItem { var v: Int := 0 }
        union BadList =
            | Cons(head: IsoItem, tail: BadList)
            | Nil

        fn inspect(l: view BadList) -> Int { return 1 }

        fn main() {
            let b := BadList.Nil
            let _ := std.threads.launch(invocation inspect(b))
        }
        """
        await assertCompileError(cyclicUnionNonTransferable, containing: "local borrow")

        let bareIsoInUnionRejected = """
        isolated object IsoItem { var v: Int := 0 }
        union BadOpt =
            | SomeIso(item: IsoItem)
            | Empty

        fn inspect(x: BadOpt) -> Int { return 1 }

        fn main() {
            let _ := std.threads.launch(invocation inspect(BadOpt.Empty))
        }
        """
        await assertCompileError(bareIsoInUnionRejected, containing: "isolated object")

        let singlePtrIsoInUnionTransferable = """
        isolated object IsoItem {
            var v: Int := 0
            public fn init(v: Int) { self.v := v }
            public fn get() -> Int = self.v
        }
        union GoodList =
            | Cons(head: single const ptr IsoItem, tail: GoodList)
            | Nil

        fn sumHead(l: view GoodList) -> Int { return 1 }
        fn makeAndRead(take p: single const ptr IsoItem) -> Int {
            let l := GoodList.Cons(take p, GoodList.Nil)
            match l {
                GoodList.Cons(h, _) => { return h.get() }
                GoodList.Nil => { return 0 }
            }
        }

        fn main() {
            let p: single const ptr IsoItem := IsoItem(v: 42)
            let h := std.threads.launch(invocation makeAndRead(take p))
            println(std.threads.join(take h))
        }
        """
        try await assertEqualAsync(try await run(singlePtrIsoInUnionTransferable), "42\n")

        let cyclicUnionTransferable = """
        union GoodList =
            | Cons(head: Int, tail: GoodList)
            | Nil

        fn countNodes(l: GoodList) -> Int { return 2 }

        fn main() {
            let h := std.threads.launch(invocation countNodes(GoodList.Cons(1, GoodList.Nil)))
            println(std.threads.join(take h))
        }
        """
        try await assertEqualAsync(try await run(cyclicUnionTransferable), "2\n")

        let pureCallerRejected = """
        @sideEffects(Pure) fn worker() -> Int { return 1 }
        @sideEffects(Pure) fn bad() -> single const ptr LiThreadHandle<Int> {
            return std.threads.launch(invocation worker())
        }
        fn main() {}
        """
        await assertCompileError(pureCallerRejected)

        let smugglingIORejected = """
        @sideEffects(IO.Console, Blocking) fn talk() { println("hi") }
        @sideEffects(Contained) fn smuggle() {
            let _ := std.threads.launch(invocation talk())
        }
        fn main() {}
        """
        await assertCompileError(smugglingIORejected, containing: "Threads")

        let directSpawnRejected = """
        @sideEffects(Pure) fn worker() -> Int { return 1 }
        fn main() {
            let _ := __spawnUnchecked(invocation worker())
        }
        """
        await assertCompileError(directSpawnRejected)
    }

    // MARK: - 5. Section 7 Worked Example

    func testSpecSection7WorkedExample() async throws {
        let source = """
        struct Connection {
            id: Int
            deinit {
                println(id)
            }
        }

        object Logger {
            @sideEffects(IO.Console, Blocking)
            public fn log(msg: String) {
                println(msg)
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn handleClient(take conn: single const ptr Connection, logger: multiple const ptr Logger) {
            logger.log("handled")
        }

        @sideEffects(Threads, Blocking)
        fn acceptLoop(take conn: single const ptr Connection, logger: multiple const ptr Logger) {
            let handle := std.threads.launch(
                invocation handleClient(take conn, logger)
            )
            std.threads.join(take handle)
        }

        fn main() {
            let logger: multiple const ptr Logger := Logger()
            let conn: single const ptr Connection := Connection(id: 7)
            acceptLoop(take conn, logger)
        }
        """
        await assertCompileError(source, containing: "IO.Console")

        let workedValid = """
        struct Connection {
            id: Int
            deinit {
                println(id)
            }
        }

        @sideEffects(Contained)
        fn handleClient(take conn: single const ptr Connection, tag: multiple const ptr String) -> Int {
            return conn.id + 100
        }

        @sideEffects(Threads)
        fn acceptLoop(take conn: single const ptr Connection, tag: multiple const ptr String) -> single const ptr LiThreadHandle<Int> {
            return std.threads.launch(
                invocation handleClient(take conn, tag)
            )
        }

        fn main() {
            let tag: multiple const ptr String := "tcp"
            let conn: single const ptr Connection := Connection(id: 7)
            let handle := acceptLoop(take conn, tag)
            println(std.threads.join(take handle))
        }
        """
        try await assertEqualAsync(try await run(workedValid), "7\n107\n")
    }

    // MARK: - 6. Genuine Concurrency & Thread Error Halting

    func testConcurrentExecutionAndThreadErrorPropagation() async throws {
        let concurrentWork = """
        @sideEffects(Pure) fn sumRange(start: Int, count: Int) -> Int {
            var acc := 0
            var i := 0
            while i < count {
                acc := acc + start + i
                i := i + 1
            }
            return acc
        }

        fn main() {
            let h1 := std.threads.launch(invocation sumRange(1, 500))
            let h2 := std.threads.launch(invocation sumRange(501, 500))
            let h3 := std.threads.launch(invocation sumRange(1001, 500))
            let total := std.threads.join(take h1) + std.threads.join(take h2) + std.threads.join(take h3)
            println(total)
        }
        """
        // sum(1..1500) = 1500 * 1501 / 2 = 1125750
        try await assertEqualAsync(try await run(concurrentWork), "1125750\n")

        let joinedThreadTrap = """
        fn failWorker() -> Int {
            panic("worker exploded")
            return 0
        }

        fn main() {
            let h := std.threads.launch(invocation failWorker())
            println(std.threads.join(take h))
        }
        """
        await assertThrowsAsync(try await run(joinedThreadTrap)) { err in
            guard case let LilaRuntimeError.threadError(thread, msg) = err else {
                XCTFail("Expected threadError, got \(err)")
                return
            }
            XCTAssertTrue(thread.hasPrefix("LiThread-"), "Expected LiThread-* name, got \(thread)")
            XCTAssertTrue(msg.contains("worker exploded"), "Expected message to contain 'worker exploded', got \(msg)")
        }

        let detachedThreadErrorHaltsMain = """
        fn failSoon() {
            var x := 0
            let _ := 10 div x
        }

        fn main() {
            let _ := std.threads.launch(invocation failSoon())
            var i := 0
            while i < 10000 {
                i := i + 1
            }
        }
        """
        await assertThrowsAsync(try await run(detachedThreadErrorHaltsMain)) { err in
            guard case let LilaRuntimeError.threadError(thread, msg) = err else {
                XCTFail("Expected threadError, got \(err)")
                return
            }
            XCTAssertTrue(thread.hasPrefix("LiThread-"))
            XCTAssertTrue(msg.contains("division by zero"))
        }
    }

    // MARK: - 7. LiThreads Stdlib Module, Caller Effects Reflection, & REPL

    func testLiThreadsModuleOpenCallerEffectsAndREPL() async throws {
        // `open std.threads` enables unqualified `launch` and `join`
        let openModuleSource = """
        open std.threads

        @sideEffects(Pure) fn work(x: Int) -> Int = x + 1

        fn main() {
            let h := launch(invocation work(41))
            println(join(take h))
        }
        """
        try await assertEqualAsync(try await run(openModuleSource), "42\n")

        // Old `LiThread.launch`, unqualified `join`, and direct `__joinThread` are rejected
        await assertCompileError("""
        @sideEffects(Pure) fn work() -> Int = 1
        fn main() {
            let _ := LiThread.launch(invocation work())
        }
        """)

        await assertCompileError("""
        @sideEffects(Pure) fn work() -> Int = 1
        fn main() {
            let h := std.threads.launch(invocation work())
            let _ := join(take h)
        }
        """)

        await assertCompileError("""
        @sideEffects(Pure) fn work() -> Int = 1
        fn main() {
            let h := std.threads.launch(invocation work())
            let _ := __joinThread(take h)
        }
        """)

        // `@sideEffects(Pure)` caller cannot call `std.threads.join`
        await assertCompileError("""
        @sideEffects(Pure) fn waitFor(take h: single const ptr LiThreadHandle<Int>) -> Int {
            return std.threads.join(take h)
        }
        fn main() {}
        """)

        // `reflect.callerSideEffects()` and `reflect.callerPermitsSideEffect(...)`
        let callerEffectsSource = """
        @sideEffects(IO)
        fn ioCaller() -> String {
            comptime {
                let effs := reflect.callerSideEffects()
                if effs.count() != 1 or effs[0] != ReflectSideEffect.IO {
                    compileError("expected IO in callerSideEffects")
                }
                if not reflect.callerPermitsSideEffect(ReflectSideEffect.IOConsole) {
                    compileError("expected IO to permit IO.Console")
                }
                if reflect.callerPermitsSideEffect(ReflectSideEffect.Time) {
                    compileError("expected IO not to permit Time")
                }
            }
            return "ok"
        }

        @sideEffects(IO.Console, Blocking)
        fn talk(msg: String) {
            println(msg)
        }

        @sideEffects(IO.Console, Threads, Blocking)
        fn allowedLauncher() {
            let h := std.threads.launch(invocation talk("allowed"))
            std.threads.join(take h)
        }

        fn main() {
            println(ioCaller())
            allowedLauncher()
        }
        """
        try await assertEqualAsync(try await run(callerEffectsSource), "ok\nallowed\n")

        // Specialization cache distinguishes caller effects for the exact same worker function
        let mixedCallerEffects = """
        @sideEffects(IO.Console, Blocking)
        fn talk(msg: String) {
            println(msg)
        }

        @sideEffects(IO.Console, Blocking)
        fn okCaller() {
            let h := std.threads.launch(invocation talk("ok"))
            std.threads.join(take h)
        }

        @sideEffects(Contained)
        fn badCaller() {
            let _ := std.threads.launch(invocation talk("nope"))
        }

        fn main() {
            okCaller()
            badCaller()
        }
        """
        await assertCompileError(mixedCallerEffects, containing: "IO.Console")

        // Multi-turn REPL usage of std.threads.launch and std.threads.join
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "@sideEffects(Pure) fn triple(n: Int) -> Int = n * 3",
            session: env
        )
        let turn2 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: """
            let h := std.threads.launch(invocation triple(14))
            println(std.threads.join(take h))
            """,
            session: env
        )
        XCTAssertEqual(turn2.output, "42\n")
    }

    // MARK: - 7. Detached Task Cancellation Slot Registration

    func testThreadCoordinatorLateRegistrationAfterCompletionLeavesNoStaleCancel() {
        let coordinator = LilaThreadCoordinator()
        let canceled = CancelFlag()
        let (id, _) = coordinator.allocateThread()
        // Simulate the detached task finishing before the parent registers the cancel closure.
        coordinator.unregisterTask(id: id)
        coordinator.registerCancelableTask(id: id) { canceled.markCancelled() }

        coordinator.cancelAllRemaining()
        XCTAssertEqual(canceled.count, 0)

        let fatalCoordinator = LilaThreadCoordinator()
        let fatalCanceled = CancelFlag()
        let (fatalId, _) = fatalCoordinator.allocateThread()
        fatalCoordinator.unregisterTask(id: fatalId)
        fatalCoordinator.registerCancelableTask(id: fatalId) { fatalCanceled.markCancelled() }
        fatalCoordinator.recordFatalError(LilaRuntimeError.trap("boom"))
        XCTAssertEqual(fatalCanceled.count, 0)
    }

    func testThreadCoordinatorCancellationTracksRegisteredUnregisteredAndPendingTasks() {
        let activeCoordinator = LilaThreadCoordinator()
        let activeCanceled = CancelFlag()
        let (activeId, _) = activeCoordinator.allocateThread()
        activeCoordinator.registerCancelableTask(id: activeId) { activeCanceled.markCancelled() }
        activeCoordinator.cancelAllRemaining()
        XCTAssertEqual(activeCanceled.count, 1)

        let unregisteredCoordinator = LilaThreadCoordinator()
        let unregisteredCanceled = CancelFlag()
        let (unregisteredId, _) = unregisteredCoordinator.allocateThread()
        unregisteredCoordinator.registerCancelableTask(id: unregisteredId) { unregisteredCanceled.markCancelled() }
        unregisteredCoordinator.unregisterTask(id: unregisteredId)
        unregisteredCoordinator.cancelAllRemaining()
        XCTAssertEqual(unregisteredCanceled.count, 0)

        let pendingCoordinator = LilaThreadCoordinator()
        let pendingCanceled = CancelFlag()
        let (pendingId, _) = pendingCoordinator.allocateThread()
        pendingCoordinator.cancelAllRemaining()
        pendingCoordinator.registerCancelableTask(id: pendingId) { pendingCanceled.markCancelled() }
        XCTAssertEqual(pendingCanceled.count, 1)
    }

    func testThreadCoordinatorFatalErrorCancelsReservedTaskOnRegistration() {
        let coordinator = LilaThreadCoordinator()
        let canceled = CancelFlag()
        let (id, _) = coordinator.allocateThread()
        coordinator.recordFatalError(LilaRuntimeError.trap("fatal"))

        coordinator.registerCancelableTask(id: id) { canceled.markCancelled() }
        XCTAssertEqual(canceled.count, 1)
        XCTAssertThrowsError(try coordinator.checkFatalError()) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .trap("fatal"))
        }
    }
}
