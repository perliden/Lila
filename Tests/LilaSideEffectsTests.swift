import XCTest
@testable import LilaCompiler

final class LilaSideEffectsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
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
        // Ordinary unannotated helper defaults to Outside (permits IO.Console, forbids Globals),
        // while unannotated main permits Outside + Globals.
        let mainOk = """
        @effects(Contained)
        fn add(a: Int, b: Int) -> Int {
            return a + b
        }
        fn mulAndLog(a: Int, b: Int) -> Int {
            println("mul")
            return a * b
        }
        fn main() {
            println(add(2, mulAndLog(3, 4)))
        }
        """
        try await assertEqualAsync(try await run(mainOk), "mul\n14\n")

        // Explicit @effects(Contained) forbids IO.Console.
        let helperPrints = """
        @effects(Contained)
        fn badHelper() {
            println("oops")
        }
        fn main() {
            badHelper()
        }
        """
        await assertCompileError(helperPrints) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testEffectHierarchyAndCombinedCategories() async throws {
        // IO subsumes IO.Console, IO.FileSystem, IO.Network
        let ioSubsumes = """
        @effects(IO.Console, Blocking)
        fn logConsole(msg: String) {
            println(msg)
        }
        @effects(IO.FileSystem)
        fn touchFile() -> Int { return 1 }
        @effects(IO.Network)
        fn pingNet() -> Int { return 2 }

        @effects(IO, Blocking)
        fn doAllIO() -> Int {
            logConsole("io-ok")
            return touchFile() + pingNet()
        }

        @effects(Environment, Time, Random, Globals)
        fn miscEffects() -> Int { return 42 }

        @effects(IO, Environment, Time, Random, Blocking, Globals)
        fn orchestrate() -> Int {
            return doAllIO() + miscEffects()
        }

        fn main() {
            println(orchestrate())
        }
        """
        try await assertEqualAsync(try await run(ioSubsumes), "io-ok\n45\n")

        // IO.Console does NOT permit IO.FileSystem
        let siblingRejected = """
        @effects(IO.FileSystem)
        fn readFileStub() -> Int { return 1 }

        @effects(IO.Console)
        fn consoleOnly() -> Int {
            return readFileStub()
        }

        fn main() {
            println(consoleOnly())
        }
        """
        await assertCompileError(siblingRejected) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.FileSystem")
            XCTAssertEqual(allowed, "IO.Console")
        }

        // Calling a Time helper from IO helper fails
        let crossCategoryRejected = """
        @effects(Time)
        fn nowStub() -> Int { return 10 }
        @effects(IO)
        fn badCaller() -> Int { return nowStub() }
        fn main() {}
        """
        await assertCompileError(crossCategoryRejected) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testMutableGlobalsRequireStateWhileImmutableGlobalsAreFree() async throws {
        let validGlobals = """
        let constantVal: Int := 10
        var counter: Int := 0

        @effects(Pure)
        fn readConst() -> Int {
            return constantVal * 2
        }

        @effects(Globals)
        fn bump() -> Int {
            counter := counter + 1
            return counter
        }

        fn main() {
            println(readConst())
            println(bump())
            println(bump())
        }
        """
        try await assertEqualAsync(try await run(validGlobals), "20\n1\n2\n")

        let readMutableWithoutState = """
        var counter: Int := 0
        fn sneakyRead() -> Int {
            return counter
        }
        fn main() {}
        """
        await assertCompileError(readMutableWithoutState) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        let writeMutableWithoutState = """
        var counter: Int := 0
        fn sneakyWrite() {
            counter := 5
        }
        fn main() {}
        """
        await assertCompileError(writeMutableWithoutState) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testREPLUnrestrictedDefaultAndExplicitErrors() async throws {
        let env = LilaREPLSession()
        let (out1, _) = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "println(\"repl-ok\")",
            session: env
        )
        XCTAssertEqual(out1, "repl-ok\n")

        let (_, _) = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "@effects(IO.Console, Blocking) fn sayHi() { println(\"hi\") }",
            session: env
        )
        let (out2, _) = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "sayHi()",
            session: env
        )
        XCTAssertEqual(out2, "hi\n")
    }

    // MARK: - Purity (@effects(Pure))

    func testPureRulesAndViolations() async throws {
        // Valid @effects(Pure): reads immutable global, mutates local var, calls another @effects(Pure) function, uses @effects(Pure) init
        let validPure = """
        let baseFactor: Int := 3

        @effects(Pure)
        object Box {
            public let x: Int
            @effects(Pure)
            public fn init(v: Int) {
                self.x := v * baseFactor
            }
            @effects(Pure)
            public fn get() -> Int { return self.x }
        }

        @effects(Pure)
        fn step(n: Int) -> Int {
            var acc := 0
            for i in 1..n {
                acc := acc + i
            }
            return acc
        }

        @effects(Pure)
        fn total(n: Int) -> Int {
            let b := Box(n)
            return step(n) + b.get()
        }

        fn main() {
            println(total(4))
        }
        """
        try await assertEqualAsync(try await run(validPure), "22\n")

        // @effects(Pure) cannot call unannotated (non-@effects(Pure)) function even with @effects(Contained)
        await assertCompileError("""
        fn ordinary() -> Int { return 1 }
        @effects(Pure)
        fn p() -> Int { return ordinary() }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @effects(Pure) cannot read or mutate mutable global
        await assertCompileError("""
        var g: Int := 1
        @effects(Pure)
        fn p() -> Int { return g }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // Ordinary parameters are immutable by default (even before @effects(Pure) checks)
        await assertCompileError("""
        @effects(Pure)
        fn p(x: Int) -> Int {
            x := x + 1
            return x
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("x"))
        }

        // @effects(Pure) cannot mutate through a mutable pointer parameter
        await assertCompileError("""
        struct Pt { x: Int }
        @effects(Pure)
        fn p(pt: mut Pt) -> Int {
            pt.x := 2
            return pt.x
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // mutating method cannot be @effects(Pure)
        await assertCompileError("""
        object Counter {
            public var count: Int := 0
            @effects(Pure)
            public mutating fn inc() {
                self.count := self.count + 1
            }
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // @effects(Pure) + @effects(IO.Console) is invalid at parse or compile time
        await assertThrowsAsync(try await run("""
        @effects(Pure) @effects(IO.Console)
        fn bad() {}
        fn main() {}
        """))
    }

    // MARK: - Objects & Operators

    func testObjectBoundsInheritanceNarrowingAndOperators() async throws {
        let validObj = """
        var logCount: Int := 0

        @effects(IO.Console, Blocking, Globals)
        object Service {
            public let id: Int
            public fn init(id: Int) {
                self.id := id
                logCount := logCount + 1
            }
            // Inherits Service's (IO.Console, Globals)
            public fn work() -> Int {
                println("work")
                logCount := logCount + 1
                return logCount
            }
            // Narrows to IO.Console, Blocking only
            @effects(IO.Console, Blocking)
            public fn greet() {
                println("hello")
            }
            @effects(Pure)
            public fn getId() -> Int {
                return self.id
            }
            @effects(IO.Console, Blocking)
            public operator +(a: Self, b: Self) -> Self {
                println("adding")
                return Service(a.id + b.id)
            }
        }

        typespec Dumpable = object {
            @effects(IO.Console, Blocking)
            fn dump()
        }

        @effects(IO.Console, Blocking)
        object IntPrinter implements Dumpable {
            public let value: Int
            @effects(IO.Console, Blocking)
            public fn dump() {
                println(self.value)
            }
        }

        @effects(IO.Console, Blocking)
        fn callerIOOnly() -> Int {
            let x := IntPrinter(value: 10)
            x.dump()
            return x.value
        }

        fn main() {
            let s1 := Service(1)
            let s2 := Service(2)
            let s3 := s1 + s2
            s1.greet()
            println(s3.getId())
            println(s3.work())
            println(callerIOOnly())
        }
        """
        // wait: note in Service operator +, Service(a.id + b.id) calls Service.init which needs Globals!
        // That SHOULD fail because operator + narrowed to IO.Console only!
        await assertCompileError(validObj) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertTrue(req.contains("Globals"))
            XCTAssertEqual(allowed, "IO.Console, Blocking")
        }

        // Now fix operator + to omit init with Globals, e.g. pure init or IO.Console+Globals operator
        let validFixed = """
        var logCount: Int := 0

        @effects(IO.Console, Blocking, Globals)
        object Service {
            public let id: Int
            @effects(Pure)
            public fn init(id: Int) {
                self.id := id
            }
            public fn work() -> Int {
                println("work")
                logCount := logCount + 1
                return logCount
            }
            @effects(IO.Console, Blocking)
            public fn greet() {
                println("hello")
            }
            @effects(Pure)
            public fn getId() -> Int {
                return self.id
            }
            @effects(IO.Console, Blocking)
            public operator +(a: Self, b: Self) -> Self {
                println("adding")
                return Service(a.id + b.id)
            }
        }

        @effects(IO.Console, Blocking)
        fn doConsole() {
            let s := Service(3)
            s.greet()
            let s2 := Service(4)
            let s3 := s + s2
            println(s3.getId())
        }

        fn main() {
            doConsole()
            let s := Service(9)
            println(s.work())
        }
        """
        try await assertEqualAsync(try await run(validFixed), "hello\nadding\n7\nwork\n1\n")

        // Method exceeding object bound is rejected
        await assertCompileError("""
        @effects(IO.Console)
        object ConsoleOnly {
            @effects(IO.FileSystem)
            public fn save() {}
        }
        fn main() {}
        """) { err in
            guard case .methodExceedsObjectEffects = err.kind else {
                XCTFail("expected methodExceedsObjectEffects, got \(err)")
                return
            }
        }
    }

    // MARK: - First-Class Function Types & Typespecs

    func testAnnotatedFunctionTypesAndSubtyping() async throws {
        let source = """
        @effects(Pure)
        fn dbl(x: Int) -> Int { return x * 2 }

        @effects(IO.Console, Blocking)
        fn logVal(x: Int) { println(x) }

        fn applyPure(f: @effects(Pure) (Int) -> Int, x: Int) -> Int {
            return f(x)
        }

        @effects(IO, Blocking)
        fn runLogger(f: @effects(IO, Blocking) (Int) -> Void, x: Int) {
            f(x)
        }

        @effects(Pure)
        fn useFn(f: @effects(Pure) (Int) -> Int, x: Int) -> Int {
            return f(x)
        }

        fn main() {
            // Pure function satisfies @effects(Pure) parameter, unannotated (none) parameter, and @effects(IO) parameter
            let p: @effects(Pure) (Int) -> Int := dbl
            let n: (Int) -> Int := dbl
            println(applyPure(dbl, 5))
            println(useFn(p, 6))
            println(n(7))
            // @effects(IO.Console, Blocking) function satisfies @effects(IO, Blocking) parameter
            let ioFn: @effects(IO, Blocking) (Int) -> Void := logVal
            runLogger(ioFn, 99)
        }
        """
        try await assertEqualAsync(try await run(source), "10\n12\n14\n99\n")

        // Passing unannotated non-pure function to @effects(Pure) parameter fails
        await assertCompileError("""
        fn ordinary(x: Int) -> Int { return x + 1 }
        fn needPure(f: @effects(Pure) (Int) -> Int) -> Int { return f(1) }
        fn main() { needPure(ordinary) }
        """) { err in
            guard case .typeMismatch = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Assigning @effects(Globals) fn to unannotated (Outside) variable fails
        await assertCompileError("""
        var g: Int := 0
        @effects(Globals)
        fn stateful(x: Int) -> Int {
            g := g + x
            return g
        }
        fn main() {
            let f: (Int) -> Int := stateful
        }
        """) { err in
            guard case .typeMismatch = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Assigning @effects(IO.Console) fn to @effects(Contained) variable fails
        await assertCompileError("""
        @effects(IO.Console, Blocking)
        fn noisy(x: Int) -> Int {
            println(x)
            return x
        }
        fn main() {
            let f: @effects(Contained) (Int) -> Int := noisy
        }
        """) { err in
            guard case .typeMismatch = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
        }

        // Unannotated function type (Outside) accepts @effects(IO.Console) fn and can be invoked from unannotated fn
        let outsideFnTypeOk = """
        @effects(IO.Console, Blocking)
        fn say(x: Int) { println(x) }
        fn invoke(f: (Int) -> Void, x: Int) {
            f(x)
        }
        fn main() {
            let f: (Int) -> Void := say
            invoke(f, 7)
        }
        """
        try await assertEqualAsync(try await run(outsideFnTypeOk), "7\n")

        // Calling @effects(IO.Console) function variable inside @effects(Contained) function fails
        await assertCompileError("""
        @effects(Contained)
        fn invoke(f: @effects(IO.Console, Blocking) (Int) -> Void, x: Int) {
            f(x)
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }
    }

    func testTypespecEffectAndPurityConformance() async throws {
        let validConformance = """
        typespec PureDigest = object {
            @effects(Pure)
            fn digest() -> Int
        }
        typespec Printable = object {
            @effects(IO.Console, Blocking)
            fn display()
        }

        object Key implements PureDigest, Printable {
            public let code: Int
            @effects(Pure)
            public fn digest() -> Int { return self.code }
            @effects(Pure)
            public fn display() {}
        }

        @effects(Pure)
        fn getDigest<T: PureDigest>(x: T) -> Int {
            return x.digest()
        }

        fn main() {
            let k := Key(code: 123)
            println(getDigest(k))
        }
        """
        try await assertEqualAsync(try await run(validConformance), "123\n")

        // Non-pure method cannot satisfy @effects(Pure) typespec requirement
        await assertCompileError("""
        typespec PureDigest = object {
            @effects(Pure)
            fn digest() -> Int
        }
        object BadKey implements PureDigest {
            public let code: Int
            public fn digest() -> Int { return self.code }
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }

        // Unannotated typespec method is effect-agnostic, so IO.Console implementation conforms
        let outsideSpecOk = """
        typespec Describable = object {
            fn describe() -> String
        }
        @effects(IO.Console, Blocking)
        object Noisy implements Describable {
            public fn describe() -> String {
                println("side effect")
                return "noisy"
            }
        }
        fn main() {
            let n := Noisy()
            println(n.describe())
        }
        """
        try await assertEqualAsync(try await run(outsideSpecOk), "side effect\nnoisy\n")

        // Method with IO.Console cannot satisfy explicit @effects(Contained) typespec requirement
        await assertCompileError("""
        typespec Describable = object {
            @effects(Contained)
            fn describe() -> String
        }
        @effects(IO.Console, Blocking)
        object Noisy implements Describable {
            public fn describe() -> String {
                println("side effect")
                return "noisy"
            }
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }
    }

    func testReorganizationCoreAllowlistReflectionAndMigrationErrors() async throws {
        // 1. Unannotated fn calling println + Time compiles cleanly in easy with 0 warnings
        let unannotatedOutsideSrc = """
        fn greetAndCheckTime() -> Int64 {
            println("hi-outside")
            return std.time.unixTimestampMs()
        }
        fn main() {
            let t := greetAndCheckTime()
            if t >= 0 { println("ok") }
        }
        """
        let (greetOut, greetWarnings) = try await LilaRunner.runAndCaptureOutputWithWarnings(
            source: unannotatedOutsideSrc,
            strictness: .easy
        )
        XCTAssertTrue(greetOut.hasPrefix("hi-outside\nok\n"), "got: \(greetOut)")
        XCTAssertTrue(greetWarnings.isEmpty, "unexpected warnings in easy: \(greetWarnings)")

        // 2. Unannotated fn reading/writing top-level var global fails in ALL strictness levels
        let unannotatedReadGlobal = "var gCounter := 0\nfn f() -> Int = gCounter\nfn main() {}"
        let unannotatedWriteGlobal = "var gCounter := 0\nfn f() { gCounter := 1 }\nfn main() {}"
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unannotatedReadGlobal, strictness: level)) { err in
                guard let compileErr = err as? LilaCompileError,
                      case .sideEffectNotPermitted(_, let req, _) = compileErr.kind else {
                    XCTFail("expected sideEffectNotPermitted for Globals.Read in \(level), got \(err)")
                    return
                }
                XCTAssertEqual(req, "Globals.Read")
            }
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unannotatedWriteGlobal, strictness: level)) { err in
                guard let compileErr = err as? LilaCompileError,
                      case .sideEffectNotPermitted(_, let req, _) = compileErr.kind else {
                    XCTFail("expected sideEffectNotPermitted for Globals.Write in \(level), got \(err)")
                    return
                }
                XCTAssertEqual(req, "Globals.Write")
            }
        }

        // 3. Exact allowlist rejections and acceptances
        await assertCompileError("""
        @effects(Time)
        fn f() { println("nope") }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.Console")
            XCTAssertEqual(allowed, "Time")
        }

        await assertCompileError("""
        @effects(Globals.Read)
        fn g() { println("nope") }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.Console")
            XCTAssertEqual(allowed, "Globals.Read")
        }

        let exactPairOk = """
        var gVal: Int := 41
        @effects(IO.Console, Globals.Read)
        fn f() {
            println(gVal + 1)
        }
        fn main() { f() }
        """
        try await assertEqualAsync(try await run(exactPairOk), "42\n")

        // 4. Migration errors (State -> Globals, Outside.<Child>) and invalid combinations
        for oldState in ["State", "State.Read", "State.Write"] {
            let src = "@effects(\(oldState))\nfn f() {}\nfn main() {}"
            await assertThrowsAsync(try await run(src)) { err in
                guard let parseErr = err as? LilaParseError else {
                    XCTFail("expected LilaParseError for '\(oldState)', got \(err)")
                    return
                }
                XCTAssertEqual(parseErr.line, 1)
                XCTAssertTrue(parseErr.message.contains("Globals"), "got: \(parseErr.message)")
            }
        }

        for badPrefix in ["Outside.IO", "Outside.Time", "Outside.IO.Console"] {
            let src = "@effects(\(badPrefix))\nfn f() {}\nfn main() {}"
            await assertThrowsAsync(try await run(src)) { err in
                guard let parseErr = err as? LilaParseError else {
                    XCTFail("expected LilaParseError for '\(badPrefix)', got \(err)")
                    return
                }
                XCTAssertEqual(parseErr.line, 1)
                XCTAssertTrue(parseErr.message.contains("Outside."), "got: \(parseErr.message)")
            }
        }

        await assertThrowsAsync(try await run("@effects(none, IO)\nfn f() {}\nfn main() {}")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(parseErr.message, "'none' side effect was renamed to 'Contained'; use '@effects(Contained)'")
            XCTAssertEqual(parseErr.line, 1)
            XCTAssertEqual(parseErr.column, 10)
            XCTAssertNotNil(parseErr.span)
        }
        await assertThrowsAsync(try await run("@effects(Pure) @effects(Time)\nfn f() {}\nfn main() {}")) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError, got \(err)")
            }
            XCTAssertEqual(parseErr.message, "duplicate '@effects' annotation")
            XCTAssertEqual(parseErr.line, 1)
            XCTAssertEqual(parseErr.column, 16)
            XCTAssertNotNil(parseErr.span)
        }

        // 5. Canonical formatting in function type mismatch diagnostics
        await assertCompileError("""
        @effects(Globals.Read, Time, IO.Console)
        fn messy() {}
        fn needPure(f: @effects(Pure) () -> Void) {}
        fn main() { needPure(messy) }
        """) { err in
            guard case .typeMismatch(_, let actual) = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
            XCTAssertTrue(actual.contains("@effects(IO.Console, Time, Globals.Read)"), "actual: \(actual)")
        }

        // 6. Full ReflectSideEffect union coverage (Pure, NoneEffect, IO, Outside, Globals, hierarchy)
        let reflectUnionSrc = """
        @effects(Pure) fn pureFn() {}
        @effects(Contained) fn noneFn() {}
        @effects(IO.Console, IO.FileSystem, IO.Network) fn allIOFn() {}
        fn defaultOutsideFn() {}
        @effects(Globals.Read, Globals.Write) object RWGlobalsObj {
            public fn touch() {}
        }

        @effects(Outside)
        fn testOutsideCaller() -> Bool {
            comptime {
                let p := reflect.sideEffects(pureFn)
                if p.count() != 1 or p[0] != ReflectSideEffect.Pure {
                    compileError("expected [Pure]")
                }
                let n := reflect.sideEffects(noneFn)
                if n.count() != 1 or n[0] != ReflectSideEffect.Contained {
                    compileError("expected [Contained]")
                }
                let io := reflect.sideEffects(allIOFn)
                if io.count() != 1 or io[0] != ReflectSideEffect.IO {
                    compileError("expected [IO]")
                }
                let out := reflect.sideEffects(defaultOutsideFn)
                if (out.count() != 3 or
                    out[0] != ReflectSideEffect.Outside or
                    out[1] != ReflectSideEffect.Concurrency or
                    out[2] != ReflectSideEffect.Blocking) {
                    compileError("expected [Outside, Concurrency, Blocking]")
                }
                let rw := reflect.getObjSideEffects(RWGlobalsObj)
                if rw.count() != 1 or rw[0] != ReflectSideEffect.Globals {
                    compileError("expected [Globals]")
                }
                if (not reflect.hasSideEffect(defaultOutsideFn, ReflectSideEffect.IOConsole) or
                   not reflect.hasSideEffect(defaultOutsideFn, ReflectSideEffect.Time) or
                   not reflect.hasSideEffect(noneFn, ReflectSideEffect.Contained) or
                   not reflect.hasSideEffect(pureFn, ReflectSideEffect.Pure) or
                   reflect.hasSideEffect(noneFn, ReflectSideEffect.Pure) or
                   not reflect.hasSideEffect(pureFn, ReflectSideEffect.Contained)) {
                    compileError("hierarchy mismatch in hasSideEffect")
                }
                let c := reflect.callerSideEffects()
                if (c.count() != 1 or c[0] != ReflectSideEffect.Outside or
                   not reflect.callerPermitsSideEffect(ReflectSideEffect.IONetwork) or
                   reflect.callerPermitsSideEffect(ReflectSideEffect.GlobalsRead)) {
                    compileError("callerPermitsSideEffect mismatch")
                }
            }
            return true
        }

        @effects(Outside)
        fn outsideWorker() -> Int {
            return 7
        }

        fn main() {
            println(testOutsideCaller())
            let h := std.threads.launch(invocation outsideWorker())
            println(std.threads.join(take h))
        }
        """
        try await assertEqualAsync(try await run(reflectUnionSrc), "true\n7\n")
    }

    func testEffectAgnosticBuiltInAndUserTypespecs() async throws {
        // 1. Unannotated object implementing Comparable & Hashable works in easy mode
        let unannotatedComparable = """
        object UserId implements Comparable, Hashable {
            public let raw: Int
            public fn compare(other: UserId) -> Int {
                if self.raw < other.raw { return -1 }
                if self.raw > other.raw { return 1 }
                return 0
            }
            public fn hash() -> UInt64 {
                return UInt64(self.raw)
            }
        }
        fn pickSmaller<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }
        fn main() {
            let a := UserId(raw: 10)
            let b := UserId(raw: 2)
            println(pickSmaller(a, b).raw)
        }
        """
        try await assertEqualAsync(try await run(unannotatedComparable), "2\n")

        // 2. Globals implementor conforms to Comparable and Iterator (effect-agnostic)
        let globalsImplementor = """
        var compares: Int := 0
        var nextCalls: Int := 0

        @effects(Globals)
        object CountingId implements Comparable, Equatable, Hashable {
            public let v: Int
            public fn compare(other: CountingId) -> Int {
                compares := compares + 1
                if self.v < other.v { return -1 }
                if self.v > other.v { return 1 }
                return 0
            }
            public operator ==(a: CountingId, b: CountingId) -> Bool {
                compares := compares + 1
                return a.v == b.v
            }
            public operator !=(a: CountingId, b: CountingId) -> Bool {
                compares := compares + 1
                return a.v != b.v
            }
            public fn hash() -> UInt64 {
                compares := compares + 1
                return UInt64(self.v)
            }
        }

        @effects(Globals)
        object GlobalIter implements Iterator<Int> {
            private var cur: Int := 0
            public mutating fn next() -> Optional<Int> {
                nextCalls := nextCalls + 1
                if self.cur >= 2 { return None }
                let out := self.cur
                self.cur := self.cur + 1
                return Some(out)
            }
        }

        @effects(Globals)
        fn sumFirst<I: Iterator<Int>>(it: mut I) -> Int {
            var acc := 0
            match it.next() {
                Some(x) => { acc := acc + x }
                None => {}
            }
            match it.next() {
                Some(x) => { acc := acc + x }
                None => {}
            }
            return acc
        }

        fn main() {
            let a := CountingId(v: 1)
            let b := CountingId(v: 2)
            var it := GlobalIter()
            let s := sumFirst(mut it)
            println(a.compare(b) < 0)
            println(a == b)
            println(a.hash())
            println(s)
            println(compares)
            println(nextCalls)
        }
        """
        try await assertEqualAsync(try await run(globalsImplementor), "true\nfalse\n1\n1\n3\n2\n")

        // 3. @effects(Pure) generic body compiles parametrically & passes with @effects(Pure) built-ins and custom @effects(Pure)
        let pureGenericOk = """
        @effects(Pure) fn minVal<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }
        @effects(Pure) fn sameVal<T: Equatable>(a: T, b: T) -> Bool {
            return a == b
        }
        @effects(Pure) object PureKey implements Comparable {
            public let k: Int
            public fn compare(other: PureKey) -> Int { return self.k - other.k }
        }
        fn main() {
            println(minVal(7, 3))
            println(minVal("b", "a"))
            println(minVal(PureKey(k: 9), PureKey(k: 4)).k)
            println(sameVal(5, 5))
        }
        """
        try await assertEqualAsync(try await run(pureGenericOk), "3\na\n4\ntrue\n")

        // 4. Parametric acceptance + monomorphization-time rejection in @effects(Pure) caller
        await assertCompileError("""
        @effects(Pure) fn minVal<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }
        @effects(IO.Console, Blocking)
        object NoisyKey implements Comparable {
            public let k: Int
            public fn compare(other: NoisyKey) -> Int {
                println("cmp")
                return self.k - other.k
            }
        }
        fn main() {
            let _ := minVal(NoisyKey(k: 1), NoisyKey(k: 2))
        }
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation, got \(err)")
                return
            }
        }

        // 5. Generic Iterator fails at monomorphization in @effects(Contained) caller with IO iterator
        await assertCompileError("""
        @effects(Contained)
        fn takeOne<I: Iterator<Int>>(it: mut I) -> Optional<Int> {
            return it.next()
        }
        @effects(IO.Console, Blocking)
        object NoisyIter implements Iterator<Int> {
            public mutating fn next() -> Optional<Int> {
                println("next")
                return None
            }
        }
        fn main() {
            var it := NoisyIter()
            let _ := takeOne(mut it)
        }
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        // 6. Monomorphization-time rejection in Level 1 pure-read conditions
        for (label, condUse) in [
            ("if", "if a.compare(b) <= 0 { return a }\nreturn b"),
            ("else if", "if false { return a } else if a.compare(b) <= 0 { return a }\nreturn b"),
            ("match guard", "match Some(a.compare(b)) { Some(x) if a.compare(b) <= 0 => { return a }, _ => { return b } }"),
            ("and RHS", "if true and (a.compare(b) <= 0) { return a }\nreturn b"),
        ] {
            let base = """
            var hits: Int := 0
            @effects(Globals)
            object MutKey implements Comparable {
                public let k: Int
                public fn compare(other: MutKey) -> Int {
                    hits := hits + 1
                    return self.k - other.k
                }
            }
            @effects(Globals)
            fn pick<T: Comparable>(a: T, b: T) -> T {
                \(condUse)
            }
            fn main() {
                let _ := pick(MutKey(k: 1), MutKey(k: 2))
            }
            """
            await assertCompileError(base) { err in
                guard case .pureReadConditionViolation = err.kind else {
                    XCTFail("[\(label)] expected pureReadConditionViolation, got \(err)")
                    return
                }
            }
        }

        // 7. Monomorphization-time rejection under global Read / Exclusive borrow locks
        await assertCompileError("""
        var g: Int := 1
        @effects(Globals.Write)
        object WriterKey implements Comparable {
            public let k: Int
            public fn compare(other: WriterKey) -> Int {
                g := 2
                return self.k - other.k
            }
        }
        @effects(Globals)
        fn callUnderReadLock<T: Comparable>(x: view Int, a: T, b: T) -> Int {
            let _ := x
            return a.compare(b)
        }
        fn main() {
            let _ := callUnderReadLock(g, WriterKey(k: 1), WriterKey(k: 2))
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                XCTFail("expected pointerError for Read borrow lock conflict, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("g"), "unexpected message: \(msg)")
        }

        await assertCompileError("""
        var g: Int := 1
        @effects(Globals.Read)
        object ReaderKey implements Comparable {
            public let k: Int
            public fn compare(other: ReaderKey) -> Int {
                return g + self.k - other.k
            }
        }
        @effects(Globals)
        fn callUnderWriteLock<T: Comparable>(x: mut Int, a: T, b: T) -> Int {
            return a.compare(b)
        }
        fn main() {
            let _ := callUnderWriteLock(mut g, ReaderKey(k: 1), ReaderKey(k: 2))
        }
        """) { err in
            guard case .pointerError(let msg) = err.kind else {
                XCTFail("expected pointerError for Exclusive borrow lock conflict, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("g"), "unexpected message: \(msg)")
        }

        // 8. Monomorphization-time rejection in synchronized object & comptime
        await assertCompileError("""
        var g: Int := 0
        @effects(Globals)
        object GlobKey implements Comparable {
            public let k: Int
            public fn compare(other: GlobKey) -> Int {
                g := g + 1
                return self.k - other.k
            }
        }
        synchronized object SyncCmp<T: Comparable> {
            public fn check(a: T, b: T) -> Int {
                return a.compare(b)
            }
        }
        fn main() {
            let s := SyncCmp<GlobKey>()
            let _ := s.check(GlobKey(k: 1), GlobKey(k: 2))
        }
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted in synchronized object, got \(err)")
                return
            }
        }

        let comptimeOk = """
        @effects(Pure) object PureNum implements Comparable {
            public let v: Int
            public fn compare(other: PureNum) -> Int { return self.v - other.v }
        }
        comptime fn ctMin<T: Comparable>(a: T, b: T) -> Int {
            return a.compare(b)
        }
        fn main() {
            let r := comptime ctMin(PureNum(v: 3), PureNum(v: 5))
            println(r)
        }
        """
        try await assertEqualAsync(try await run(comptimeOk), "-2\n")

        await assertCompileError("""
        @effects(IO.Console, Blocking)
        object IoNum implements Comparable {
            public let v: Int
            public fn compare(other: IoNum) -> Int {
                println("io")
                return self.v - other.v
            }
        }
        comptime fn ctMin<T: Comparable>(a: T, b: T) -> Int {
            return a.compare(b)
        }
        fn main() {
            let _ := comptime ctMin(IoNum(v: 3), IoNum(v: 5))
        }
        """) { err in
            guard case .comptimeUnsupportedOperation = err.kind else {
                XCTFail("expected comptimeUnsupportedOperation, got \(err)")
                return
            }
        }
    }

    func testTypespecCompositionEffectIntersection() async throws {
        // Explicit contract overrides effect-agnostic in BOTH orderings (A & B and B & A).
        for bound in ["Agnostic & PureReq", "PureReq & Agnostic"] {
            await assertCompileError("""
            typespec Agnostic = object {
                fn run() -> Int
            }
            typespec PureReq = object {
                @effects(Pure)
                fn run() -> Int
            }
            @effects(IO.Console, Blocking)
            object BadImpl implements Agnostic, PureReq {
                public fn run() -> Int {
                    println("boom")
                    return 1
                }
            }
            fn main() {}
            """) { err in
                guard case .conformanceViolation = err.kind else {
                    XCTFail("[\(bound)] expected conformanceViolation, got \(err)")
                    return
                }
            }

            // Inside a generic body, the explicit @effects(Pure) contract takes precedence parametrically.
            let parametricOk = """
            typespec Agnostic = object {
                fn run() -> Int
            }
            typespec PureReq = object {
                @effects(Pure)
                fn run() -> Int
            }
            @effects(Pure) fn callRun<T: \(bound)>(x: T) -> Int {
                return x.run()
            }
            @effects(Pure) object GoodImpl implements Agnostic, PureReq {
                public fn run() -> Int { return 9 }
            }
            fn main() {
                println(callRun(GoodImpl()))
            }
            """
            try await assertEqualAsync(try await run(parametricOk), "9\n")
        }

        // Two explicit contracts intersect (IO.Console, Time) ∩ (Time, Random) = Time.
        let intersectOk = """
        typespec A = object {
            @effects(IO.Console, Time)
            fn act() -> Int
        }
        typespec B = object {
            @effects(Time, Random)
            fn act() -> Int
        }
        @effects(Time)
        fn callAct<T: A & B>(x: T) -> Int {
            return x.act()
        }
        @effects(Time)
        object TimeOnly implements A, B {
            public fn act() -> Int { return 4 }
        }
        fn main() {
            println(callAct(TimeOnly()))
        }
        """
        try await assertEqualAsync(try await run(intersectOk), "4\n")

        await assertCompileError("""
        typespec A = object {
            @effects(IO.Console, Time)
            fn act() -> Int
        }
        typespec B = object {
            @effects(Time, Random)
            fn act() -> Int
        }
        @effects(IO.Console, Blocking)
        object TooWide implements A, B {
            public fn act() -> Int {
                println("io")
                return 4
            }
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }
    }

    func testForbidSideEffectsAllAllowedPositionsAndDiagnostics() async throws {
        // 1. All 5 allowed positions + canonical formatting
        let allPositions = """
        var g: Int := 40

        typespec Reader = object {
            @banEffects(Globals.Write)
            fn read() -> Int
            @banEffects(Globals)
            operator ==(a: Self, b: Self) -> Bool
        }

        @banEffects(Globals.Write)
        object GoodReader implements Reader {
            public let tag: Int
            @effects(IO.Console, Globals.Read)
            public fn read() -> Int {
                return g + self.tag
            }
            @effects(Contained)
            public operator ==(a: GoodReader, b: GoodReader) -> Bool {
                return a.tag == b.tag
            }
        }

        @banEffects(Globals)
        local object LocalBox {
            public let v: Int
        }

        @banEffects(Globals)
        isolated object IsoBox {
            public let v: Int
        }

        @banEffects(Globals, Blocking, Threads, Sync)
        synchronized object SyncBox {
            isolated var v: Int := 0
            public mutating fn set(x: Int) { self.v := x }
            public fn get() -> Int { return self.v }
        }

        @banEffects(Globals.Write)
        union Choice = One(x: Int) | Two {
            @effects(Globals.Read)
            public fn readGlobal() -> Int { return g }
        }

        @effects(Globals.Read)
        fn checkCb(x: Int) -> Bool { return x < g }

        @effects(Outside, Concurrency, Blocking, Globals.Read)
        fn applyCb(cb: @banEffects(Globals.Write) (Int) -> Bool, x: Int) -> Bool {
            return cb(x)
        }

        fn runInv(take inv: single const ptr @banEffects(Globals) Invocation<Int>) -> Int {
            return execute(take inv)
        }

        @effects(IO.Console, Blocking)
        fn makeNum() -> Int { return 2 }

        @banEffects(Globals.Write)
        fn main() {
            let r := GoodReader(tag: 2)
            println(r.read())
            println(applyCb(checkCb, 10))
            println(runInv(invocation makeNum()))
            let lb := LocalBox(v: 1)
            let ib := IsoBox(v: 2)
            let sb := SyncBox()
            sb.set(3)
            let c := Choice.One(x: 1)
            println(lb.v + ib.v + sb.get() + c.readGlobal())
        }
        """
        try await assertEqualAsync(try await run(allPositions), "42\ntrue\n2\n46\n")

        // 2. Canonical diagnostic formatting for @banEffects(Globals.Write)
        await assertCompileError("""
        @effects(Globals)
        fn writer(x: Int) -> Bool { return x > 0 }
        @effects(Outside, Concurrency, Blocking, Globals.Read)
        fn needReadOnly(cb: @banEffects(Globals.Write) (Int) -> Bool) -> Bool {
            return cb(1)
        }
        fn main() { let _ := needReadOnly(writer) }
        """) { err in
            guard case .typeMismatch(let expected, _) = err.kind else {
                XCTFail("expected typeMismatch, got \(err)")
                return
            }
            XCTAssertTrue(
                expected.contains("@effects(Outside, Concurrency, Blocking, Globals.Read)"),
                "expected canonical @effects(Outside, Concurrency, Blocking, Globals.Read), got: \(expected)"
            )
        }

        // 3. synchronized object rejects @banEffects(Time) (still allows Blocking, Globals)
        await assertCompileError("""
        @banEffects(Time)
        synchronized object BadSync {
            public fn f() -> Int { return 1 }
        }
        fn main() {}
        """) { err in
            guard case .synchronizedObjectError(let msg) = err.kind else {
                XCTFail("expected synchronizedObjectError, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("Globals") && msg.contains("Blocking"), "got: \(msg)")
        }

        // 4. Top-level fn main() ceiling rejects Globals calls
        await assertCompileError("""
        var g: Int := 0
        @effects(Globals)
        fn bump() { g := g + 1 }
        @banEffects(Globals)
        fn main() { bump() }
        """) { err in
            guard case .sideEffectNotPermitted = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        // 5. Typespec requirement @banEffects(Globals.Write) rejects Globals.Write implementor
        await assertCompileError("""
        var g: Int := 0
        typespec NoWrite = object {
            @banEffects(Globals.Write)
            fn f() -> Int
        }
        @effects(Globals.Write)
        object Bad implements NoWrite {
            public fn f() -> Int {
                g := 1
                return 0
            }
        }
        fn main() {}
        """) { err in
            guard case .conformanceViolation = err.kind else {
                XCTFail("expected conformanceViolation, got \(err)")
                return
            }
        }
    }

    // MARK: - Part 1 Reorganization Targeted Tests

    func testRenamedEffectAnnotationMigrationDiagnostics() async throws {
        let cases: [(source: String, message: String)] = [
            ("@sideEffects(Pure)\nfn f() {}\nfn main() {}", "'@sideEffects' was renamed to '@effects'"),
            ("@forbidSideEffects(Globals)\nfn main() {}", "'@forbidSideEffects' was renamed to '@banEffects'"),
        ]
        for item in cases {
            await assertThrowsAsync(try await run(item.source)) { err in
                guard let parseErr = err as? LilaParseError else {
                    return XCTFail("Expected LilaParseError for '\(item.source)', got \(err)")
                }
                XCTAssertEqual(parseErr.message, item.message)
                XCTAssertEqual(parseErr.line, 1)
                XCTAssertEqual(parseErr.column, 1)
                XCTAssertNotNil(parseErr.span)
            }
        }
    }

    func testEffectSetCanonicalFormattingAndHardRemovalParseErrors() async throws {
        // 1. 15-bit LilaEffectSet canonical order & umbrella collapsing
        XCTAssertEqual(LilaEffectSet.pure.description, "Pure")
        XCTAssertEqual(LilaEffectSet.contained.description, "Contained")
        XCTAssertEqual(LilaEffectSet(effects: [.ioConsole, .ioFileSystem, .ioNetwork]).description, "IO")
        XCTAssertEqual(LilaEffectSet(effects: [.io, .environment, .time, .random]).description, "Outside")
        XCTAssertEqual(LilaEffectSet(effects: [.channelsSend, .channelsRecv]).description, "Channels")
        XCTAssertEqual(LilaEffectSet(effects: [.syncRead, .syncWrite]).description, "Sync")
        XCTAssertEqual(LilaEffectSet(effects: [.channels, .threads, .sync]).description, "Concurrency")
        XCTAssertEqual(LilaEffectSet(effects: [.globalsRead, .globalsWrite]).description, "Globals")
        XCTAssertEqual(
            LilaEffectSet(effects: [.globalsWrite, .blocking, .threads, .channelsSend, .time]).description,
            "Time, Channels.Send, Threads, Blocking, Globals.Write"
        )
        XCTAssertEqual(
            LilaEffectSet.forbidding(.globals).description,
            "Outside, Concurrency, Blocking"
        )
        XCTAssertEqual(
            LilaEffectSet.forbidding(.synchronizedObjectForbidden).description,
            "Outside, Channels"
        )
        XCTAssertTrue(LilaEffectSet.pure.isSubset(of: .contained))
        XCTAssertTrue(LilaEffectSet.contained.isSubset(of: LilaEffectSet(effects: [.ioConsole])))
        XCTAssertFalse(LilaEffectSet.ioConsole.isSubset(of: .contained))
        XCTAssertFalse(LilaEffectSet.blocking.isSubset(of: .outside))
        XCTAssertFalse(LilaEffectSet.threads.isSubset(of: .outside))
        XCTAssertFalse(LilaEffectSet.syncRead.isSubset(of: .outside))

        // 2. Hard-removed `@pure` and `none`
        let removedCases: [(source: String, message: String, line: Int, column: Int)] = [
            ("@pure fn f() -> Int = 1\nfn main() {}", "'@pure' was removed; use '@effects(Pure)'", 1, 1),
            ("@effects(none) fn f() -> Int = 1\nfn main() {}", "'none' side effect was renamed to 'Contained'; use '@effects(Contained)'", 1, 10),
            ("@banEffects(Pure) fn main() {}", "'@banEffects(Pure)' is not allowed; list specific ambient side effects to forbid", 1, 13),
            ("@banEffects(Contained) fn main() {}", "'@banEffects(Contained)' is not allowed; list specific ambient side effects to forbid", 1, 13),
            ("@effects(Pure, IO.Console) fn f() {}\nfn main() {}", "'Pure' cannot be combined with other side-effect categories", 1, 1),
            ("@effects(Contained, Threads) fn f() {}\nfn main() {}", "'Contained' cannot be combined with other side-effect categories", 1, 1),
            ("@effects(Pure, Contained) fn f() {}\nfn main() {}", "'Pure' cannot be combined with other side-effect categories", 1, 1),
            ("@effects(Concurrency.Sync) fn f() {}\nfn main() {}", "write 'Sync' directly without the 'Concurrency.' prefix", 1, 10),
            ("@effects(Concurrency.Channels.Send) fn f() {}\nfn main() {}", "write 'Channels.Send' directly without the 'Concurrency.' prefix", 1, 10),
            ("@effects(Concurrency.Threads) fn f() {}\nfn main() {}", "write 'Threads' directly without the 'Concurrency.' prefix", 1, 10),
            ("@effects(Outside.IO) fn f() {}\nfn main() {}", "write 'IO' directly without the 'Outside.' prefix", 1, 10),
            ("@effects(Globals) @banEffects(Time) fn main() {}", "'@banEffects' cannot be combined with '@effects'", 1, 19),
            ("@banEffects(Globals) @effects(Time) fn main() {}", "'@effects' cannot be combined with '@banEffects'", 1, 22),
        ]
        for item in removedCases {
            await assertThrowsAsync(try await run(item.source)) { err in
                guard let parseErr = err as? LilaParseError else {
                    return XCTFail("Expected LilaParseError for '\(item.source)', got \(err)")
                }
                XCTAssertEqual(parseErr.message, item.message)
                XCTAssertEqual(parseErr.line, item.line)
                XCTAssertEqual(parseErr.column, item.column)
                XCTAssertNotNil(parseErr.span)
            }
        }

        // 3. @banEffects rejected on regular functions and methods (at parse time)
        await assertThrowsAsync(try await run("""
        @banEffects(Globals)
        fn helper() -> Int = 1
        fn main() {}
        """)) { err in
            guard let parseErr = err as? LilaParseError else {
                return XCTFail("Expected LilaParseError for @banEffects on function, got \(err)")
            }
            XCTAssertEqual(
                parseErr.message,
                "'@banEffects(...)' is only allowed on typespec requirements, function types, Invocation<R>, type declaration headers, and top-level 'fn main()'"
            )
            XCTAssertEqual(parseErr.line, 2)
            XCTAssertEqual(parseErr.column, 1)
            XCTAssertNotNil(parseErr.span)
        }
    }

    func testPureTierLocalContainedCallsProvenanceAndDeinit() async throws {
        // Allowed inside @effects(Pure):
        // - local var mutation
        // - local heap allocation + local mutation
        // - direct @effects(Contained) function / method calls on purely local targets
        // - read-only single mut ptr param (never mutated)
        // - local object with @effects(Contained) deinit
        let validPure = """
        struct LocalNum { v: Int }

        @effects(Contained)
        fn bumpLocal(b: mut LocalNum) {
            b.v := b.v + 1
        }

        @effects(Contained)
        object Counter {
            public var value: Int
            @effects(Contained)
            public fn init(v: Int) { self.value := v }
            @effects(Contained)
            public mutating fn add(d: Int) { self.value := self.value + d }
            @effects(Pure)
            public fn get() -> Int = self.value
            @effects(Contained)
            deinit {}
        }

        @effects(Contained)
        object PtrHolder {
            public let item: single mut ptr Counter
            @effects(Contained)
            public fn init(take p: single mut ptr Counter) { self.item := take p }
        }

        @effects(Pure)
        fn computePure(h: view PtrHolder) -> Int {
            var localX := LocalNum(v: 10)
            bumpLocal(mut localX)
            var localC: single mut ptr Counter := Counter(v: localX.v)
            localC.add(5)
            return localC.get() + h.item.get()
        }

        fn main() {
            let ext: single mut ptr Counter := Counter(v: 26)
            let holder := PtrHolder(take ext)
            println(computePure(holder))
        }
        """
        try await assertEqualAsync(try await run(validPure), "42\n")

        // Rejected: mutating through a single mut ptr held inside a view parameter inside @effects(Pure)
        await assertCompileError("""
        @effects(Contained)
        object Counter {
            public var value: Int
            @effects(Contained)
            public mutating fn add(d: Int) { self.value := self.value + d }
        }
        @effects(Contained)
        object PtrHolder {
            public let item: single mut ptr Counter
        }
        @effects(Pure)
        fn bad(h: view PtrHolder) { h.item.add(1) }
        fn main() {}
        """) { err in
            guard case .pointerError = err.kind else {
                XCTFail("expected pointerError for mutating external single mut ptr, got \(err)")
                return
            }
        }

        // Rejected: mutating fn, mut borrow param, take param, take on external single ptr
        for badSrc in [
            """
            @effects(Pure)
            fn bad(x: mut Int) { x := 1 }
            fn main() {}
            """,
            """
            struct Box { v: Int }
            @effects(Pure)
            fn bad(take b: single const ptr Box) -> Int = b.v
            fn main() {}
            """,
            """
            @effects(Contained)
            object Box {
                public var v: Int
                @effects(Pure)
                public mutating fn bad() {}
            }
            fn main() {}
            """,
            """
            struct Box { v: Int }
            @effects(Contained)
            fn consume(take b: single const ptr Box) -> Int = b.v
            @effects(Pure)
            fn bad(take p: single const ptr Box) -> Int = consume(take p)
            fn main() {}
            """,
        ] {
            await assertCompileError(badSrc) { err in
                guard case .pureViolation = err.kind else {
                    XCTFail("expected pureViolation, got \(err) for:\n\(badSrc)")
                    return
                }
            }
        }

        // Rejected: indirect @effects(Contained) closure call inside @effects(Pure)
        await assertCompileError("""
        @effects(Pure)
        fn bad(cb: @effects(Contained) (Int) -> Int) -> Int = cb(1)
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation for indirect Contained call, got \(err)")
                return
            }
        }

        // Rejected: local value with ambient-effect deinit inside @effects(Pure)
        await assertCompileError("""
        @effects(IO.Console)
        object Noisy {
            public let x: Int
            @effects(IO.Console)
            deinit { println(self.x) }
        }
        @effects(Pure)
        fn bad() -> Int {
            let n := Noisy(x: 1)
            return n.x
        }
        fn main() {}
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("expected pureViolation for ambient-effect local deinit, got \(err)")
                return
            }
        }
    }

    func testSyncEffectsLockFreeFrozenAndMonitorCeiling() async throws {
        // Non-mutating monitor call emits Sync.Read, mutating emits Sync.Write,
        // lock-free public let Frozen field read emits no Sync effect,
        // reentrant self.helper() inside monitor emits no Sync effect,
        // monitor opting into IO.Console (non-blocking) can call println.
        let validSync = """
        @effects(IO.Console)
        synchronized object Meter {
            public let name: String := "rpm"
            isolated var count: Int := 0
            @effects(Contained)
            public mutating fn bump() {
                self.addOne()
            }
            @effects(Contained)
            isolated mutating fn addOne() {
                self.count := self.count + 1
            }
            @effects(Contained)
            public fn get() -> Int = self.count
            public fn announce() {
                println(self.name)
            }
        }

        @effects(Pure)
        fn readName(m: sync const ptr Meter) -> String = m.name

        @effects(Sync.Read)
        fn readCount(m: sync const ptr Meter) -> Int = m.get()

        @effects(Sync.Write)
        fn bumpIt(m: sync mut ptr Meter) { m.bump() }

        fn main() {
            let m := Meter()
            m.announce()
            bumpIt(m)
            println(readName(m))
            println(readCount(m))
        }
        """
        try await assertEqualAsync(try await run(validSync), "rpm\nrpm\n1\n")

        // Sync.Read cannot call mutating monitor method (Sync.Write)
        await assertCompileError("""
        synchronized object Meter {
            isolated var count: Int := 0
            public mutating fn bump() { self.count := self.count + 1 }
        }
        @effects(Sync.Read)
        fn bad(m: sync mut ptr Meter) { m.bump() }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, let allowed) = err.kind else {
                XCTFail("expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(req, "Sync.Write")
            XCTAssertEqual(allowed, "Sync.Read")
        }

        // Non-blocking std.io.println allowed in monitor with @effects(IO.Console),
        // while blocking std.io.readLine and std.fs.exists are rejected.
        await assertCompileError("""
        @effects(IO.Console)
        synchronized object BadRead {
            isolated var x: Int := 0
            public fn read() { let _ := std.io.readLine() }
        }
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, _) = err.kind else {
                XCTFail("expected sideEffectNotPermitted for readLine, got \(err)")
                return
            }
            XCTAssertEqual(req, "IO.Console, Blocking")
        }
    }

    func testNonFrozenLetGlobalsAndLevel1Conditions() async throws {
        // Frozen let global is effect-free; non-Frozen let global requires Globals.Read
        let frozenAndLevel1Valid = """
        let FROZEN_NUM: Int := 40
        object Holder {
            public var x: Int
        }
        let NON_FROZEN: single mut ptr Holder := Holder(x: 2)

        @effects(Pure)
        fn readFrozen() -> Int = FROZEN_NUM

        @effects(Globals.Read)
        fn readNonFrozen() -> Int = NON_FROZEN.x

        fn unannotatedPred(n: Int) -> Bool = n > 0

        fn main() {
            if unannotatedPred(readFrozen()) {
                println(readFrozen() + readNonFrozen())
            }
        }
        """
        try await assertEqualAsync(try await run(frozenAndLevel1Valid), "42\n")

        // @effects(Contained) cannot read non-Frozen top-level let global
        await assertCompileError("""
        object Holder { public var x: Int }
        let NON_FROZEN: single mut ptr Holder := Holder(x: 2)
        @effects(Contained)
        fn bad() -> Int = NON_FROZEN.x
        fn main() {}
        """) { err in
            guard case .sideEffectNotPermitted(_, let req, _) = err.kind else {
                XCTFail("expected sideEffectNotPermitted for non-Frozen let global, got \(err)")
                return
            }
            XCTAssertEqual(req, "Globals.Read")
        }

        // Level 1 condition rejects Sync.Read and Sync.Write
        for callBody in ["m.get() > 0", "m.bump()"] {
            await assertCompileError("""
            synchronized object M {
                isolated var v: Int := 1
                public fn get() -> Int = self.v
                public mutating fn bump() -> Bool {
                    self.v := self.v + 1
                    return true
                }
            }
            @effects(Sync)
            fn check(m: sync mut ptr M) -> Int {
                if \(callBody) { return 1 }
                return 0
            }
            fn main() {}
            """) { err in
                guard case .pureReadConditionViolation = err.kind else {
                    XCTFail("expected pureReadConditionViolation for \(callBody), got \(err)")
                    return
                }
            }
        }
    }

    func testReflectSideEffectNewDomainsAndStrictnessDiagnostics() async throws {
        // ReflectSideEffect variants + hierarchy checks
        let reflectSrc = """
        @effects(Channels.Send) fn sendOnly() {}
        @effects(Channels.Recv) fn recvOnly() {}
        @effects(Channels) fn bothChannels() {}
        @effects(Threads) fn launchOnly() {}
        @effects(Sync.Read) fn syncReadOnly() {}
        @effects(Sync.Write) fn syncWriteOnly() {}
        @effects(Sync) fn bothSync() {}
        @effects(Concurrency) fn allConcurrency() {}
        @effects(Blocking) fn blockingOnly() {}

        @effects(Concurrency)
        fn verify() -> Bool {
            comptime {
                if reflect.sideEffects(sendOnly)[0] != ReflectSideEffect.ChannelsSend {
                    compileError("expected ChannelsSend")
                }
                if reflect.sideEffects(recvOnly)[0] != ReflectSideEffect.ChannelsRecv {
                    compileError("expected ChannelsRecv")
                }
                if reflect.sideEffects(bothChannels)[0] != ReflectSideEffect.Channels {
                    compileError("expected Channels")
                }
                if reflect.sideEffects(launchOnly)[0] != ReflectSideEffect.Threads {
                    compileError("expected Threads")
                }
                if reflect.sideEffects(syncReadOnly)[0] != ReflectSideEffect.SyncRead {
                    compileError("expected SyncRead")
                }
                if reflect.sideEffects(syncWriteOnly)[0] != ReflectSideEffect.SyncWrite {
                    compileError("expected SyncWrite")
                }
                if reflect.sideEffects(bothSync)[0] != ReflectSideEffect.Sync {
                    compileError("expected Sync")
                }
                if reflect.sideEffects(allConcurrency)[0] != ReflectSideEffect.Concurrency {
                    compileError("expected Concurrency")
                }
                if reflect.sideEffects(blockingOnly)[0] != ReflectSideEffect.Blocking {
                    compileError("expected Blocking")
                }
                if (not reflect.hasSideEffect(allConcurrency, ReflectSideEffect.ChannelsSend) or
                    not reflect.hasSideEffect(allConcurrency, ReflectSideEffect.Threads) or
                    not reflect.hasSideEffect(allConcurrency, ReflectSideEffect.SyncWrite) or
                    not reflect.callerPermitsSideEffect(ReflectSideEffect.SyncRead) or
                    reflect.callerPermitsSideEffect(ReflectSideEffect.Blocking)) {
                    compileError("Concurrency hierarchy mismatch")
                }
            }
            return true
        }

        fn main() {
            println(verify())
        }
        """
        try await assertEqualAsync(try await run(reflectSrc), "true\n")

        // Strictness: [broadEffects] on Concurrency and [redundantEffects] on Pure/Contained/Concurrency
        let strictSrc = """
        @effects(Concurrency)
        fn onlyThreads() {
            let _ := std.threads.launch(invocation work())
        }

        @effects(Pure) fn work() -> Int = 1

        @effects(Pure, Pure)
        fn dupPure() -> Int = 1

        struct LocalBox { v: Int }

        @effects(Contained, Contained)
        fn dupContained(b: mut LocalBox) { b.v := 1 }

        @effects(Concurrency, Channels.Send, Sync)
        fn redConcurrency() {}

        fn main() {
            onlyThreads()
            var x := LocalBox(v: 0)
            dupContained(mut x)
            let _ := dupPure()
            redConcurrency()
        }
        """
        let warnings = try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: strictSrc)],
            strictness: .laborious
        )
        let msgs = warnings.map(\.description)
        XCTAssertTrue(
            msgs.contains { $0.contains("[broadEffects]") && $0.contains("'onlyThreads'") && $0.contains("Concurrency") },
            "expected broadEffects on Concurrency, got: \(msgs)"
        )
        XCTAssertTrue(
            msgs.contains { $0.contains("[redundantEffects]") && $0.contains("Pure") },
            "expected redundantEffects for duplicate Pure, got: \(msgs)"
        )
        XCTAssertTrue(
            msgs.contains { $0.contains("[redundantEffects]") && $0.contains("Contained") },
            "expected redundantEffects for duplicate Contained, got: \(msgs)"
        )
        XCTAssertTrue(
            msgs.contains { $0.contains("[redundantEffects]") && $0.contains("Channels.Send") && $0.contains("Concurrency") },
            "expected redundantEffects for Channels.Send under Concurrency, got: \(msgs)"
        )
        XCTAssertTrue(
            msgs.contains { $0.contains("[redundantEffects]") && $0.contains("Sync") && $0.contains("Concurrency") },
            "expected redundantEffects for Sync under Concurrency, got: \(msgs)"
        )
    }
}
