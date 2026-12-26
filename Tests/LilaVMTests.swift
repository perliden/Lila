import XCTest
@testable import LilaCompiler

final class LilaVMTests: LilaTestCase {
    private func assertVMOutput(
        _ source: String,
        expectedOutput: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmOut = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(vmOut, expectedOutput, file: file, line: line)
    }

    private func assertVMExitCode(
        _ source: String,
        expectedCode: Int32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmCode = try await LilaRunner(output: { _ in }).run(source: source)
        XCTAssertEqual(vmCode, expectedCode, file: file, line: line)
    }

    func testVMArithmeticConversionsAndShortCircuit() async throws {
        let source = """
        @sideEffects(IO.Console, Blocking)
        fn bumpAndTrue() -> Bool {
            println("bumpTrue")
            return true
        }

        @sideEffects(IO.Console, Blocking)
        fn bumpAndFalse() -> Bool {
            println("bumpFalse")
            return false
        }

        @sideEffects(IO.Console, Blocking)
        fn main() -> Int32 {
            let a: Int16 := Int16(12)
            let b: Int16 := Int16(5)
            println(a + b)
            println(a - b)
            println(a * b)
            println(a div b)
            println(Float(7) / Float(2))
            println(false and bumpAndTrue())
            println(true or bumpAndFalse())
            println(true and bumpAndFalse())
            return Int32(42)
        }
        """
        try await assertVMOutput(source, expectedOutput: "17\n7\n60\n2\n3.5\nfalse\ntrue\nbumpFalse\nfalse\n")
        try await assertVMExitCode(source, expectedCode: 42)
    }

    func testVMStructsObjectsOperatorsAndShallowMutability() async throws {
        let source = """
        struct Vec2 {
            x: Int
            y: Int
        }

        @sideEffects(Contained)
        object Counter {
            public var value: Int := 10
            public mutating fn add(delta: Int) {
                self.value := self.value + delta
            }
            public operator +(lhs: Counter, rhs: Counter) -> Counter {
                return Counter(value: lhs.value + rhs.value)
            }
        }

        struct BoxHolder {
            ptrField: single mut ptr Counter
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            var v := Vec2(x: 3, y: 4)
            v.x := v.x + 7
            println(v)

            let c1 := Counter()
            let c2 := Counter(value: 5)
            let c3 := c1 + c2
            println(c3.value)

            let ptrC: single mut ptr Counter := Counter(value: 100)
            ptrC.add(23)
            println(ptrC.value)
        }
        """
        try await assertVMOutput(source, expectedOutput: "Vec2(x: 10, y: 4)\n15\n123\n")
    }

    func testVMDeinitOrderTakesLocalMutPtrAndTryUnwind() async throws {
        let source = """
        struct Tag {
            id: Int
            deinit { println(id) }
        }

        struct Outer {
            a: Tag
            b: Tag
            deinit { println(900) }
        }

        struct NumBox {
            v: Int
        }

        @sideEffects(IO.Console, Blocking)
        fn bump(p: mut NumBox) {
            p.v := p.v + 5
        }

        @sideEffects(IO.Console, Blocking)
        fn failStep() -> Result<Int, String> {
            return Err("bad")
        }

        @sideEffects(IO.Console, Blocking)
        fn runWithTry() -> Result<Int, String> {
            let t1 := Outer(a: Tag(id: 1), b: Tag(id: 2))
            let x := try failStep()
            return Ok(x)
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            var num := NumBox(v: 10)
            bump(mut num)
            println(num.v)

            let res := runWithTry()
            match res {
                Ok(v) => { println(v) }
                Err(e) => { println(e) }
            }
        }
        """
        try await assertVMOutput(source, expectedOutput: "15\n900\n2\n1\nbad\n")
    }

    func testVMGenericsCollectionsWhereAndMatch() async throws {
        let source = """
        open std.collections

        @sideEffects(Contained)
        fn sumEvens(arr: Array<Int>) -> Int {
            return sumFiltered(arr)
        }
        where {
            fn isEven(n) = (n div 2) * 2 == n
            fn sumFiltered(xs) -> Int {
                var total := 0
                for v in xs {
                    if isEven(v) {
                        total := total + v
                    }
                }
                return total
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            var nums: Array<Int> := [1, 2, 3, 4, 5, 6]
            println(sumEvens(nums))
            let fixed: FixedArray<Int, 3> := [10, 20, 30]
            println(fixed.get(1))
            let opt: Optional<Int> := Some(99)
            match opt {
                Some(v) => { println(v) }
                None => { println(-1) }
            }
        }
        """
        try await assertVMOutput(source, expectedOutput: "12\n20\n99\n")
    }

    func testVMNestedCapturingClosuresMutableAndEscaping() async throws {
        let source = """
        struct CounterBox {
            val: Int
        }

        @sideEffects(Contained)
        fn makeCounter(start: Int) -> single const ptr @sideEffects(Contained) () -> Int {
            let box: single mut ptr CounterBox := CounterBox(val: start)
            return @sideEffects(Contained) fn [take box] () -> Int {
                box.val := box.val + 1
                return box.val
            }
        }

        @sideEffects(Pure)
        fn testSiblingAndWhere(limit: Int) -> Int {
            return loopRec(0, limit, 0)
        }
        where {
            fn addOne(n: Int) -> Int = n + 1
            fn loopRec(cur: Int, limit: Int, acc: Int) -> Int {
                if cur >= limit {
                    return acc
                }
                return loopRec(addOne(cur), limit, acc + cur)
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let c1 := makeCounter(10)
            let c2 := makeCounter(100)
            println(c1())
            println(c1())
            println(c2())
            println(c1())
            println(testSiblingAndWhere(5))
        }
        """
        try await assertVMOutput(source, expectedOutput: "11\n12\n101\n13\n10\n")
    }

    func testVMComptimeReflectionThreadsAndSynchronizedObject() async throws {
        let source = """
        open std.threads

        @sideEffects(Contained)
        synchronized object SafeSum {
            isolated var sum: Int := 0

            public mutating fn add(n: Int) {
                self.addInner(n)
            }

            isolated mutating fn addInner(n: Int) {
                self.sum := self.sum + n
            }

            public fn total() -> Int {
                return self.sum
            }
        }

        @sideEffects(Pure) fn square(n: Int) -> Int = n * n

        let lazyConst := square(6)

        comptime {
            if lazyConst != 36 {
                compileError("lazyConst mismatch")
            }
            let fields := reflect.fields(SafeSum)
            if fields.count() != 1 or fields.get(0).name() != "sum" {
                compileError("SafeSum reflection mismatch")
            }
        }

        @sideEffects(Sync.Write)
        fn worker(acc: sync mut ptr SafeSum, count: Int) -> Int {
            var i := 1
            while i <= count {
                acc.add(i)
                i := i + 1
            }
            return count
        }

        @sideEffects(IO.Console, Threads, Sync, Blocking)
        fn main() {
            let s := SafeSum()
            let h1 := launch(invocation worker(s, 10))
            let h2 := launch(invocation worker(s, 10))
            let r1 := join(take h1)
            let r2 := join(take h2)
            println(comptime square(5))
            println(r1 + r2)
            println(s.total())
        }
        """
        try await assertVMOutput(source, expectedOutput: "25\n20\n110\n")
    }

    func testVMREPLTurnsAndErrorRollback() async throws {
        let env = LilaREPLSession()
        let t1 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "var counter := 10",
            session: env
        )
        let t2 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "@sideEffects(Globals) fn bump(d: Int) -> Int { counter := counter + d; return counter }",
            session: env
        )
        let t3 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "bump(5)",
            session: env
        )
        do {
            _ = try await LilaRunner.runInteractiveAndCaptureOutput(
                source: "let bad := 1 div 0",
                session: env
            )
            XCTFail("Expected divisionByZero")
        } catch let err as LilaRuntimeError {
            XCTAssertEqual(err, .divisionByZero)
        }
        let t4 = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "counter + 1",
            session: env
        )
        let vmOutputs = [t1.output, t2.output, t3.output, t4.output]
        XCTAssertEqual(vmOutputs, ["", "", "15\n", "16\n"])
    }

    func testDumpIRAndBytecodeDisassembly() throws {
        let source = """
        @sideEffects(Contained)
        synchronized object Box {
            isolated var val: Int := 0
            public mutating fn inc() {
                self.val := self.val + 1
            }
        }

        @sideEffects(Pure)
        fn makeAdder(base: Int) -> @sideEffects(Pure) (Int) -> Int {
            return @sideEffects(Pure) fn [base] (x: Int) -> Int {
                return base + x
            }
        }

        @sideEffects(IO.Console, Sync.Write)
        fn main() {
            let f := makeAdder(10)
            println(f(5))
            let b := Box()
            b.inc()
        }
        """
        let dumped = try LilaRunner.dumpIR(source: source, includeBytecode: true)
        XCTAssertTrue(dumped.contains("=== LILA IR Module ==="))
        XCTAssertTrue(dumped.contains("alloc_cell"))
        XCTAssertTrue(dumped.contains("make_closure"))
        XCTAssertTrue(dumped.contains("lock_monitor"))
        XCTAssertTrue(dumped.contains("unlock_monitor"))
        XCTAssertTrue(dumped.contains("=== LILA Bytecode Module ==="))
        XCTAssertTrue(dumped.contains("MAKE_CLOSURE"))
        XCTAssertTrue(dumped.contains("LOCK_MONITOR"))
    }

    func testComptimeVMLimitsAndRestrictions() async throws {
        let stepLimit = """
        comptime fn spin() -> Int {
            var i := 0
            while i < 200000 {
                i := i + 1
            }
            return i
        }
        fn main() {
            println(comptime spin())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: stepLimit)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .comptimeLimitExceeded = compileErr.kind else {
                XCTFail("Expected comptimeLimitExceeded, got \(err)")
                return
            }
        }

        let depthLimit = """
        comptime fn dive(n: Int) -> Int {
            if n == 0 { return 0 }
            return dive(n - 1) + 1
        }
        fn main() {
            println(comptime dive(300))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: depthLimit)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .comptimeLimitExceeded = compileErr.kind else {
                XCTFail("Expected comptimeLimitExceeded, got \(err)")
                return
            }
        }

        let circularGlobal = """
        @sideEffects(Pure) fn readA() -> Int = gA
        let gA: Int := comptime readA()
        fn main() {
            println(gA)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: circularGlobal)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .comptimeError(let msg) = compileErr.kind else {
                XCTFail("Expected circular global comptimeError, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("circular global"))
        }

        let mutableGlobalRead = """
        var mutG := 7
        comptime fn readMut() -> Int = mutG
        fn main() {
            println(comptime readMut())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutableGlobalRead)) { err in
            guard let compileErr = err as? LilaCompileError,
                  case .comptimeUnsupportedOperation = compileErr.kind else {
                XCTFail("Expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }
    }

    func testVMNestedDropDuringDeinitDoesNotDropOuterFieldsEarly() async throws {
        let source = """
        struct Plain {
            id: Int
        }

        struct Inner {
            id: Int
            deinit { println(id) }
        }

        struct Outer {
            inner: Inner
            deinit {
                println("outer-begin")
                var scratch: single const ptr Plain := Plain(id: 1)
                scratch := Plain(id: 2)
                println("outer-end")
            }
        }

        @sideEffects(IO.Console, Blocking)
        fn main() {
            let o := Outer(inner: Inner(id: 7))
            println("main")
        }
        """
        try await assertVMOutput(source, expectedOutput: "main\nouter-begin\nouter-end\n7\n")
    }

    func testVMIsolatedDeinitRegionSurvivesNestedDrop() async throws {
        let source = """
        struct Scratch {
            id: Int
        }

        @sideEffects(IO, Blocking)
        isolated object Engine {
            var node: link Node

            public fn init() {
                self.node := Node(value: 42)
            }

            deinit {
                println("begin")
                println(self.node.value)
                var scratch: single const ptr Scratch := Scratch(id: 1)
                scratch := Scratch(id: 2)
                println("after")
                println(self.node.value)
            }
        } where {
            struct Node {
                value: Int
            }
        }

        @sideEffects(IO, Blocking)
        fn main() {
            let e := Engine()
            println("main")
        }
        """
        try await assertVMOutput(source, expectedOutput: "main\nbegin\n42\nafter\n42\n")
    }
}
