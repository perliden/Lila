import XCTest
@testable import LilaCompiler

final class LilaLabeledArgsAndDefaultsTests: LilaTestCase {
    private func run(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source, strictness: strictness)
    }

    private func runWithWarnings(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(source: source, strictness: strictness)
    }

    private func runFiles(_ files: [(String, String)]) async throws -> String {
        let sources = files.map { LilaSourceFile(name: $0.0, source: $0.1) }
        return try await LilaRunner.runAndCaptureOutput(files: sources)
    }

    private func assertCompileError(
        _ source: String,
        expected: LilaCompileError.Kind,
        expectedLine: Int? = nil,
        expectedColumn: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTFail("Expected compile error \(expected), but program succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            XCTAssertEqual(err.kind, expected, "Unexpected error kind: \(err)", file: file, line: line)
            if let expectedLine {
                XCTAssertEqual(err.span?.line, expectedLine, "Unexpected error line for \(err)", file: file, line: line)
            }
            if let expectedColumn {
                XCTAssertEqual(err.span?.column, expectedColumn, "Unexpected error column for \(err)", file: file, line: line)
            }
        } catch {
            XCTFail("Expected LilaCompileError \(expected), got \(error)", file: file, line: line)
        }
    }

    private func assertCompileErrorFiles(
        _ files: [(String, String)],
        expected: LilaCompileError.Kind,
        expectedLine: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await runFiles(files)
            XCTFail("Expected compile error \(expected), but program succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            XCTAssertEqual(err.kind, expected, "Unexpected error kind: \(err)", file: file, line: line)
            if let expectedLine {
                XCTAssertEqual(err.span?.line, expectedLine, "Unexpected error line for \(err)", file: file, line: line)
            }
        } catch {
            XCTFail("Expected LilaCompileError \(expected), got \(error)", file: file, line: line)
        }
    }

    private func assertCompileErrorKind(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTFail("Expected compile error, but program succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            check(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Must Accept: Top-level, Methods, Init, Generic, Where, Comptime

    func testPositionalLabeledAndMixedCallsOnTopLevelFunctions() async throws {
        let src = """
        @sideEffects(Pure)
        fn add(a: Int, b: Int) -> Int {
            return a + b
        }

        @sideEffects(Pure)
        fn formatNum(n: Int, base: Int := 10, signed: Bool := false, width: Int := 0) -> Int {
            var out := n * base + width
            if signed { out := -out }
            return out
        }

        fn main() {
            println(add(1, 2))
            println(add(a: 3, b: 4))
            println(add(5, b: 6))
            println(formatNum(7))
            println(formatNum(7, width: 2))
            println(formatNum(n: 7, signed: true))
            println(formatNum(7, base: 16, signed: false, width: 1))
        }
        """
        try await assertEqualAsync(try await run(src), "3\n7\n11\n70\n72\n-70\n113\n")
    }

    func testObjectAndUnionMethodsAndExplicitInit() async throws {
        let src = """
        object Counter {
            public var value: Int
            public var step: Int

            public fn init(start: Int, step: Int := 1) {
                self.value := start
                self.step := step
            }

            public mutating fn bump(times: Int := 1, extra: Int := 0) {
                self.value := self.value + self.step * times + extra
            }
        }

        union Tag =
            | One(v: Int)
            | Two(a: Int, b: Int) {
            public fn score(weight: Int := 1, bonus: Int := 0) -> Int {
                match self {
                    One(a) => return a * weight + bonus
                    Two(a, b) => return (a + b) * weight + bonus
                }
            }
        }

        fn main() {
            var c := Counter(10)
            c.bump()
            c.bump(times: 2, extra: 3)
            println(c.value)

            var c2 := Counter(start: 5, step: 4)
            c2.bump(extra: 1)
            println(c2.value)

            let t1 := Tag.One(3)
            let t2 := Tag.Two(2, 4)
            println(t1.score())
            println(t1.score(weight: 2, bonus: 5))
            println(t2.score(bonus: 10))
        }
        """
        try await assertEqualAsync(try await run(src), "16\n10\n3\n11\n16\n")
    }

    func testGenericFunctionAndTypedWhereHelpersAndComptime() async throws {
        let src = """
        @sideEffects(Pure)
        fn pick<T>(first: T, second: T, useSecond: Bool := false) -> T {
            if useSecond { return second }
            return first
        }

        comptime fn scale(x: Int, factor: Int := 3, offset: Int := 1) -> Int {
            return x * factor + offset
        }

        fn compute(n: Int) -> Int {
            return helper(n, bias: 5)
        } where {
            fn helper(x: Int, mult: Int := 2, bias: Int := 0) -> Int {
                return x * mult + bias
            }
        }

        fn main() {
            println(pick(10, 20))
            println(pick(10, 20, useSecond: true))
            println(pick(first: "a", second: "b", useSecond: true))
            println(comptime scale(4))
            println(comptime scale(4, offset: 2))
            println(comptime scale(x: 4, factor: 5))
            println(compute(6))
        }
        """
        try await assertEqualAsync(try await run(src), "10\n20\nb\n13\n14\n21\n17\n")
    }

    // MARK: - 2. Must Accept: Forward Pipe, Invocation, Markers, Contextual Keywords, Alias

    func testForwardPipeWithMixedLabeledArgsAndOmittedDefaults() async throws {
        let src = """
        @sideEffects(Pure)
        fn affine(x: Int, mul: Int, add: Int := 0, negate: Bool := false) -> Int {
            var r := x * mul + add
            if negate { r := -r }
            return r
        }

        fn main() {
            let a := 5 |> affine(3, add: 2)
            let b := 5 |> affine(mul: 4, negate: true)
            println(a)
            println(b)
        }
        """
        try await assertEqualAsync(try await run(src), "17\n-20\n")
    }

    func testInvocationLabeledArgsAndEagerDefaultEvaluation() async throws {
        let src = """
        var counter := 0

        @sideEffects(Globals.Read, Globals.Write)
        fn nextTick() -> Int {
            counter := counter + 1
            return counter
        }

        @sideEffects(Globals.Read, Globals.Write)
        fn record(label: String, id: Int := nextTick(), scale: Int := 1) -> Int {
            return id * scale
        }

        fn main() {
            let inv := invocation record("job", scale: 10)
            println(counter)
            println(execute(take inv))
            println(counter)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n10\n1\n")
    }

    func testOwnershipMarkersAndContextualKeywordLabels() async throws {
        let src = """
        struct Cell { n: Int }

        fn addInto(dst: mut Cell, delta: Int := 1) {
            dst.n := dst.n + delta
        }

        fn consumePtr(take payload: single mut ptr Cell, bonus: Int := 5) -> Int {
            return payload.n + bonus
        }

        fn kwParams(take: Int, view: Int, const: Int, sync: Int, link: Int := 10) -> Int {
            return take + view + const + sync + link
        }

        fn passOwned(take p: single mut ptr Cell) -> Int {
            return p.n
        }

        fn main() {
            var total := Cell(n: 10)
            addInto(dst: mut total, delta: 4)
            addInto(mut total)
            println(total.n)

            let p1: single mut ptr Cell := Cell(n: 7)
            println(consumePtr(payload: take p1))

            let p2: single mut ptr Cell := Cell(n: 9)
            println(passOwned(take p2))

            println(kwParams(take: 1, view: 2, const: 3, sync: 4))
            println(kwParams(take: 1, view: 2, const: 3, sync: 4, link: 5))
        }
        """
        try await assertEqualAsync(try await run(src), "15\n12\n9\n20\n15\n")
    }

    func testFunctionAliasPreservesLabelsAndDefaults() async throws {
        let src = """
        fn greetValue(base: Int, bonus: Int := 10, double: Bool := false) -> Int {
            let s := base + bonus
            if double { return s * 2 }
            return s
        }

        alias calc = greetValue

        fn main() {
            println(calc(5))
            println(calc(base: 5, double: true))
            println(calc(5, bonus: 3, double: false))
        }
        """
        try await assertEqualAsync(try await run(src), "15\n30\n8\n")
    }

    // MARK: - 3. Must Accept: Typespec Resolution (A2), Cross-Module Scope, Fresh Defaults, Immortal, Time

    func testGenericTypespecLabelResolutionWithConcreteRenameAndDefaults() async throws {
        let src = """
        typespec Combiner = object {
            fn combine(left: Int, right: Int) -> Int
        }

        object Concrete implements Combiner {
            public fn combine(lhs: Int, rhs: Int := 100) -> Int {
                return lhs * 10 + rhs
            }
        }

        fn runGeneric<C: Combiner>(c: C, x: Int, y: Int) -> Int {
            return c.combine(left: x, right: y)
        }

        fn main() {
            let c := Concrete()
            println(runGeneric(c, 2, 3))
            println(c.combine(lhs: 2))
            println(c.combine(lhs: 2, rhs: 5))
        }
        """
        try await assertEqualAsync(try await run(src), "23\n120\n25\n")
    }

    func testCrossModulePrivateDefaultAndNoCallerLocalShadowing() async throws {
        let lib = ("lib.lila", """
        module Config

        let defaultScale := 100
        fn helperBias() -> Int { return 7 }

        public fn apply(x: Int, scale: Int := defaultScale, bias: Int := helperBias()) -> Int {
            return x * scale + bias
        }
        """)
        let main = ("main.lila", """
        open Config

        fn main() {
            let defaultScale := 1
            let helperBias := 999
            println(apply(3))
            println(apply(3, scale: defaultScale, bias: helperBias))
        }
        """)
        try await assertEqualAsync(try await runFiles([lib, main]), "307\n1002\n")
    }

    func testFreshMutableAndHeapDefaultsPerCall() async throws {
        let src = """
        open std.collections

        fn pushInto(item: Int, buf: Array<Int> := []) -> Int {
            var b := buf
            b.add(item)
            return b.count()
        }

        struct Cell { n: Int }

        fn bumpBox(delta: Int, take box: single mut ptr Cell := Cell(n: 0)) -> Int {
            box.n := box.n + delta
            return box.n
        }

        fn main() {
            println(pushInto(1))
            println(pushInto(2))
            println(bumpBox(5))
            println(bumpBox(9))
        }
        """
        try await assertEqualAsync(try await run(src), "1\n1\n5\n9\n")
    }

    func testImmortalLocalDefaults() async throws {
        let src = """
        open std.collections

        struct Cell { n: Int }
        let globalCell := Cell(n: 42)

        fn readOpt(opt: Optional<view Int> := None) -> Int {
            match opt {
                Some(_) => return 17
                None => return -1
            }
        }

        fn readGlobalView(v: view Cell := globalCell) -> Int {
            return v.n
        }

        fn readSlice(s: local Slice<Int> := emptySlice<Int>()) -> Int {
            return s.count()
        }

        fn main() {
            println(readOpt())
            let x := 17
            let vx: view Int := x
            println(readOpt(opt: Some(vx)))
            println(readGlobalView())
            println(readSlice())
        }
        """
        try await assertEqualAsync(try await run(src), "-1\n17\n42\n0\n")
    }

    func testDefaultFollowsCalleeDeclaredSideEffects() async throws {
        let src = """
        open std.time

        @sideEffects(Time)
        fn stamp(atMs: Int := unixTimestampMs()) -> Bool {
            return atMs > 0
        }

        fn main() {
            println(stamp())
        }
        """
        try await assertEqualAsync(try await run(src), "true\n")
    }

    func testFirstClassFunctionValueHasFullArityAndPositionalCall() async throws {
        let src = """
        @sideEffects(Pure)
        fn compute(a: Int, b: Int, scale: Int := 10, offset: Int := 1) -> Int {
            return (a + b) * scale + offset
        }

        fn main() {
            let f: (Int, Int, Int, Int) -> Int := compute
            println(f(2, 3, 4, 5))
        }
        """
        try await assertEqualAsync(try await run(src), "25\n")
    }

    // MARK: - 4. Clarifications A1, A3, A4

    func testA1EvaluationOrderExplicitBeforeDefaults() async throws {
        let src = """
        open std.collections

        var trace: Array<Int> := []

        @sideEffects(Globals.Read, Globals.Write)
        fn logVal(tag: Int) -> Int {
            trace.add(tag)
            return tag
        }

        @sideEffects(Globals.Read, Globals.Write)
        fn sink(
            a: Int := logVal(1),
            b: Int,
            c: Int := logVal(3),
            d: Int
        ) -> Int {
            return a + b + c + d
        }

        fn main() {
            let s := sink(b: logVal(2), d: logVal(4))
            println(s)
            println(trace[0])
            println(trace[1])
            println(trace[2])
            println(trace[3])
        }
        """
        try await assertEqualAsync(try await run(src), "10\n2\n4\n1\n3\n")
    }

    func testA3AllowedWhereScopingForDefaults() async throws {
        let src = """
        object Vault {
            private var secret: Int

            public fn init(secret: Int) {
                self.secret := secret
            }

            isolated fn internalAdd(x: Int, pad: Int := isolatedPad) -> Int {
                return self.secret + x + pad
            }

            public fn run(x: Int) -> Int {
                return self.internalAdd(x)
            }
        } where {
            let isolatedPad := 100
        }

        fn outer(x: Int) -> Int {
            return a(x)
        } where {
            let sharedBias := 7
            fn a(x: Int, b: Int := sharedBias) -> Int { return x + b }
        }

        fn main() {
            let v := Vault(5)
            println(v.run(3))
            println(outer(2))
        }
        """
        try await assertEqualAsync(try await run(src), "108\n9\n")
    }

    func testA4StrictnessMissingSideEffectsIncludesDefaultExprEffects() async throws {
        let src = """
        @strictness(moderate)

        open std.time

        fn f(ts: Int := unixTimestampMs()) -> Bool {
            return ts > 0
        }

        fn main() {
            println(f())
        }
        """
        let (out, warnings) = try await runWithWarnings(src, strictness: .moderate)
        XCTAssertEqual(out, "true\n")
        XCTAssertTrue(
            warnings.contains { $0.description.contains("[missingSideEffects]") && $0.description.contains("Time") },
            "Expected [missingSideEffects] warning mentioning Time, got: \(warnings)"
        )
    }

    // MARK: - 5. Must Reject (Exact Error Kind & SourceSpan)

    func testRejectPositionalAfterLabeled() async {
        await assertCompileError("""
        fn f(a: Int, b: Int, c: Int) -> Int { return a + b + c }
        fn main() {
            println(f(a: 1, 2, 3))
        }
        """, expected: .positionalArgumentAfterLabeled(previousLabel: "a", expectedParam: "b"), expectedLine: 3)
    }

    func testRejectOutOfOrderAndDuplicateLabels() async {
        await assertCompileError("""
        fn f(a: Int, b: Int) -> Int { return a - b }
        fn main() {
            println(f(b: 2, a: 1))
        }
        """, expected: .outOfOrderArgumentLabel(label: "a", expectedBefore: "b"), expectedLine: 3)

        await assertCompileError("""
        fn f(a: Int, b: Int) -> Int { return a + b }
        fn main() {
            println(f(a: 1, a: 2))
        }
        """, expected: .duplicateCallArgumentLabel(callable: "f", label: "a"), expectedLine: 3)
    }

    func testRejectDefaultedParamPassedPositionallyIncludingForwardPipe() async {
        await assertCompileError("""
        fn f(a: Int, b: Int := 2) -> Int { return a + b }
        fn main() {
            println(f(1, 3))
        }
        """, expected: .defaultedParameterPassedPositionally(param: "b"), expectedLine: 3)

        await assertCompileError("""
        fn greet(name: String := "world") -> String { return name }
        fn main() {
            println("Alice" |> greet())
        }
        """, expected: .defaultedParameterPassedPositionally(param: "name"), expectedLine: 3)
    }

    func testRejectUnknownLabelAndMissingRequiredArg() async {
        await assertCompileError("""
        fn f(a: Int, b: Int := 2) -> Int { return a + b }
        fn main() {
            println(f(a: 1, bogus: 3))
        }
        """, expected: .unknownArgumentLabel(callable: "f", label: "bogus"), expectedLine: 3)

        await assertCompileError("""
        fn f(a: Int := 1, b: Int) -> Int { return a + b }
        fn main() {
            println(f(a: 5))
        }
        """, expected: .missingRequiredArgument(param: "b", callable: "f"))
    }

    func testRejectLabeledArgOnFunctionValueAndClosure() async {
        await assertCompileError("""
        fn f(a: Int, b: Int) -> Int { return a + b }
        fn main() {
            let fnVal := f
            println(fnVal(a: 1, b: 2))
        }
        """, expected: .labeledArgumentOnFunctionValue(functionType: "(Int64, Int64) -> Int64", label: "a"), expectedLine: 4)

        await assertCompileError("""
        fn main() {
            let c := fn (a: Int) -> Int { return a + 1 }
            println(c(a: 5))
        }
        """, expected: .labeledArgumentOnFunctionValue(functionType: "(Int64) -> Int64", label: "a"), expectedLine: 3)
    }

    func testRejectDisallowedDefaultPositions() async {
        // Closure
        await assertCompileError("""
        fn main() {
            let c := fn (a: Int := 1) -> Int { return a }
            println(c(2))
        }
        """, expected: .disallowedDefaultParameter(context: "closures", param: "a"), expectedLine: 2)

        // Function type
        await assertCompileError("""
        fn apply(f: (Int := 1) -> Int) -> Int { return f(2) }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "function types", param: ""), expectedLine: 1)

        // Typespec requirement
        await assertCompileError("""
        typespec S = object {
            fn foo(x: Int := 0) -> Int
        }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "typespec requirements", param: "x"), expectedLine: 2)

        // Operator
        await assertCompileError("""
        object Box {
            public let v: Int
            public operator +(a: Box, b: Box := Box(v: 0)) -> Box { return Box(v: a.v + b.v) }
        }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "operators", param: "b"), expectedLine: 3)

        // deinit cannot take parameters / defaults
        do {
            _ = try parseLila(source: """
            object Res {
                deinit(x: Int := 0) { }
            }
            fn main() { }
            """)
            XCTFail("Expected parse error for deinit with defaulted parameter")
        } catch is LilaParseError {
            // Expected
        } catch {
            XCTFail("Expected LilaParseError, got \(error)")
        }

        // Entry fn main
        await assertCompileError("""
        fn main(x: Int := 0) {
            println(x)
        }
        """, expected: .disallowedDefaultParameter(context: "fn main", param: "x"))

        // mut T parameter
        await assertCompileError("""
        fn f(x: mut Int := 0) { }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "mut parameters", param: "x"), expectedLine: 1)

        // mut T type alias parameter
        await assertCompileError("""
        alias MutInt = mut Int
        fn f(x: MutInt := 0) { }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "mut parameters", param: "x"))

        // take comptime parameter
        await assertCompileError("""
        fn run(take comptime job: single const ptr Invocation<Int> := 0) { }
        fn main() { }
        """, expected: .disallowedDefaultParameter(context: "take comptime parameters", param: "job"), expectedLine: 1)

        // Untyped where parameter
        await assertCompileError("""
        fn outer(x: Int) -> Int {
            return helper(x)
        } where {
            fn helper(a, b := 1) -> Int { return a + b }
        }
        fn main() { println(outer(1)) }
        """, expected: .disallowedDefaultParameter(context: "untyped where parameters", param: "b"), expectedLine: 4)
    }

    func testRejectConformingMethodWithExtraDefaultedParam() async {
        await assertCompileErrorKind("""
        typespec Worker = object {
            fn run(x: Int) -> Int
        }

        object BadWorker implements Worker {
            public fn run(x: Int, extra: Int := 0) -> Int { return x + extra }
        }

        fn main() { }
        """) { err in
            guard case .conformanceViolation(let type, let spec, let reason) = err.kind else {
                XCTFail("Expected conformanceViolation, got \(err)")
                return
            }
            XCTAssertEqual(type, "BadWorker")
            XCTAssertEqual(spec, "Worker")
            XCTAssertTrue(reason.contains("expects 1 parameter(s), found 2"), "Unexpected reason: \(reason)")
        }
    }

    func testRejectDefaultReferencingParamOrSelf() async {
        await assertCompileError("""
        fn f(a: Int, b: Int := a) -> Int { return a + b }
        fn main() { println(f(1)) }
        """, expected: .defaultValueReferencesParamOrSelf(param: "b", referenced: "a"))

        await assertCompileError("""
        object Box {
            public let x: Int
            public fn get(fallback: Int := self.x) -> Int { return fallback }
        }
        fn main() { }
        """, expected: .defaultValueReferencesParamOrSelf(param: "fallback", referenced: "self"))
    }

    func testRejectDefaultExceedingCalleeDeclaredSideEffects() async {
        await assertCompileErrorKind("""
        open std.time

        @sideEffects(Pure)
        fn badPure(ts: Int := unixTimestampMs()) -> Int {
            return ts
        }

        fn main() { println(badPure()) }
        """) { err in
            guard case .pureViolation = err.kind else {
                XCTFail("Expected pureViolation, got \(err)")
                return
            }
        }
    }

    func testRejectOmittedDefaultViolatingPureReadCondition() async {
        await assertCompileErrorKind("""
        var counter := 0

        @sideEffects(Globals.Read, Globals.Write)
        fn bump() -> Int {
            counter := counter + 1
            return counter
        }

        @sideEffects(Globals.Read, Globals.Write)
        fn check(flag: Int := bump()) -> Bool {
            return flag > 0
        }

        fn main() {
            if check() {
                println("yes")
            }
        }
        """) { err in
            guard case .pureReadConditionViolation = err.kind else {
                XCTFail("Expected pureReadConditionViolation, got \(err)")
                return
            }
        }
    }

    func testRejectNonImmortalLocalDefault() async {
        await assertCompileErrorKind("""
        fn getTmp() -> Int { return 42 }

        fn readView(v: view Int := getTmp()) -> Int {
            return v
        }

        fn main() { println(readView()) }
        """) { err in
            guard case .pointerError = err.kind else {
                XCTFail("Expected pointerError, got \(err)")
                return
            }
        }
    }

    func testRejectA3DisallowedWhereScopingForDefaults() async {
        // Function header default referencing own trailing `where` block
        await assertCompileErrorKind("""
        fn f(x: Int := hidden) -> Int {
            return x
        } where {
            let hidden := 42
        }

        fn main() { println(f()) }
        """) { err in
            guard case .undefinedVariable = err.kind else {
                XCTFail("Expected undefinedVariable, got \(err)")
                return
            }
        }

        // Public object method default referencing object `where` block
        await assertCompileErrorKind("""
        object Vault {
            public let n: Int
            public fn get(pad: Int := isolatedPad) -> Int { return self.n + pad }
        } where {
            let isolatedPad := 10
        }

        fn main() { }
        """) { err in
            guard case .undefinedVariable = err.kind else {
                XCTFail("Expected undefinedVariable, got \(err)")
                return
            }
        }
    }
}
