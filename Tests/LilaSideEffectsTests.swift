import XCTest
@testable import LilaCompiler

final class LilaSideEffectsTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    // MARK: - Default Effects, Hierarchy & Transitivity

    func testDefaultEffectsAndMainUnrestricted() async throws {
        // Ordinary unannotated helper cannot perform IO.Console, while unannotated main can.
        let mainOk = """
        @sideEffects(none)
        func add(a: Int, b: Int) -> Int {
            return a + b
        }
        func mul(a: Int, b: Int) -> Int {
            return a * b
        }
        func main() {
            println(add(2, mul(3, 4)))
        }
        """
        try await assertEqualAsync(try await run(mainOk), "14\n")

        let helperPrints = """
        func badHelper() {
            println("oops")
        }
        func main() {
            badHelper()
        }
        """
        await assertCompileError(helperPrints) { err in
            guard case .sideEffectNotPermitted = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testEffectHierarchyAndCombinedCategories() async throws {
        // IO subsumes IO.Console, IO.FileSystem, IO.Network
        let ioSubsumes = """
        @sideEffects(IO.Console)
        func logConsole(msg: String) {
            println(msg)
        }
        @sideEffects(IO.FileSystem)
        func touchFile() -> Int { return 1 }
        @sideEffects(IO.Network)
        func pingNet() -> Int { return 2 }

        @sideEffects(IO)
        func doAllIO() -> Int {
            logConsole("io-ok")
            return touchFile() + pingNet()
        }

        @sideEffects(Environment, Time, Random, State)
        func miscEffects() -> Int { return 42 }

        @sideEffects(IO, Environment, Time, Random, State)
        func orchestrate() -> Int {
            return doAllIO() + miscEffects()
        }

        func main() {
            println(orchestrate())
        }
        """
        try await assertEqualAsync(try await run(ioSubsumes), "io-ok\n45\n")

        // IO.Console does NOT permit IO.FileSystem
        let siblingRejected = """
        @sideEffects(IO.FileSystem)
        func readFileStub() -> Int { return 1 }

        @sideEffects(IO.Console)
        func consoleOnly() -> Int {
            return readFileStub()
        }

        func main() {
            println(consoleOnly())
        }
        """
        await assertCompileError(siblingRejected) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.FileSystem")
            XCTAssertEqual(allowed, "IO.Console")
        }

        // Calling a Time helper from IO helper fails
        let crossCategoryRejected = """
        @sideEffects(Time)
        func nowStub() -> Int { return 10 }
        @sideEffects(IO)
        func badCaller() -> Int { return nowStub() }
        func main() {}
        """
        await assertCompileError(crossCategoryRejected) { err in
            guard case .sideEffectNotPermitted = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testMutableGlobalsRequireStateWhileImmutableGlobalsAreFree() async throws {
        let validGlobals = """
        let constantVal: Int := 10
        var counter: Int := 0

        @pure
        func readConst() -> Int {
            return constantVal * 2
        }

        @sideEffects(State)
        func bump() -> Int {
            counter := counter + 1
            return counter
        }

        func main() {
            println(readConst())
            println(bump())
            println(bump())
        }
        """
        try await assertEqualAsync(try await run(validGlobals), "20\n1\n2\n")

        let readMutableWithoutState = """
        var counter: Int := 0
        func sneakyRead() -> Int {
            return counter
        }
        func main() {}
        """
        await assertCompileError(readMutableWithoutState) { err in
            guard case .sideEffectNotPermitted = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        let writeMutableWithoutState = """
        var counter: Int := 0
        func sneakyWrite() {
            counter := 5
        }
        func main() {}
        """
        await assertCompileError(writeMutableWithoutState) { err in
            guard case .sideEffectNotPermitted = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testREPLUnrestrictedDefaultAndExplicitErrors() async throws {
        let env = LilaEnvironment()
        let (out1, _) = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "println(\"repl-ok\")",
            environment: env
        )
        XCTAssertEqual(out1, "repl-ok\n")

        let (_, _) = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "@sideEffects(IO.Console) func sayHi() { println(\"hi\") }",
            environment: env
        )
        let (out2, _) = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "sayHi()",
            environment: env
        )
        XCTAssertEqual(out2, "hi\n")
    }

    // MARK: - Purity (@pure)

    func testPureRulesAndViolations() async throws {
        // Valid @pure: reads immutable global, mutates local var, calls another @pure function, uses @pure init
        let validPure = """
        let baseFactor: Int := 3

        @pure
        object Box {
            public let x: Int
            @pure
            public func init(v: Int) {
                self.x := v * baseFactor
            }
            @pure
            public func get() -> Int { return self.x }
        }

        @pure
        func step(n: Int) -> Int {
            var acc := 0
            for i in 1..n {
                acc := acc + i
            }
            return acc
        }

        @pure
        func total(n: Int) -> Int {
            let b := Box(n)
            return step(n) + b.get()
        }

        func main() {
            println(total(4))
        }
        """
        try await assertEqualAsync(try await run(validPure), "22\n")

        // @pure cannot call unannotated (non-@pure) function even with @sideEffects(none)
        await assertCompileError("""
        func ordinary() -> Int { return 1 }
        @pure
        func p() -> Int { return ordinary() }
        func main() {}
        """) { err in
            guard case .pureViolation = err else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @pure cannot read or mutate mutable global
        await assertCompileError("""
        var g: Int := 1
        @pure
        func p() -> Int { return g }
        func main() {}
        """) { err in
            guard case .pureViolation = err else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @pure cannot mutate parameter
        await assertCompileError("""
        @pure
        func p(x: Int) -> Int {
            x := x + 1
            return x
        }
        func main() {}
        """) { err in
            guard case .pureViolation = err else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @pure cannot mutate struct parameter fields
        await assertCompileError("""
        struct Pt { x: Int }
        @pure
        func p(pt: Pt) -> Int {
            pt.x := 2
            return pt.x
        }
        func main() {}
        """) { err in
            guard case .pureViolation = err else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // mutating method cannot be @pure
        await assertCompileError("""
        object Counter {
            public var count: Int := 0
            @pure
            public mutating func inc() {
                self.count := self.count + 1
            }
        }
        func main() {}
        """) { err in
            guard case .pureViolation = err else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @pure + @sideEffects(IO.Console) is invalid at parse or compile time
        await assertThrowsAsync(try await run("""
        @pure @sideEffects(IO.Console)
        func bad() {}
        func main() {}
        """))
    }

    // MARK: - Objects & Operators

    func testObjectBoundsInheritanceNarrowingAndOperators() async throws {
        let validObj = """
        var logCount: Int := 0

        @sideEffects(IO.Console, State)
        object Service {
            public let id: Int
            public func init(id: Int) {
                self.id := id
                logCount := logCount + 1
            }
            // Inherits Service's (IO.Console, State)
            public func work() -> Int {
                println("work")
                logCount := logCount + 1
                return logCount
            }
            // Narrows to IO.Console only
            @sideEffects(IO.Console)
            public func greet() {
                println("hello")
            }
            @pure
            public func getId() -> Int {
                return self.id
            }
            @sideEffects(IO.Console)
            public operator +(a: Self, b: Self) -> Self {
                println("adding")
                return Service(a.id + b.id)
            }
        }

        typespec Dumpable = object {
            @sideEffects(IO.Console)
            func dump()
        }

        @sideEffects(IO.Console)
        object IntPrinter implements Dumpable {
            public let value: Int
            @sideEffects(IO.Console)
            public func dump() {
                println(self.value)
            }
        }

        @sideEffects(IO.Console)
        func callerIOOnly() -> Int {
            let x := IntPrinter(value: 10)
            x.dump()
            return x.value
        }

        func main() {
            let s1 := Service(1)
            let s2 := Service(2)
            let s3 := s1 + s2
            s1.greet()
            println(s3.getId())
            println(s3.work())
            println(callerIOOnly())
        }
        """
        // wait: note in Service operator +, Service(a.id + b.id) calls Service.init which needs State!
        // That SHOULD fail because operator + narrowed to IO.Console only!
        await assertCompileError(validObj) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertTrue(req.contains("State"))
            XCTAssertEqual(allowed, "IO.Console")
        }

        // Now fix operator + to omit init with State, e.g. pure init or IO.Console+State operator
        let validFixed = """
        var logCount: Int := 0

        @sideEffects(IO.Console, State)
        object Service {
            public let id: Int
            @pure
            public func init(id: Int) {
                self.id := id
            }
            public func work() -> Int {
                println("work")
                logCount := logCount + 1
                return logCount
            }
            @sideEffects(IO.Console)
            public func greet() {
                println("hello")
            }
            @pure
            public func getId() -> Int {
                return self.id
            }
            @sideEffects(IO.Console)
            public operator +(a: Self, b: Self) -> Self {
                println("adding")
                return Service(a.id + b.id)
            }
        }

        @sideEffects(IO.Console)
        func doConsole() {
            let s := Service(3)
            s.greet()
            let s2 := Service(4)
            let s3 := s + s2
            println(s3.getId())
        }

        func main() {
            doConsole()
            let s := Service(9)
            println(s.work())
        }
        """
        try await assertEqualAsync(try await run(validFixed), "hello\nadding\n7\nwork\n1\n")

        // Method exceeding object bound is rejected
        await assertCompileError("""
        @sideEffects(IO.Console)
        object ConsoleOnly {
            @sideEffects(IO.FileSystem)
            public func save() {}
        }
        func main() {}
        """) { err in
            guard case .methodExceedsObjectEffects = err else {
                XCTFail("expected methodExceedsObjectEffects, got \(err)")
                return
            }
        }
    }

    // MARK: - First-Class Function Types & Typespecs

    func testAnnotatedFunctionTypesAndSubtyping() async throws {
        let source = """
        @pure
        func dbl(x: Int) -> Int { return x * 2 }

        @sideEffects(IO.Console)
        func logVal(x: Int) { println(x) }

        func applyPure(f: @pure (Int) -> Int, x: Int) -> Int {
            return f(x)
        }

        @sideEffects(IO)
        func runLogger(f: @sideEffects(IO) (Int) -> Void, x: Int) {
            f(x)
        }

        @pure
        func useFn(f: @pure (Int) -> Int, x: Int) -> Int {
            return f(x)
        }

        func main() {
            // Pure function satisfies @pure parameter, unannotated (none) parameter, and @sideEffects(IO) parameter
            let p: @pure (Int) -> Int := dbl
            let n: (Int) -> Int := dbl
            println(applyPure(dbl, 5))
            println(useFn(p, 6))
            println(n(7))
            // @sideEffects(IO.Console) function satisfies @sideEffects(IO) parameter
            let ioFn: @sideEffects(IO) (Int) -> Void := logVal
            runLogger(ioFn, 99)
        }
        """
        try await assertEqualAsync(try await run(source), "10\n12\n14\n99\n")

        // Passing unannotated non-pure function to @pure parameter fails
        await assertCompileError("""
        func ordinary(x: Int) -> Int { return x + 1 }
        func needPure(f: @pure (Int) -> Int) -> Int { return f(1) }
        func main() { needPure(ordinary) }
        """) { err in
            guard case .typeMismatch = err else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Assigning @sideEffects(IO.Console) fn to @sideEffects(none) variable fails
        await assertCompileError("""
        @sideEffects(IO.Console)
        func noisy(x: Int) -> Int {
            println(x)
            return x
        }
        func main() {
            let f: (Int) -> Int := noisy
        }
        """) { err in
            guard case .typeMismatch = err else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Calling @sideEffects(IO.Console) function variable inside @sideEffects(none) function fails
        await assertCompileError("""
        func invoke(f: @sideEffects(IO.Console) (Int) -> Void, x: Int) {
            f(x)
        }
        func main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testTypespecEffectAndPurityConformance() async throws {
        let validConformance = """
        typespec PureDigest = object {
            @pure
            func digest() -> Int
        }
        typespec Printable = object {
            @sideEffects(IO.Console)
            func display()
        }

        object Key implements PureDigest, Printable {
            public let code: Int
            @pure
            public func digest() -> Int { return self.code }
            @pure
            public func display() {}
        }

        @pure
        func getDigest<T: PureDigest>(x: T) -> Int {
            return x.digest()
        }

        func main() {
            let k := Key(code: 123)
            println(getDigest(k))
        }
        """
        try await assertEqualAsync(try await run(validConformance), "123\n")

        // Non-pure method cannot satisfy @pure typespec requirement
        await assertCompileError("""
        typespec PureDigest = object {
            @pure
            func digest() -> Int
        }
        object BadKey implements PureDigest {
            public let code: Int
            public func digest() -> Int { return self.code }
        }
        func main() {}
        """) { err in
            guard case .conformanceViolation = err else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }

        // Method with IO.Console cannot satisfy unannotated (@sideEffects(none)) typespec requirement
        await assertCompileError("""
        typespec Describable = object {
            func describe() -> String
        }
        @sideEffects(IO.Console)
        object Noisy implements Describable {
            public func describe() -> String {
                println("side effect")
                return "noisy"
            }
        }
        func main() {}
        """) { err in
            guard case .conformanceViolation = err else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }
    }
}
