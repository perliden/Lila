import XCTest
@testable import LilaCompiler

final class LilaWhereModuleTests: XCTestCase {
    private func runOutput(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private func runWithWarnings(_ source: String) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaInterpreter.runAndCaptureOutputWithWarnings(source: source)
    }

    private func checkWithWarnings(_ source: String) throws -> [LilaCompileWarning] {
        try LilaInterpreter.checkOnlyWithWarnings(files: [LilaSourceFile(name: "main.lila", source: source)])
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void = { _ in }
    ) async {
        await assertThrowsAsync(try await runOutput(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    // MARK: - 1. Syntax & Parsing

    func testSyntaxFormsAndFormatting() async throws {
        let source = """
        // Empty where block, multiline placement, same-line and next-line braceless forms, expression bodies
        func emptyWhere(x: Int) -> Int {
            return x + 1
        } where {}

        func bracelessSameLine(x: Int) -> Int = double(x) where func double(a) = a * 2

        func bracelessNextLine(a: Int, b: Int) -> Int {
            return square(a) + square(b)
        }
        where
            func square(n) = n * n

        func bracedMultiline(n: Int) -> Int {
            return inc(triple(n))
        }
        where {
            func triple(v) = v * 3
            func inc(v) = v + 1
        }

        func withAnnotatedBraceless(x: Int) -> Int = helper(x)
        where
            @pure func helper(v) = v + 10

        func main() {
            println(emptyWhere(4))
            println(bracelessSameLine(5))
            println(bracelessNextLine(3, 4))
            println(bracedMultiline(4))
            println(withAnnotatedBraceless(2))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "5\n10\n25\n13\n12\n")
    }

    func testWhereParseErrors() {
        let invalidSources = [
            // Second where clause on same callable
            """
            func f() -> Int = 1
            where { func a() = 1 }
            where { func b() = 2 }
            """,
            // Opening '{' on subsequent line
            """
            func f() -> Int = a()
            where
            {
                func a() = 1
            }
            """,
            // Stray where without preceding callable
            """
            let x := 1
            where { func a() = 1 }
            """,
            // `where` reserved keyword cannot be used as identifier
            "func where() -> Int = 1",
            "let where := 5",
        ]
        for bad in invalidSources {
            XCTAssertThrowsError(try parseLila(source: bad), "Expected parse error for:\n\(bad)")
        }
    }

    // MARK: - 2. Permitted & Forbidden Declarations + `open` Scoping

    func testPermittedDeclarationsAndConstantOrdering() async throws {
        let source = """
        open std.collections

        func runDemo() -> Int {
            let pair := Boxed(first: OFFSET, second: comptime scaled(BASE))
            let shape := Shape.Rect(w: pair.first, h: pair.second)
            let tagged := MyTag(pair.second)
            var obj := Accum(start: Int(tagged))
            obj.add(step())
            return matchArea(shape) + obj.read()
        }
        where {
            // Constants intentionally out of dependency order (sorted topologically & evaluated at compile time)
            let OFFSET := BASE + 2
            let BASE := 3

            struct Boxed {
                first: Int
                second: Int
            }

            union Shape =
                | Rect(w: Int, h: Int)
                | Empty

            newtype MyTag = Int

            alias StepFn = step
            alias TagAlias = MyTag

            typespec Combiner = object {
                func combine(a: Int, b: Int) -> Int
            }

            sealed typespec LocalFlag for Int, String = object {}

            comptime {
                let check := scaled(4)
                if check != 12 {
                    compileError("unexpected comptime value in where")
                }
            }

            object Accum {
                private var total: Int
                public func init(start: Int) { self.total := start }
                public mutating func add(delta: Int) { self.total := self.total + delta }
                public func read() -> Int = self.total
            }

            comptime func scaled(x: Int) -> Int = x * BASE
            func step() -> Int = StepFnImpl()
            func StepFnImpl() -> Int = 5

            func matchArea(s: Shape) -> Int {
                match s {
                    Rect(w, h) => { return w * h }
                    Empty => { return 0 }
                }
            }
        }

        func main() {
            println(runDemo())
        }
        """
        // OFFSET = 5, BASE = 3, scaled(3) = 9 => Rect(5, 9) => 45; Accum(9 + 5 = 14) => 45 + 14 = 59
        try await assertEqualAsync(try await runOutput(source), "59\n")
    }

    func testCircularWhereConstantsRejected() async {
        let source = """
        func test() -> Int = A
        where {
            let A := B + 1
            let B := A + 1
        }
        func main() { println(test()) }
        """
        await assertCompileError(source) { err in
            if case .circularConstant = err { return }
            XCTFail("Expected circularConstant, got \(err)")
        }
    }

    func testForbiddenConstructsInsideWhere() async {
        let cases = [
            // var not allowed
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { var count := 0 }
            """,
            // visibility modifiers directly inside where not allowed
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { public func g() = 1 }
            """,
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { private let c := 1 }
            """,
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { isolated struct S { x: Int } }
            """,
            // module declaration inside where not allowed
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { module M { public func g() -> Int = 1 } }
            """,
            // executable statement directly inside where not allowed
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { println("hi") }
            """,
            """
            func main() { println(f()) }
            func f() -> Int = 1 where { if true { return 1 } }
            """,
        ]
        for bad in cases {
            await assertCompileError(bad)
        }
    }

    func testOpenInsideWhereDoesNotLeak() async throws {
        let okSource = """
        module HelperMod {
            public func magic() -> Int = 77
        }

        func run() -> Int = getMagic()
        where {
            open HelperMod
            func getMagic() = magic()
        }

        func main() {
            println(run())
        }
        """
        try await assertEqualAsync(try await runOutput(okSource), "77\n")

        let leakSource = """
        module HelperMod {
            public func magic() -> Int = 77
        }

        func run() -> Int {
            // `magic` was only opened inside `where`, so it must NOT be visible in `run`'s body
            return magic()
        }
        where {
            open HelperMod
            let dummy := 1
        }

        func main() {
            println(run())
        }
        """
        await assertCompileError(leakSource)
    }

    // MARK: - 3. Type Inference Rules

    func testTypeInferenceSuccessCases() async throws {
        let source = """
        struct Box {
            val: Int32
        }

        func demo(v: Int32, flag: Bool) -> Int {
            let b := makeBox(v)
            let scaled := scaleFloat(2.5)
            doLog(v)
            let fib := fact(5)
            let mutual := isEven(6)
            let boxedPtr: single ptr Box := Box(val: Int32(9))
            let moved := consumeBox(takes boxedPtr)
            return Int(b.val) + Int(scaled) + fib + (mutual ? 1 : 0) + Int(moved) + pick(flag, 10, 20) + useTwice(4)
        }
        where {
            // Single & mixed params, body constraint from struct field + literal specialization to Int32
            func makeBox(x) = Box(val: x)

            // Float literal defaulting to Float64
            func scaleFloat(f) = f * 2.0

            // Block body with no `return expr` -> infers Void
            func doLog(x: Int32) {
                if x < Int32(0) {
                    return
                }
            }

            // Explicit `takes` inferred from call site
            func consumeBox(takes b) = b.val

            // Self-recursion with base case + int literal defaulting to Int
            func fact(n) {
                if n <= 1 { return 1 }
                return n * fact(n - 1)
            }

            // Mutual recursion
            func isEven(n) -> Bool {
                if n == 0 { return true }
                return isOdd(n - 1)
            }
            func isOdd(n) {
                if n == 0 { return false }
                return isEven(n - 1)
            }

            // Binary operator and conditional expression inference
            func pick(cond: Bool, a, b) {
                if cond { return a }
                return b
            }

            // Chained inference across helpers
            func inc(x) = x + 1
            func useTwice(x) = inc(inc(x))
        }

        func higherOrder(fn: (Int) -> Int, x: Int) -> Int = fn(x)

        func passAsValue() -> Int = higherOrder(triple, 7)
        where
            func triple(x) = x * 3

        func main() {
            println(demo(Int32(3), true))
            println(passAsValue())
        }
        """
        // Wait: LILA doesn't have ternary `?:`; let's use simple helper or remove `?:` below!
        let validSource = source.replacingOccurrences(of: "(mutual ? 1 : 0)", with: "boolToInt(mutual)")
            .replacingOccurrences(
                of: "return Int(b.val) + Int(scaled) + fib + boolToInt(mutual) + Int(moved) + pick(flag, 10, 20) + useTwice(4)",
                with: "return Int(b.val) + Int(scaled) + fib + boolToInt(mutual) + Int(moved) + pick(flag, 10, 20) + useTwice(4)"
            )
            .replacingOccurrences(
                of: "func useTwice(x) = inc(inc(x))",
                with: """
                func useTwice(x) = inc(inc(x))
                func boolToInt(b) { if b { return 1 }; return 0 }
                """
            )
        // 3 + 5 + 120 + 1 + 9 + 10 + 6 = 154
        try await assertEqualAsync(try await runOutput(validSource), "154\n21\n")
    }

    func testTypeInferenceFailureCases() async {
        // 1. Uncalled unannotated helper -> cannotInferWhereParamType
        await assertCompileError("""
        func f() -> Int = 1
        where { func unused(x) = x }
        func main() { println(f()) }
        """)

        // 2. Conflicting call sites (Int vs String)
        await assertCompileError("""
        func f() -> Int {
            let _ := id("hi")
            return id(1)
        }
        where { func id(x) = x }
        func main() { println(f()) }
        """)

        // 3. Conflicting integer widths (Int32 vs Int64)
        await assertCompileError("""
        func f() -> Int {
            let _ := id(Int32(1))
            return id(2)
        }
        where { func id(x) = x }
        func main() { println(f()) }
        """)

        // 4. Ungrounded recursion cycle (caller does NOT constrain return type)
        await assertCompileError("""
        func test() {
            let _ := a(1)
        }
        where {
            func a(x) = b(x)
            func b(x) = a(x)
        }
        func main() { test() }
        """)

        // 5. Mixed bare `return` and `return expr`
        await assertCompileError("""
        func f(b: Bool) -> Int {
            let _ := helper(b)
            return 0
        }
        where {
            func helper(b) {
                if b { return }
                return 42
            }
        }
        func main() { println(f(true)) }
        """)

        // 6. Generic where function cannot omit param or return types
        let genericOmitted = """
        func f() -> Int = id<Int>(1)
        where { func id<T>(x) = x }
        func main() { println(f()) }
        """
        XCTAssertThrowsError(try parseLila(source: genericOmitted))
    }

    // MARK: - 4. Privacy, Signature Isolation, Capture Rules, Collisions & Shadowing

    func testPrivacyAndSignatureIsolation() async {
        // External function cannot call a `where` helper
        await assertCompileError("""
        func foo() -> Int = bar()
        where func bar() = 10

        func main() {
            println(bar())
        }
        """)

        // Enclosing signature cannot reference private `where` type
        await assertCompileError("""
        func make() -> Secret = Secret(x: 1)
        where struct Secret { x: Int }

        func main() {
            let _ := make()
        }
        """)
    }

    func testNoCaptureOfEnclosingParametersOrLocals() async {
        // Capturing enclosing parameter
        await assertCompileError("""
        func f(param: Int) -> Int = helper()
        where func helper() = param + 1
        func main() { println(f(5)) }
        """)

        // Capturing outer local variable
        await assertCompileError("""
        func main() {
            let local := 10
            func inner() -> Int = helper()
            where func helper() = local + 1
            println(inner())
        }
        """)
    }

    func testNameCollisionErrors() async {
        // Built-in type redefinition
        await assertCompileError("""
        func f() -> Int = 1 where { struct Int { x: Int } }
        func main() { println(f()) }
        """)

        // Duplicate name inside same where
        await assertCompileError("""
        func f() -> Int = 1 where {
            func h() = 1
            func h() = 2
        }
        func main() { println(f()) }
        """)

        // Collision with enclosing function name
        await assertCompileError("""
        func f() -> Int = 1 where { func f() = 2 }
        func main() { println(f()) }
        """)

        // Collision with enclosing parameter name
        await assertCompileError("""
        func f(x: Int) -> Int = x where { func x() = 2 }
        func main() { println(f(1)) }
        """)

        // Collision with visible module name
        await assertCompileError("""
        module MyMod { public func v() -> Int = 1 }
        func f() -> Int = 1 where { func MyMod() = 2 }
        func main() { println(f()) }
        """)
    }

    func testShadowingEmitsWarningAndResolvesToWhereDeclaration() async throws {
        // Shadowing outer module-level declaration
        let outerModuleShadow = """
        func val() -> Int = 100

        func useShadow() -> Int = val()
        where
            func val() = 42

        func main() {
            println(useShadow())
            println(val())
        }
        """
        let (out1, warn1) = try await runWithWarnings(outerModuleShadow)
        XCTAssertEqual(out1, "42\n100\n")
        XCTAssertEqual(warn1.count, 1)
        XCTAssertTrue(warn1[0].description.contains("shadows"), "Expected shadowing warning, got \(warn1[0])")

        // Shadowing outer `open`ed module declaration AND outer local binding
        let openAndLocalShadow = """
        module M { public func target() -> Int = 10 }
        open M

        func main() {
            let localVal := 9
            func inner() -> Int = target() + localVal()
            where {
                func target() = 20
                func localVal() = 5
            }
            println(inner())
            println(target())
            println(localVal)
        }
        """
        let (out2, warn2) = try await runWithWarnings(openAndLocalShadow)
        XCTAssertEqual(out2, "25\n10\n9\n")
        XCTAssertEqual(warn2.count, 2)
    }

    // MARK: - 5. First-Class Escaping & Threads

    func testFirstClassEscapingAndConcurrency() async throws {
        let source = """
        func makeAdder() -> @pure (Int) -> Int {
            return addTen
        }
        where
            @pure func addTen(x) = x + 10

        @pure func worker(n: Int) -> Int = double(n)
        where
            @pure func double(v) = v * 2

        func main() {
            let fn := makeAdder()
            println(fn(5))

            let handle := std.threads.launch(invocation worker(21))
            println(std.threads.join(takes handle))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "15\n42\n")
    }

    // MARK: - 6. Generics, Objects & Nested `where`

    func testGenericsAndComptimeParametersInWhere() async throws {
        let source = """
        func scaleTwice<T: Number>(x: T, f: T) -> T {
            return step(step(x, f), f)
        }
        where
            func step(a: T, b: T) -> T = a * b

        func addConst<comptime N: Int>(x: Int) -> Int {
            return addN(x)
        }
        where
            func addN(v) = v + N

        object Box<T> {
            private var value: T
            public func init(v: T) { self.value := v }
            public func mapDoubled(factor: T) -> T = combine(self.value, factor)
            where
                func combine(a: T, b: T) -> T = a
        }

        func main() {
            println(scaleTwice(2, 3))
            println(scaleTwice(1.5, 2.0))
            println(addConst<100>(23))
            let b := Box<String>(v: "ok")
            println(b.mapDoubled("ignored"))
        }
        """
        try await assertEqualAsync(try await runOutput(source), "18\n6.0\n123\nok\n")
    }

    func testObjectCallablesWhereAndPrivacyRules() async throws {
        let validSource = """
        object Counter {
            private var count: Int := 0

            public func init(initial: Int) {
                self.count := normalize(initial)
            }
            where
                func normalize(x) {
                    if x < 0 { return 0 }
                    return x
                }

            public mutating func addTwice(delta: Int) {
                let inc := twice(delta)
                self.count := self.count + inc
            }
            where
                func twice(x) = x + x

            public func readBoth(other: Self) -> Int = sumPrivate(other)
            where
                func sumPrivate(o: Self) -> Int = o.count

            public operator +(a: Self, b: Self) -> Self {
                return Counter(initial: combine(a.count, b.count))
            }
            where
                func combine(x, y) = x + y
        }

        @sideEffects(IO.Console) object Resource {
            private var id: Int
            public func init(id: Int) { self.id := id }
            @sideEffects(IO.Console) deinit {
                logCleanup(self.id)
            }
            where
                @sideEffects(IO.Console) func logCleanup(v: Int) {
                    print("deinit ")
                    println(v)
                }
        }

        @sideEffects(IO.Console) func runScoped() {
            let _ := Resource(id: 99)
        }

        func main() {
            var c1 := Counter(initial: -5)
            c1.addTwice(3)
            let c2 := Counter(initial: 4)
            let c3 := c1 + c2
            println(c1.readBoth(c3))
            runScoped()
        }
        """
        try await assertEqualAsync(try await runOutput(validSource), "10\ndeinit 99\n")

        // Error: referencing `self` or isolated field inside `where` of object method
        await assertCompileError("""
        object Bad {
            isolated var x: Int := 1
            public func get() -> Int = readX()
            where func readX() = self.x
        }
        func main() { let b := Bad(); println(b.get()) }
        """)
    }

    func testNestedWhereScopingAndPrivacy() async throws {
        let validSource = """
        func outer(x: Int) -> Int {
            return mid(x)
        }
        where {
            func mid(y) = leaf(y) + 1
            where
                func leaf(z) = z * 10
        }

        func main() {
            println(outer(3))
        }
        """
        try await assertEqualAsync(try await runOutput(validSource), "31\n")

        // Inner `where` helper is NOT visible in outer enclosing function's body
        await assertCompileError("""
        func outer(x: Int) -> Int {
            return leaf(x)
        }
        where {
            func mid(y) = leaf(y)
            where
                func leaf(z) = z * 10
        }
        func main() { println(outer(3)) }
        """)
    }

    // MARK: - 7. Side Effects, Purity, Comptime, Reflection & REPL

    func testSideEffectsAndPurityInheritance() async throws {
        let validSource = """
        @sideEffects(IO.Console) func logIt(msg: String) {
            emit(msg)
        }
        where {
            // Unannotated inherits @sideEffects(IO.Console)
            func emit(s) { println(s) }
            // Restricting to @pure is allowed
            @pure func tag(x) = x + 1
        }

        @pure func pureCalc(x: Int) -> Int = doublePure(x)
        where {
            // Unannotated inside @pure inherits @pure
            func doublePure(v) = v * 2
        }

        func main() {
            // Unannotated helper inside main inherits all effects
            greet()
            logIt("hello")
            println(pureCalc(7))
        }
        where
            func greet() { println("start") }
        """
        try await assertEqualAsync(try await runOutput(validSource), "start\nhello\n14\n")

        // Exceeding enclosing bound fails
        await assertCompileError("""
        @pure func badPure(x: Int) -> Int = noisy(x)
        where {
            @sideEffects(IO.Console) func noisy(v: Int) -> Int {
                println(v)
                return v
            }
        }
        func main() { println(badPure(1)) }
        """) { err in
            if case .whereExceedsEnclosingEffects = err { return }
            XCTFail("Expected whereExceedsEnclosingEffects, got \(err)")
        }

        // Unannotated helper calling println inside @pure function fails pure check
        await assertCompileError("""
        @pure func badInherited(x: Int) -> Int = noisy(x)
        where {
            func noisy(v: Int) -> Int {
                println(v)
                return v
            }
        }
        func main() { println(badInherited(1)) }
        """)
    }

    func testComptimeReflectAndREPL() async throws {
        let source = """
        comptime func ctSquare(x: Int) -> Int = sq(x)
        where
            comptime func sq(v) = v * v

        func inspectWhereType() -> String {
            let s := Meta(v: 1)
            let name := comptime reflect.name(Meta)
            return name
        }
        where {
            struct Meta { v: Int }
        }

        func main() {
            let a := comptime ctSquare(6)
            println(a)
            println(inspectWhereType())
        }
        """
        try await assertEqualAsync(try await runOutput(source), "36\ninspectWhereType.where.Meta\n")

        // REPL interaction across turns
        let env = LilaEnvironment()
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: """
            func quad(x: Int) -> Int = dbl(dbl(x))
            where
                func dbl(v) = v * 2
            """,
            environment: env
        )
        let (replOut, replVal) = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "println(quad(5))\nquad(5)",
            environment: env
        )
        XCTAssertEqual(replOut, "20\n20\n")
        XCTAssertEqual(replVal, .int64(20))
    }
}
