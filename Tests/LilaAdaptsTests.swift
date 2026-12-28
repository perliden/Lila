import XCTest
@testable import LilaCompiler

final class LilaAdaptsTests: LilaTestCase {
    private func check(_ source: String, strictness: LilaStrictnessLevel = .easy) throws {
        try LilaRunner.checkOnly(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: strictness
        )
    }

    private func run(_ source: String, strictness: LilaStrictnessLevel = .easy) async throws -> String {
        try await LilaRunner.runAndCaptureIO(source: source, strictness: strictness).stdout
    }

    private func expectCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) {
        do {
            try self.check(source, strictness: strictness)
            XCTFail("Expected compile error", file: file, line: line)
        } catch let error as LilaCompileError {
            check(error)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    func testBasicPureAdaptsComparable() async throws {
        let source = """
        @effects(Pure, Adapts)
        fn pickMin<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }

        @effects(Pure)
        fn useInt(a: Int, b: Int) -> Int = pickMin(a, b)

        fn main() {
            println(useInt(3, 2))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "2\n")
    }

    func testAdaptsPropagatesIOEffects() async throws {
        let source = """
        object LoggingId implements Comparable, Equatable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("compare")
                return self.v - other.v
            }
            @effects(IO.Console)
            public operator ==(a: LoggingId, b: LoggingId) -> Bool {
                println("eq")
                return a.v == b.v
            }
            @effects(IO.Console)
            public operator !=(a: LoggingId, b: LoggingId) -> Bool {
                return not (a == b)
            }
        }

        @effects(Pure, Adapts)
        fn pickMin<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }

        @effects(IO.Console)
        fn useLit(a: LoggingId, b: LoggingId) -> LoggingId = pickMin(a, b)

        fn main() {
            let a := LoggingId(v: 5)
            let b := LoggingId(v: 3)
            let m := useLit(a, b)
            println(m.v)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "compare\n3\n")
    }

    func testAdaptsIORejectedInPureCaller() {
        let source = """
        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("compare")
                return self.v - other.v
            }
        }

        @effects(Pure, Adapts)
        fn pickMin<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }

        @effects(Pure)
        fn bad(a: LoggingId, b: LoggingId) -> LoggingId = pickMin(a, b)
        """
        expectCompileError(source) { error in
            XCTAssertTrue(error.description.contains("IO.Console"), "got \(error)")
        }
    }

    func testGenericObjectAdaptsMethodAndLazyHeader() async throws {
        let source = """
        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("cmp")
                return self.v - other.v
            }
        }

        object BoxedKey<T: Comparable> implements Comparable {
            public let key: T
            @effects(Pure, Adapts)
            public fn compare(other: BoxedKey<T>) -> Int = self.key.compare(other.key)
        }

        @effects(IO.Console)
        fn useBox(a: BoxedKey<LoggingId>, b: BoxedKey<LoggingId>) -> Int = a.compare(b)

        fn main() {
            let a := BoxedKey(key: LoggingId(v: 9))
            let b := BoxedKey(key: LoggingId(v: 4))
            println(useBox(a, b))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "cmp\n5\n")
    }

    func testGenericObjectAdaptsMethodHeaderRejectedLazily() async {
        let source = """
        var counter: Int := 0

        object GlobalComparable implements Comparable {
            public let v: Int
            @effects(Globals.Read)
            public fn compare(other: GlobalComparable) -> Int = counter - other.v
        }

        object BoxedKey<T: Comparable> implements Comparable {
            public let key: T
            @effects(Pure, Adapts)
            public fn compare(other: BoxedKey<T>) -> Int = self.key.compare(other.key)
        }

        @effects(Globals.Read)
        fn useBox(a: BoxedKey<GlobalComparable>, b: BoxedKey<GlobalComparable>) -> Int = a.compare(b)

        fn main() {
            let a := BoxedKey(key: GlobalComparable(v: 1))
            let b := BoxedKey(key: GlobalComparable(v: 2))
            println(useBox(a, b))
        }
        """
        expectCompileError(source) { error in
            guard case .methodExceedsObjectEffects = error.kind else {
                return XCTFail("expected methodExceedsObjectEffects, got \(error)")
            }
        }
    }

    func testGenericWrapperDeinitSplit() async throws {
        let source = """
        object LoggingId {
            public let v: Int
            @effects(IO.Console)
            public fn init(v: Int) {
                self.v := v
                println("made")
            }
            @effects(IO.Console)
            deinit {
                println("deinit log")
            }
        }

        object Box<T> {
            public let value: T
            @effects(Contained)
            deinit {
            }
        }

        @effects(IO.Console, Adapts)
        fn dropBox<T>(x: Box<T>) {
            println("body")
        }

        fn main() {
            dropBox(Box(value: LoggingId(v: 7)))
        }
        """
        let out = try await run(source)
        XCTAssertTrue(out.contains("made"))
        XCTAssertTrue(out.contains("body"))
        XCTAssertTrue(out.contains("deinit log"))
    }

    func testAdaptsFunctionItemAndInvocationReflection() async throws {
        let source = """
        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("cmp")
                return self.v - other.v
            }
        }

        @effects(Pure, Adapts)
        fn pickMin<T: Comparable>(a: T, b: T) -> T {
            if a.compare(b) <= 0 { return a }
            return b
        }

        alias minInt = pickMin<Int>
        alias minLog = pickMin<LoggingId>

        @effects(Pure)
        fn checkPureItem<F>(f: F) {
            comptime {
                if not reflect.isPure(F) or not reflect.isFrozen(F) {
                    compileError("pure item mismatch")
                }
                if reflect.hasSideEffect(F, ReflectSideEffect.IOConsole) {
                    compileError("unexpected IO on pure item")
                }
            }
        }

        @effects(Pure)
        fn checkIOItem<F>(f: F) {
            comptime {
                if reflect.isPure(F) or reflect.isFrozen(F) {
                    compileError("IO item mismatch")
                }
                if not reflect.hasSideEffect(F, ReflectSideEffect.IOConsole) {
                    compileError("missing IO on item")
                }
            }
        }

        @effects(IO.Console)
        fn checkInvocation(a: LoggingId, b: LoggingId) -> Int {
            let inv := invocation pickMin<LoggingId>(a, b)
            comptime {
                if reflect.isPure(inv) {
                    compileError("invocation unexpectedly pure")
                }
                if not reflect.hasSideEffect(inv, ReflectSideEffect.IOConsole) {
                    compileError("invocation missing IO")
                }
            }
            let r := execute(take inv)
            return r.v
        }

        fn main() {
            checkPureItem(minInt)
            checkIOItem(minLog)
            let a := LoggingId(v: 9)
            let b := LoggingId(v: 4)
            println(checkInvocation(a, b))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "cmp\n4\n")
    }

    func testAdaptsExplicitContractRejectedAtInstantiation() {
        let source = """
        typespec PureComparable = object {
            @effects(Pure)
            fn compare(other: Self) -> Int
        }

        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("cmp")
                return self.v - other.v
            }
        }

        object BoxedKey<T: Comparable> implements Comparable, PureComparable {
            public let key: T
            @effects(Pure, Adapts)
            public fn compare(other: BoxedKey<T>) -> Int = self.key.compare(other.key)
        }

        @effects(Pure)
        fn useStrict<X: PureComparable>(x: X) -> Int = x.compare(x)

        fn main() {
            let b := BoxedKey(key: LoggingId(v: 1))
            println(useStrict(b))
        }
        """
        expectCompileError(source) { error in
            guard case .conformanceViolation = error.kind else {
                return XCTFail("expected conformanceViolation, got \(error)")
            }
        }
    }

    func testAdaptsClosureBodyInheritance() async throws {
        let source = """
        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("cmp")
                return self.v - other.v
            }
        }

        @effects(Pure, Adapts)
        fn cmpViaClosure<T: Comparable>(a: T, b: T) -> Int {
            let c := fn (x: T, y: T) -> Int {
                if x.compare(y) <= 0 { return -1 }
                return 1
            }
            return c(a, b)
        }

        @effects(IO.Console)
        fn main() {
            let a := LoggingId(v: 1)
            let b := LoggingId(v: 2)
            println(cmpViaClosure(a, b))
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "cmp\n-1\n")
    }

    func testAdaptsDefaultParameterCallSiteEffects() async throws {
        let base = """
        @effects(Pure, Adapts)
        fn defaultCount<T>() -> Int {
            let a: Array<T> := []
            return 1
        }

        @effects(Pure, Adapts)
        fn useDefault<T>(n: Int := defaultCount<T>()) -> Int = n
        """

        let supplied = base + """

        @effects(Pure)
        fn supplied() -> Int = useDefault<Int>(n: 5)
        fn main() { println(supplied()) }
        """
        let out = try await run(supplied)
        XCTAssertEqual(out, "5\n")

        let omittedBad = base + """

        object LoggingId {
            public let v: Int
            @effects(IO.Console)
            public fn init(v: Int) { self.v := v }
            @effects(IO.Console)
            deinit { println("drop") }
        }

        @effects(Pure)
        fn omitted() -> Int = useDefault<LoggingId>()
        fn main() { println(omitted()) }
        """
        expectCompileError(omittedBad) { error in
            XCTAssertTrue(error.description.contains("IO.Console"), "got \(error)")
        }
    }

    func testAdaptsIteratorLocalAndIO() async throws {
        let source = """
        object PureIter implements Iterator<Int> {
            private var i: Int
            @effects(Pure)
            public fn init() { self.i := 0 }
            @effects(Contained)
            public mutating fn next() -> Optional<Int> {
                if self.i >= 3 { return None }
                self.i := self.i + 1
                return Some(self.i)
            }
        }

        object IOIter implements Iterator<Int> {
            private var i: Int
            @effects(IO.Console)
            public fn init() { self.i := 0 }
            @effects(IO.Console)
            public mutating fn next() -> Optional<Int> {
                if self.i >= 2 { return None }
                println("next")
                self.i := self.i + 1
                return Some(self.i)
            }
        }

        @effects(Contained, Adapts)
        fn countItems<T, I: Iterator<T>>(it: mut I) -> Int {
            var n := 0
            for _ in it { n := n + 1 }
            return n
        }

        @effects(Pure)
        fn useLocal() -> Int {
            var it := PureIter()
            return countItems(mut it)
        }

        @effects(IO.Console)
        fn useIO() -> Int {
            var it := IOIter()
            return countItems(mut it)
        }

        fn main() {
            println(useLocal())
            println(useIO())
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "3\nnext\nnext\n2\n")
    }

    func testAdaptsStdLibraryForEachNarrowedCaller() async throws {
        let source = """
        open std.parallel.pipe as pipe
        open std.io { println }

        @effects(IO.Console)
        fn emit(x: Int) {
            println(x)
        }

        @effects(IO.Console, Channels, Threads, Blocking)
        fn runNarrow() {
            var items: single mut ptr Array<Int> := Array<Int>()
            items.add(1)
            items.add(2)
            take items
                |> pipe.from(buffer: 4, batchSize: 1)
                |> pipe.forEach(emit)
        }

        fn main() { runNarrow() }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "1\n2\n")
    }

    func testAdaptsStdLibraryHelpersWithLoggingId() async throws {
        let source = """
        open std.io { println }
        open std.cmp { min, max, compare, clamp }
        open std.collections { contains, indexOf, binarySearch, sort }
        open std.assert { assertEq }

        object LoggingId implements Comparable, Equatable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("cmp")
                return self.v - other.v
            }
            @effects(IO.Console)
            public operator ==(a: LoggingId, b: LoggingId) -> Bool {
                println("eq")
                return a.v == b.v
            }
            @effects(IO.Console)
            public operator !=(a: LoggingId, b: LoggingId) -> Bool {
                return not (a == b)
            }
        }

        @effects(Pure)
        fn pureHelpers() -> Int {
            let a := min(1, 2)
            let b := max(1, 2)
            let arr: Array<Int> := [3, 1, 2]
            let sorted := sort(arr)
            if contains(arr, 2) and indexOf(arr, 3) == Some(0) and binarySearch(sorted, 2) == Some(1) {
                assertEq(a + b, 3)
            }
            return sorted.get(0)
        }

        @effects(IO.Console)
        fn ioHelpers() -> Int {
            let a := LoggingId(v: 3)
            let b := LoggingId(v: 1)
            let m := min(a, b)
            let arr: Array<LoggingId> := [a, b]
            let _ := contains(arr, a)
            let sorted := sort(arr)
            assertEq(m.v, 1)
            return sorted.get(0).v
        }

        fn main() {
            println(pureHelpers())
            println(ioHelpers())
        }
        """
        let out = try await run(source)
        XCTAssertTrue(out.hasPrefix("1\n"))
    }

    func testAdaptsStrictnessWarnings() throws {
        let src = """
        @effects(Pure, Adapts)
        fn id<T>(x: T) -> T = x

        @effects(Pure, Adapts)
        fn ignoreCopy<T: Copyable>(_x: T) {}

        @effects(Pure, Adapts)
        fn ignoreNoDeinit<T: NoDeinit>(_x: Array<T>) {}

        @effects(Pure, Adapts)
        fn dropGeneric<T>(_x: T) {}

        @effects(Outside, Adapts)
        fn broad<T>(x: T) -> T = x

        fn main() {}
        """
        let moderateWarnings = try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: src)],
            strictness: .moderate
        )
        let redundant = moderateWarnings.filter { $0.message.contains("redundantEffects") }
        XCTAssertEqual(redundant.count, 4, "got \(moderateWarnings)")

        let laboriousWarnings = try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: src)],
            strictness: .laborious
        )
        let broad = laboriousWarnings.filter { $0.message.contains("broadEffects") }
        XCTAssertEqual(broad.count, 1, "got \(laboriousWarnings)")
    }

    func testAdaptsComptimeBranchSuppressesZeroWarning() throws {
        let src = """
        @effects(Pure, Adapts)
        fn maybeMin<T: Comparable, comptime flag: Bool>(a: T, b: T) -> Int {
            comptime if flag {
                if a.compare(b) <= 0 { return -1 }
                return 1
            }
            return 0
        }

        fn main() {
            println(maybeMin<Int, false>(1, 2))
        }
        """
        let warnings = try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: src)],
            strictness: .moderate
        )
        XCTAssertFalse(warnings.contains { $0.message.contains("redundantEffects") }, "got \(warnings)")
    }

    func testAdaptsInvalidPlacementsAndSyntax() {
        let bad = [
            "@effects(Pure, IO.Console, Adapts)\nfn f<T>(x: T) -> T = x",
            "@banEffects(Globals, Adapts)\nfn f<T>(x: T) -> T = x",
            "@effects(Pure, Adapts)\nfn f(x: Int) -> Int = x",
            "@effects(Pure, Adapts)\nfn f<T>(x: T) -> T = x\n@effects(Pure, Adapts) object Thing<T> { public let x: T }",
            "@effects(Pure, Adapts)\nfn main() {}",
            "@effects(Pure, Adapts)\ncomptime fn f<T>(x: T) -> T = x"
        ]
        for source in bad {
            expectCompileError(source) { error in
                switch error.kind {
                case .invalidAnnotation, .invalidTopLevelStatement, .invalidControlFlow:
                    break
                default:
                    XCTFail("expected annotation/position error, got \(error)")
                }
            }
        }
    }

    func testBareAdaptsRejected() {
        expectCompileError("""
        @effects(Adapts)
        fn f<T>(x: T) -> T = x
        """) { error in
            guard case .invalidAnnotation = error.kind else {
                return XCTFail("expected invalidAnnotation, got \(error)")
            }
        }
    }

    func testMutualRecursionLeastFixedPointPropagatesEffects() {
        let source = """
        object LoggingId implements Comparable {
            public let v: Int
            @effects(IO.Console)
            public fn compare(other: LoggingId) -> Int {
                println("compare")
                return self.v - other.v
            }
        }

        @effects(Pure, Adapts)
        fn mutualA<T: Comparable>(x: T, y: T, depth: Int) -> Int {
            if depth > 0 { return mutualB<T>(x, y, depth - 1) }
            return 0
        }

        @effects(Pure, Adapts)
        fn mutualB<T: Comparable>(x: T, y: T, depth: Int) -> Int {
            let r := mutualA<T>(x, y, depth)
            if depth > 5 { return x.compare(y) }
            return r
        }

        fn main() {
            let a := LoggingId(v: 1)
            let b := LoggingId(v: 2)
            println(mutualB<LoggingId>(a, b, 0))
        }

        @effects(Pure)
        fn bad(a: LoggingId, b: LoggingId) -> Int {
            return mutualA<LoggingId>(a, b, 0)
        }
        """
        expectCompileError(source) { error in
            XCTAssertTrue(error.description.contains("IO.Console"), "got \(error)")
        }
    }
}
