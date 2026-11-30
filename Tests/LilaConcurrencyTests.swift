import XCTest
@testable import LilaCompiler

final class LilaConcurrencyTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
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
        code: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard case let LilaCompileError.pointerError(actualCode, _) = error else {
                XCTFail("Expected pointerError(\(code.rawValue)), got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(actualCode, code, file: file, line: line)
        }
    }

    // MARK: - 1. Invocations & execute

    func testInvocationCreationLeftToRightEvalAndExecute() async throws {
        let source = """
        @sideEffects(IO.Console)
        func trace(label: String, val: Int) -> Int {
            println("eval:" ++ label)
            return val
        }

        @sideEffects(IO.Console)
        func combine(a: Int, b: Int) -> Int {
            println("body")
            return a + b
        }

        @sideEffects(IO.Console)
        func ping(msg: String) {
            println("ping:" ++ msg)
        }

        func main() {
            let inv := invocation combine(trace("first", 10), trace("second", 32))
            println("created")
            let sum := execute(takes inv)
            println(sum)

            let voidInv: single ptr @sideEffects(IO.Console) Invocation<Void> := invocation ping("ok")
            execute(takes voidInv)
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

        func failNow() -> Int {
            panic("boom")
            return 0
        }

        func takeOne(takes r: single ptr Res, n: Int) {}

        func main() {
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
        let interpreter = LilaInterpreter { chunk in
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

        func consumeTwo(takes a: single ptr Res, takes b: single ptr Res) {}

        func main() {
            let r1: single ptr Res := Res(id: 1)
            let r2: single ptr Res := Res(id: 2)
            let inv := invocation consumeTwo(takes r1, takes r2)
            println("before-scope-exit")
        }
        """
        try await assertEqualAsync(try await run(source), "before-scope-exit\n2\n1\n")
    }

    func testInvocationSingleUseAndNoCopyRejected() async throws {
        let doubleUse = """
        @pure func work() -> Int { return 1 }
        func main() {
            let inv := invocation work()
            println(execute(takes inv))
            println(execute(takes inv))
        }
        """
        await assertPointerError(doubleUse, code: .LP001)

        let copyAttempt = """
        @pure func work() -> Int { return 1 }
        func main() {
            let inv := invocation work()
            let invCopy := inv
            println(execute(takes invCopy))
        }
        """
        await assertPointerError(copyAttempt, code: .LP002)

        let multiplePtrInv = """
        @pure func work() -> Int { return 1 }
        func takeMul(p: multiple ptr @pure Invocation<Int>) {}
        func main() {}
        """
        await assertPointerError(multiplePtrInv, code: .LP013)

        let multiplePtrHandle = """
        func takeMul(h: multiple ptr LiThreadHandle<Int>) {}
        func main() {}
        """
        await assertPointerError(multiplePtrHandle, code: .LP013)
    }

    func testInvocationEffectsSubtypingAndAnnotationPlacement() async throws {
        let validEffects = """
        @pure func p() -> Int { return 5 }

        @sideEffects(IO.Console)
        func log(msg: String) { println(msg) }

        @pure func runPure(takes inv: single ptr @pure Invocation<Int>) -> Int {
            return execute(takes inv)
        }

        @sideEffects(IO)
        func runIO(takes inv: single ptr @sideEffects(IO) Invocation<Void>) {
            execute(takes inv)
        }

        func main() {
            let i1: single ptr @pure Invocation<Int> := invocation p()
            let i2: single ptr @sideEffects(IO.Console) Invocation<Int> := invocation p()
            println(runPure(takes i1))
            println(execute(takes i2))

            let i3 := invocation log("subtyped")
            runIO(takes i3)
        }
        """
        try await assertEqualAsync(try await run(validEffects), "5\n5\nsubtyped\n")

        let pureRejectsIO = """
        @sideEffects(IO.Console) func say() { println("hi") }
        @pure func bad() {
            let inv := invocation say()
            execute(takes inv)
        }
        func main() {}
        """
        await assertCompileError(pureRejectsIO)

        let noneRejectsIO = """
        @sideEffects(IO.Console) func say() { println("hi") }
        func bad(inv: single ptr @sideEffects(IO.Console) Invocation<Void>) {
            execute(takes inv)
        }
        func main() {}
        """
        await assertCompileError(noneRejectsIO, containing: "IO.Console")

        // Effect annotations on pointer modifiers MUST fail syntax check
        for badSyntax in [
            "func f(p: @pure single ptr Invocation<Int>) {} func main() {}",
            "func f(p: @sideEffects(IO) local ptr Int) {} func main() {}",
            "func f(p: @pure single ptr Int) {} func main() {}"
        ] {
            await assertThrowsAsync(try await run(badSyntax)) { err in
                XCTAssertTrue(err is LilaParseError, "Expected LilaParseError for '\(badSyntax)', got \(err)")
            }
        }
    }

    func testInvocationLocalPtrTaintAndEscapePrevention() async throws {
        let sameScopeOk = """
        struct Box { val: Int }
        func read(d: local ptr Box) -> Int { return d.val }
        func main() {
            let x := Box(val: 21)
            let inv := invocation read(x)
            println(execute(takes inv))
        }
        """
        try await assertEqualAsync(try await run(sameScopeOk), "21\n")

        let returnLocalInvocation = """
        struct Box { val: Int }
        func read(d: local ptr Box) -> Int { return d.val }
        func makeLocalInv() -> single ptr Invocation<Int> {
            let x := Box(val: 21)
            let inv := invocation read(x)
            return inv
        }
        func main() {}
        """
        await assertPointerError(returnLocalInvocation, code: .LP005)
    }

    func testInvocationEqualityPrintingAndIsolationBan() async throws {
        let eqRejected = """
        @pure func f() -> Int { return 1 }
        func main() {
            let a := invocation f()
            let b := invocation f()
            println(a == b)
        }
        """
        await assertCompileError(eqRejected)

        let printRejected = """
        @pure func f() -> Int { return 1 }
        func main() {
            let a := invocation f()
            println(a)
        }
        """
        await assertCompileError(printRejected)

        let isolatedBanned = """
        struct SecretBox { p: multiple ptr Int }
        object Vault {
            isolated var secret: SecretBox := SecretBox(p: 42)
            public func work() -> single ptr Invocation<Int> {
                return invocation peek(self.secret)
            }
        }
        func peek(x: SecretBox) -> Int { return 1 }
        func main() {}
        """
        await assertCompileError(isolatedBanned, containing: "isolated")
    }

    // MARK: - 2. takes comptime & Static Uniqueness

    func testTakesComptimeSpecializationAndForwarding() async throws {
        let source = """
        @pure func add(a: Int, b: Int) -> Int { return a + b }
        @pure func square(n: Int) -> Int { return n * n }

        func forwardExec<R>(takes comptime job: single ptr Invocation<R>) -> R {
            return execute(takes job)
        }

        @sideEffects(IO.Console)
        func logAndExec<R>(takes comptime job: single ptr Invocation<R>) -> R {
            comptime {
                let args := reflect.args(job)
                let retName := reflect.returnType(job).name()
                if retName != "Int64" || args.count() < 1 || !reflect.isPure(job) {
                    compileError("unexpected invocation metadata")
                }
            }
            println(comptime reflect.args(job).count())
            return forwardExec(takes job)
        }

        func main() {
            let j1 := invocation add(10, 20)
            let j2 := invocation square(7)
            println(logAndExec(takes j1))
            println(logAndExec(takes j2))
        }
        """
        try await assertEqualAsync(try await run(source), "2\n30\n1\n49\n")
    }

    func testTakesComptimeRejectsInvalidSignaturesAndUniqueness() async throws {
        let wrongKeywordOrder = """
        func bad(comptime takes fn: single ptr Invocation<Int>) -> Int {
            return execute(takes fn)
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(wrongKeywordOrder)) { err in
            XCTAssertTrue(err is LilaParseError, "Expected LilaParseError, got \(err)")
        }

        let comptimeOnNonInvocation = """
        func bad(takes comptime x: Int) -> Int { return x }
        func main() {}
        """
        await assertPointerError(comptimeOnNonInvocation, code: .LP012)

        let branchDivergence = """
        @pure func f1() -> Int { return 1 }
        @pure func f2() -> Int { return 2 }
        func inspect(takes comptime fn: single ptr @pure Invocation<Int>) -> Int {
            return execute(takes fn)
        }
        func runBranch(cond: Bool) -> Int {
            var inv := invocation f1()
            if cond {
                inv := invocation f2()
            }
            return inspect(takes inv)
        }
        func main() {}
        """
        await assertCompileError(branchDivergence)

        let nonComptimeParamPassedToComptime = """
        func inspect(takes comptime fn: single ptr Invocation<Int>) -> Int {
            return execute(takes fn)
        }
        func relay(fn: single ptr Invocation<Int>) -> Int {
            return inspect(takes fn)
        }
        func main() {}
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

        @pure func calc(takes v: single ptr Pair, mul: multiple ptr Int, loc: local ptr UserId) -> Choice {
            return Choice.One(v.a)
        }

        comptime {
            let retType := reflect.returnType(calc)
            if retType.name() != "Choice" {
                compileError("expected Choice returnType")
            }
            if !reflect.isUnion(retType) || reflect.isStruct(retType) {
                compileError("Choice should be union")
            }
            let vars := reflect.variants(retType)
            if vars.count() != 2 {
                compileError("expected 2 variants")
            }
            if vars.get(1).fieldCount() != 2 || vars.get(1).fieldTypeHandle(1).name() != "Bool" {
                compileError("variant fieldTypeHandle mismatch")
            }

            let fields := reflect.fields(Pair)
            if fields.count() != 2 || fields.get(0).type().name() != "Int64" {
                compileError("struct field type() mismatch")
            }

            let ps := reflect.params(calc)
            if !reflect.isPointer(ps.get(0).type()) || reflect.pointerAccess(ps.get(0).type()) != "single" {
                compileError("param 0 pointer reflection mismatch")
            }
            if reflect.pointerAccess(ps.get(1).type()) != "multiple" || reflect.isPointerMutable(ps.get(1).type()) {
                compileError("param 1 pointer reflection mismatch")
            }
            if reflect.pointerAccess(ps.get(2).type()) != "local" {
                compileError("param 2 pointer reflection mismatch")
            }
            if !reflect.isNewtype(reflect.pointee(ps.get(2).type())) {
                compileError("pointee should be newtype UserId")
            }
            if reflect.underlyingType(reflect.pointee(ps.get(2).type())).name() != "Int64" {
                compileError("underlyingType of UserId should be Int64")
            }
        }

        func inspectInv(takes comptime inv: single ptr Invocation<Choice>) -> String {
            let argCnt := comptime reflect.args(inv).count()
            let rName := comptime reflect.returnType(inv).name()
            let a0Access := comptime reflect.args(inv).get(0).access()
            let a0Trans := comptime reflect.args(inv).get(0).isTransferred()
            let a2Access := comptime reflect.args(inv).get(2).access()
            if argCnt == 3 && a0Trans && a0Access == "single" && a2Access == "local" {
                return "3->" ++ rName
            }
            return "bad"
        }

        func main() {
            var p: single ptr Pair := Pair(a: 1, b: "ok")
            let m: multiple ptr Int := 2
            let u: UserId := UserId(9)
            let inv := invocation calc(takes p, m, u)
            println(inspectInv(takes inv))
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

        @pure func compute(x: Int) -> Int { return x * 3 }

        func bump(takes p: single ptr Packet) -> single ptr Packet {
            return Packet(id: p.id + 10)
        }

        @sideEffects(IO.Console)
        func logWorker(msg: String) {
            println(msg)
        }

        func main() {
            let inv1 := invocation compute(14)
            let h1 := std.threads.launch(takes inv1)
            let h2 := std.threads.launch(invocation logWorker("worker-log"))
            let pkt: single ptr Packet := Packet(id: 5)
            let h3 := std.threads.launch(invocation bump(takes pkt))

            let r1 := std.threads.join(takes h1)
            std.threads.join(takes h2)
            let r3 := std.threads.join(takes h3)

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

        @pure func makeResFast() -> single ptr Res {
            return Res(tag: "fast")
        }

        @pure func makeResSlow() -> single ptr Res {
            var i := 0
            while i < 2000 {
                i := i + 1
            }
            return Res(tag: "slow")
        }

        func spawnDetachedFast() {
            let _ := std.threads.launch(invocation makeResFast())
            var i := 0
            while i < 5000 {
                i := i + 1
            }
        }

        func spawnDetachedSlow() {
            let _ := std.threads.launch(invocation makeResSlow())
        }

        func main() {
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
        @sideEffects(State) func bump() { counter := counter + 1 }
        func main() {
            let _ := std.threads.launch(invocation bump())
        }
        """
        await assertCompileError(stateRejected)

        let localRejected = """
        struct Box { val: Int }
        func read(p: local ptr Box) -> Int { return p.val }
        func main() {
            let x := Box(val: 10)
            let h := std.threads.launch(invocation read(x))
            println(std.threads.join(takes h))
        }
        """
        await assertCompileError(localRejected, containing: "local access cannot cross threads")

        let mutableMulRejected = """
        func tweak(p: multiple mut ptr Int) { p := 1 }
        func main() {
            var p: multiple mut ptr Int := 0
            let _ := std.threads.launch(invocation tweak(mut p))
        }
        """
        await assertCompileError(mutableMulRejected, containing: "mutable multiple ptr cannot cross threads")

        let immutableMulAllowed = """
        struct Box { val: Int }
        func readMul(p: multiple ptr Box) -> Int { return p.val }
        func main() {
            let p: multiple ptr Box := Box(val: 88)
            let h := std.threads.launch(invocation readMul(p))
            println(std.threads.join(takes h))
        }
        """
        try await assertEqualAsync(try await run(immutableMulAllowed), "88\n")

        let cyclicUnionNonTransferable = """
        union BadList =
            | Cons(head: multiple mut ptr Int, tail: BadList)
            | Nil

        func inspect(l: BadList) -> Int { return 1 }

        func main() {
            let _ := std.threads.launch(invocation inspect(BadList.Nil))
        }
        """
        await assertCompileError(cyclicUnionNonTransferable, containing: "cannot cross threads")

        let cyclicUnionTransferable = """
        union GoodList =
            | Cons(head: Int, tail: GoodList)
            | Nil

        func countNodes(l: GoodList) -> Int { return 2 }

        func main() {
            let h := std.threads.launch(invocation countNodes(GoodList.Cons(1, GoodList.Nil)))
            println(std.threads.join(takes h))
        }
        """
        try await assertEqualAsync(try await run(cyclicUnionTransferable), "2\n")

        let pureCallerRejected = """
        @pure func worker() -> Int { return 1 }
        @pure func bad() -> single ptr LiThreadHandle<Int> {
            return std.threads.launch(invocation worker())
        }
        func main() {}
        """
        await assertCompileError(pureCallerRejected)

        let smugglingIORejected = """
        @sideEffects(IO.Console) func talk() { println("hi") }
        @sideEffects(none) func smuggle() {
            let _ := std.threads.launch(invocation talk())
        }
        func main() {}
        """
        await assertCompileError(smugglingIORejected, containing: "IO.Console")

        let directSpawnRejected = """
        @pure func worker() -> Int { return 1 }
        func main() {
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
            @sideEffects(IO.Console)
            public func log(msg: String) {
                println(msg)
            }
        }

        @sideEffects(IO.Console)
        func handleClient(takes conn: single ptr Connection, logger: multiple ptr Logger) {
            logger.log("handled")
        }

        @sideEffects(none)
        func acceptLoop(takes conn: single ptr Connection, logger: multiple ptr Logger) {
            let handle := std.threads.launch(
                invocation handleClient(takes conn, logger)
            )
            std.threads.join(takes handle)
        }

        func main() {
            let logger: multiple ptr Logger := Logger()
            let conn: single ptr Connection := Connection(id: 7)
            acceptLoop(takes conn, logger)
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

        @sideEffects(none)
        func handleClient(takes conn: single ptr Connection, tag: multiple ptr String) -> Int {
            return conn.id + 100
        }

        @sideEffects(none)
        func acceptLoop(takes conn: single ptr Connection, tag: multiple ptr String) -> single ptr LiThreadHandle<Int> {
            return std.threads.launch(
                invocation handleClient(takes conn, tag)
            )
        }

        func main() {
            let tag: multiple ptr String := "tcp"
            let conn: single ptr Connection := Connection(id: 7)
            let handle := acceptLoop(takes conn, tag)
            println(std.threads.join(takes handle))
        }
        """
        try await assertEqualAsync(try await run(workedValid), "7\n107\n")
    }

    // MARK: - 6. Genuine Concurrency & Thread Error Halting

    func testConcurrentExecutionAndThreadErrorPropagation() async throws {
        let concurrentWork = """
        @pure func sumRange(start: Int, count: Int) -> Int {
            var acc := 0
            var i := 0
            while i < count {
                acc := acc + start + i
                i := i + 1
            }
            return acc
        }

        func main() {
            let h1 := std.threads.launch(invocation sumRange(1, 500))
            let h2 := std.threads.launch(invocation sumRange(501, 500))
            let h3 := std.threads.launch(invocation sumRange(1001, 500))
            let total := std.threads.join(takes h1) + std.threads.join(takes h2) + std.threads.join(takes h3)
            println(total)
        }
        """
        // sum(1..1500) = 1500 * 1501 / 2 = 1125750
        try await assertEqualAsync(try await run(concurrentWork), "1125750\n")

        let joinedThreadTrap = """
        func failWorker() -> Int {
            panic("worker exploded")
            return 0
        }

        func main() {
            let h := std.threads.launch(invocation failWorker())
            println(std.threads.join(takes h))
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
        func failSoon() {
            var x := 0
            let _ := 10 / x
        }

        func main() {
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

        @pure func work(x: Int) -> Int = x + 1

        func main() {
            let h := launch(invocation work(41))
            println(join(takes h))
        }
        """
        try await assertEqualAsync(try await run(openModuleSource), "42\n")

        // Old `LiThread.launch`, unqualified `join`, and direct `__joinThread` are rejected
        await assertCompileError("""
        @pure func work() -> Int = 1
        func main() {
            let _ := LiThread.launch(invocation work())
        }
        """)

        await assertCompileError("""
        @pure func work() -> Int = 1
        func main() {
            let h := std.threads.launch(invocation work())
            let _ := join(takes h)
        }
        """)

        await assertCompileError("""
        @pure func work() -> Int = 1
        func main() {
            let h := std.threads.launch(invocation work())
            let _ := __joinThread(takes h)
        }
        """)

        // `@pure` caller cannot call `std.threads.join`
        await assertCompileError("""
        @pure func waitFor(takes h: single ptr LiThreadHandle<Int>) -> Int {
            return std.threads.join(takes h)
        }
        func main() {}
        """)

        // `reflect.callerSideEffects()` and `reflect.callerPermitsSideEffect(...)`
        let callerEffectsSource = """
        @sideEffects(IO)
        func ioCaller() -> String {
            comptime {
                let effs := reflect.callerSideEffects()
                if effs.count() != 1 || effs[0] != "IO" {
                    compileError("expected IO in callerSideEffects")
                }
                if !reflect.callerPermitsSideEffect("IO.Console") {
                    compileError("expected IO to permit IO.Console")
                }
                if reflect.callerPermitsSideEffect("Time") {
                    compileError("expected IO not to permit Time")
                }
            }
            return "ok"
        }

        @sideEffects(IO.Console)
        func talk(msg: String) {
            println(msg)
        }

        @sideEffects(IO.Console)
        func allowedLauncher() {
            let h := std.threads.launch(invocation talk("allowed"))
            std.threads.join(takes h)
        }

        func main() {
            println(ioCaller())
            allowedLauncher()
        }
        """
        try await assertEqualAsync(try await run(callerEffectsSource), "ok\nallowed\n")

        // Specialization cache distinguishes caller effects for the exact same worker function
        let mixedCallerEffects = """
        @sideEffects(IO.Console)
        func talk(msg: String) {
            println(msg)
        }

        @sideEffects(IO.Console)
        func okCaller() {
            let h := std.threads.launch(invocation talk("ok"))
            std.threads.join(takes h)
        }

        @sideEffects(none)
        func badCaller() {
            let _ := std.threads.launch(invocation talk("nope"))
        }

        func main() {
            okCaller()
            badCaller()
        }
        """
        await assertCompileError(mixedCallerEffects, containing: "IO.Console")

        // Multi-turn REPL usage of std.threads.launch and std.threads.join
        let env = LilaEnvironment()
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "@pure func triple(n: Int) -> Int = n * 3",
            environment: env
        )
        let turn2 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: """
            let h := std.threads.launch(invocation triple(14))
            println(std.threads.join(takes h))
            """,
            environment: env
        )
        XCTAssertEqual(turn2.output, "42\n")
    }
}
