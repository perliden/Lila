import XCTest
@testable import LilaCompiler

final class LilaVMTests: XCTestCase {
    private func assertDifferentialOutput(
        _ source: String,
        expectedOutput: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmOut = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: .vm)
        let twOut = try await LilaInterpreter.runAndCaptureOutput(source: source, backend: .treeWalk)
        XCTAssertEqual(vmOut, twOut, "VM output diverged from tree-walk interpreter", file: file, line: line)
        if let expectedOutput {
            XCTAssertEqual(vmOut, expectedOutput, file: file, line: line)
        }
    }

    private func assertDifferentialExitCode(
        _ source: String,
        expectedCode: Int32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmCode = try await LilaInterpreter(backend: .vm, output: { _ in }).run(source: source)
        let twCode = try await LilaInterpreter(backend: .treeWalk, output: { _ in }).run(source: source)
        XCTAssertEqual(vmCode, twCode, file: file, line: line)
        XCTAssertEqual(vmCode, expectedCode, file: file, line: line)
    }

    func testDifferentialArithmeticConversionsAndShortCircuit() async throws {
        let source = """
        var sideCounter: Int := 0

        @sideEffects(State)
        fn bumpAndTrue() -> Bool {
            sideCounter := sideCounter + 1
            return true
        }

        @sideEffects(State)
        fn bumpAndFalse() -> Bool {
            sideCounter := sideCounter + 10
            return false
        }

        @sideEffects(IO.Console, State)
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
            println(sideCounter)
            println(true and bumpAndFalse())
            println(sideCounter)
            return Int32(42)
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "17\n7\n60\n2\n3.5\nfalse\ntrue\n0\nfalse\n10\n")
        try await assertDifferentialExitCode(source, expectedCode: 42)
    }

    func testDifferentialStructsObjectsOperatorsAndShallowMutability() async throws {
        let source = """
        struct Vec2 {
            x: Int
            y: Int
        }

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

        @sideEffects(IO.Console)
        fn main() {
            var v := Vec2(x: 3, y: 4)
            v.x := v.x + 7
            println(v)

            let c1 := Counter()
            let c2 := Counter(value: 5)
            let c3 := c1 + c2
            println(c3.value)

            let holder := BoxHolder(ptrField: Counter(value: 100))
            holder.ptrField.add(23)
            println(holder.ptrField.value)
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "Vec2(x: 10, y: 4)\n15\n123\n")
    }

    func testDifferentialDeinitOrderTakesLocalMutPtrAndTryUnwind() async throws {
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

        @sideEffects(IO.Console)
        fn bump(p: local mut ptr NumBox) {
            p.v := p.v + 5
        }

        @sideEffects(IO.Console)
        fn failStep() -> Result<Int, String> {
            return Err("bad")
        }

        @sideEffects(IO.Console)
        fn runWithTry() -> Result<Int, String> {
            let t1 := Outer(a: Tag(id: 1), b: Tag(id: 2))
            let x := try failStep()
            return Ok(x)
        }

        @sideEffects(IO.Console)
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
        try await assertDifferentialOutput(source, expectedOutput: "15\n900\n2\n1\nbad\n")
    }

    func testDifferentialGenericsCollectionsWhereAndMatch() async throws {
        let source = """
        open std.collections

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

        @sideEffects(IO.Console)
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
        try await assertDifferentialOutput(source, expectedOutput: "12\n20\n99\n")
    }

    func testDifferentialNestedCapturingClosuresMutableAndEscaping() async throws {
        let source = """
        struct CounterBox {
            val: Int
        }

        fn makeCounter(start: Int) -> single ptr @sideEffects(none) () -> Int {
            let box: single mut ptr CounterBox := CounterBox(val: start)
            return @sideEffects(none) fn [takes box] () -> Int {
                box.val := box.val + 1
                return box.val
            }
        }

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

        @sideEffects(IO.Console)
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
        try await assertDifferentialOutput(source, expectedOutput: "11\n12\n101\n13\n10\n")
    }

    func testDifferentialComptimeReflectionThreadsAndSynchronizedObject() async throws {
        let source = """
        open std.threads

        @sideEffects(none)
        synchronized object SafeSum {
            isolated var sum: Int := 0

            public mutating fn add(n: Int) {
                self.addInner(n)
            }

            private mutating fn addInner(n: Int) {
                self.sum := self.sum + n
            }

            public fn total() -> Int {
                return self.sum
            }
        }

        @pure fn square(n: Int) -> Int = n * n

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

        @sideEffects(none)
        fn worker(acc: SafeSum, count: Int) -> Int {
            var i := 1
            while i <= count {
                acc.add(i)
                i := i + 1
            }
            return count
        }

        @sideEffects(IO.Console)
        fn main() {
            let s := SafeSum()
            let h1 := launch(invocation worker(s, 10))
            let h2 := launch(invocation worker(s, 10))
            let r1 := join(takes h1)
            let r2 := join(takes h2)
            println(comptime square(5))
            println(r1 + r2)
            println(s.total())
        }
        """
        try await assertDifferentialOutput(source, expectedOutput: "25\n20\n110\n")
    }

    func testDifferentialREPLTurnsAndErrorRollback() async throws {
        func runREPLSequence(backend: LilaExecutionBackend) async throws -> [String] {
            let env = LilaEnvironment()
            let t1 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
                source: "var counter := 10",
                environment: env,
                backend: backend
            )
            let t2 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
                source: "@sideEffects(State) fn bump(d: Int) -> Int { counter := counter + d; return counter }",
                environment: env,
                backend: backend
            )
            let t3 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
                source: "bump(5)",
                environment: env,
                backend: backend
            )
            do {
                _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
                    source: "let bad := 1 div 0",
                    environment: env,
                    backend: backend
                )
                XCTFail("Expected divisionByZero")
            } catch let err as LilaRuntimeError {
                XCTAssertEqual(err, .divisionByZero)
            }
            let t4 = try await LilaInterpreter.runInteractiveAndCaptureOutput(
                source: "counter + 1",
                environment: env,
                backend: backend
            )
            return [t1.output, t2.output, t3.output, t4.output]
        }

        let vmOutputs = try await runREPLSequence(backend: .vm)
        let twOutputs = try await runREPLSequence(backend: .treeWalk)
        XCTAssertEqual(vmOutputs, twOutputs)
        XCTAssertEqual(vmOutputs, ["", "", "15\n", "16\n"])
    }

    func testDumpIRAndBytecodeDisassembly() throws {
        let source = """
        @sideEffects(none)
        synchronized object Box {
            isolated var val: Int := 0
            public mutating fn inc() {
                self.val := self.val + 1
            }
        }

        fn makeAdder(base: Int) -> @pure (Int) -> Int {
            return @pure fn [base] (x: Int) -> Int {
                return base + x
            }
        }

        @sideEffects(IO.Console)
        fn main() {
            let f := makeAdder(10)
            println(f(5))
            let b := Box()
            b.inc()
        }
        """
        let dumped = try LilaInterpreter.dumpIR(source: source, includeBytecode: true)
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
        await assertThrowsAsync(try await LilaInterpreter.runAndCaptureOutput(source: stepLimit, backend: .vm)) { err in
            guard case LilaCompileError.comptimeLimitExceeded = err else {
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
        await assertThrowsAsync(try await LilaInterpreter.runAndCaptureOutput(source: depthLimit, backend: .vm)) { err in
            guard case LilaCompileError.comptimeLimitExceeded = err else {
                XCTFail("Expected comptimeLimitExceeded, got \(err)")
                return
            }
        }

        let circularGlobal = """
        @pure fn readA() -> Int = gA
        let gA: Int := comptime readA()
        fn main() {
            println(gA)
        }
        """
        await assertThrowsAsync(try await LilaInterpreter.runAndCaptureOutput(source: circularGlobal, backend: .vm)) { err in
            guard case LilaCompileError.comptimeError(let msg) = err else {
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
        await assertThrowsAsync(try await LilaInterpreter.runAndCaptureOutput(source: mutableGlobalRead, backend: .vm)) { err in
            guard case LilaCompileError.comptimeUnsupportedOperation = err else {
                XCTFail("Expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }
    }
}
