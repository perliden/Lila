import XCTest
@testable import LilaCompiler

final class LilaLanguageImprovementsTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runFiles(_ files: [(String, String)]) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(files: files.map { LilaSourceFile(name: $0.0, source: $0.1) })
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: ((LilaCompileError) -> Void)? = nil
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check?(compileError)
        }
    }

    private func assertCompileErrorFiles(
        _ files: [(String, String)],
        file: StaticString = #filePath,
        line: UInt = #line,
        check: ((LilaCompileError) -> Void)? = nil
    ) async {
        await assertThrowsAsync(try await runFiles(files), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check?(compileError)
        }
    }

    // MARK: - 1. `else if` Syntax

    func testElseIfChainsScopingDefiniteReturnAndInit() async throws {
        let source = """
        fn classify(n: Int) -> String {
            if n < 0 {
                let tag := "negative"
                return tag
            } else if n == 0 {
                let tag := "zero"
                return tag
            } else if n < 10 {
                let tag := "small"
                return tag
            } else {
                let tag := "large"
                return tag
            }
        }

        object Tier {
            public let label: String
            public fn init(score: Int) {
                if score >= 90 {
                    self.label := "A"
                } else if score >= 75 {
                    self.label := "B"
                } else {
                    self.label := "C"
                }
            }
        }

        fn main() {
            println(classify(-3))
            println(classify(0))
            println(classify(5))
            println(classify(42))
            println(Tier(score: 95).label)
            println(Tier(score: 80).label)
            println(Tier(score: 60).label)
        }
        """
        try await assertEqualAsync(try await run(source), "negative\nzero\nsmall\nlarge\nA\nB\nC\n")

        assertParseError("fn f(x: Bool) {\nif x {\n}\nelse if x {\n}\n}", messageContaining: "'else' must follow the closing '}' of an 'if' block on the same line", expectedLine: 4, expectedColumn: 1, file: #filePath, line: #line)
        assertParseError("fn f(x: Bool) {\nif x {\n} else\nif x {\n}\n}", messageContaining: "expected '{'", expectedLine: 3, expectedColumn: 7, file: #filePath, line: #line)
    }

    // MARK: - 2. Compile-Time Definite-Return Analysis

    func testDefiniteReturnAnalysisSuccessPaths() async throws {
        let source = """
        fn absVal(x: Int) -> Int {
            if x >= 0 {
                return x
            } else {
                return -x
            }
        }

        fn unwrapOrPanic(opt: Optional<Int>) -> Int {
            match opt {
                Some(v) => { return v }
                None => { panic("missing") }
            }
        }

        fn loopReturn(limit: Int) -> Int {
            var i := 0
            while true {
                if i == limit {
                    return i
                }
                i := i + 1
            }
        }

        fn genericChecked<T>(opt: Optional<T>, fallback: T) -> T {
            match opt {
                Some(v) => { return v }
                None => { return fallback }
            }
        }

        object Box {
            private let v: Int
            public fn init(v: Int) { self.v := v }
            public fn getOrZero(flag: Bool) -> Int {
                if flag {
                    return self.v
                }
                return 0
            }
            public operator +(a: Self, b: Self) -> Self {
                return Box(v: a.v + b.v)
            }
        }

        fn runClosure(c: view @sideEffects(Pure) (Int) -> Int) -> Int = c(4)

        fn main() {
            let f := @sideEffects(Pure) fn(x: Int) -> Int {
                if x > 0 { return x } else { return 0 }
            }
            println(absVal(-7))
            println(unwrapOrPanic(Some(9)))
            println(loopReturn(3))
            println(genericChecked(None, 11))
            println((Box(10) + Box(20)).getOrZero(true))
            println(f(-1))
            println(runClosure(fn(x: Int) {
                if x > 0 { return x * 2 } else { return 0 }
            }))
        }
        """
        try await assertEqualAsync(try await run(source), "7\n9\n3\n11\n30\n0\n8\n")
    }

    func testDefiniteReturnAnalysisRejectsMissingReturns() async throws {
        let missingInFn = """
        fn f(x: Bool) -> Int {
            if x { return 1 }
        }
        fn main() {}
        """
        await assertCompileError(missingInFn) { err in
            XCTAssertEqual(err, .missingReturn(function: "f", expectedReturnType: "Int64"))
        }

        let missingInGeneric = """
        fn g<T>(x: Optional<T>) -> T {
            match x {
                Some(v) => { return v }
                None => {}
            }
        }
        fn main() {}
        """
        await assertCompileError(missingInGeneric) { err in
            guard case .missingReturn = err.kind else {
                XCTFail("expected missingReturn, got \(err)")
                return
            }
        }

        let missingInWhileWithBreak = """
        fn h(flag: Bool) -> Int {
            while true {
                if flag { break }
                return 1
            }
        }
        fn main() {}
        """
        await assertCompileError(missingInWhileWithBreak) { err in
            XCTAssertEqual(err, .missingReturn(function: "h", expectedReturnType: "Int64"))
        }

        let missingInObjectMethod = """
        object Counter {
            public fn val(flag: Bool) -> Int {
                if flag { return 1 }
            }
        }
        fn main() {}
        """
        await assertCompileError(missingInObjectMethod) { err in
            guard case .missingReturn = err.kind else {
                XCTFail("expected missingReturn, got \(err)")
                return
            }
        }

        let missingInClosure = """
        fn main() {
            let f := @sideEffects(Pure) fn(flag: Bool) -> Int {
                if flag { return 1 }
            }
        }
        """
        await assertCompileError(missingInClosure) { err in
            guard case .missingReturn = err.kind else {
                XCTFail("expected missingReturn, got \(err)")
                return
            }
        }

        let shadowedPanicDoesNotDiverge = """
        fn panic(msg: String) -> Void {}
        fn bad(flag: Bool) -> Int {
            if flag { return 1 } else { panic("not std.assert.panic") }
        }
        fn main() {}
        """
        await assertCompileError(shadowedPanicDoesNotDiverge) { err in
            XCTAssertEqual(err, .missingReturn(function: "bad", expectedReturnType: "Int64"))
        }
    }

    // MARK: - 3. `match` Expressions, Pattern Guards & Literal Subpatterns

    func testMatchStatementsPatternGuardsAndLiteralSubpatterns() async throws {
        let source = """
        union Eval =
            | Num(n: Int)
            | Flag(b: Bool)
            | Text(s: String)
            | Pair(a: Int, b: Int)

        fn score(e: Eval) -> Int {
            match e {
                Num(0) => return 100
                Num(n) if n > 10 => return n * 2
                Num(n) => return n
                Flag(true) => return 1
                Flag(false) => return 0
                Text("vip") => return 999
                Text(_) => return 10
                Pair(a, b) if a == b => return a * 10
                Pair(a, b) => return a + b
            }
        }

        @sideEffects(Pure)
        fn comptimeScore(x: Int) -> Int {
            match Some(x) {
                Some(0) => return 42
                Some(n) if n < 0 => {
                    let negated := -n
                    return negated + 1
                }
                Some(n) => return n
                None => panic("never")
            }
        }

        fn withWhereAndClosure(opt: Optional<Int>) -> Int {
            let fnMatch := @sideEffects(Pure) fn(o: Optional<Int>) -> Int {
                match o {
                    Some(x) => return x + 1
                    None => return 0
                }
            }
            return helper(opt) + fnMatch(opt)
        } where {
            fn helper(o: Optional<Int>) -> Int {
                var res := 0
                match o {
                    Some(v) if v > 5 => res := v
                    Some(_) => res := 5
                    None => res := 0
                }
                return res
            }
        }

        comptime {
            let c1 := comptimeScore(-4)
            let c2 := comptimeScore(0)
            assertEq(c1, 5)
            assertEq(c2, 42)
        }

        fn main() {
            println(score(Num(0)))
            println(score(Num(15)))
            println(score(Num(3)))
            println(score(Flag(true)))
            println(score(Flag(false)))
            println(score(Text("vip")))
            println(score(Text("other")))
            println(score(Pair(4, 4)))
            println(score(Pair(3, 5)))
            println(withWhereAndClosure(Some(8)))
            println(withWhereAndClosure(None))
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "100\n30\n3\n1\n0\n999\n10\n40\n8\n17\n0\n"
        )
    }

    func testMatchGuardAndLiteralSubpatternErrors() async throws {
        let guardedNotExhaustive = """
        fn f(o: Optional<Int>) -> Int {
            match o {
                Some(x) if x > 0 => return x
                None => return 0
            }
        }
        fn main() {}
        """
        await assertCompileError(guardedNotExhaustive) { err in
            guard case .nonExhaustiveMatch = err.kind else {
                XCTFail("expected nonExhaustiveMatch, got \(err)")
                return
            }
        }

        let boolNotExhaustive = """
        union Wrap = | B(v: Bool)
        fn f(w: Wrap) -> Int {
            match w {
                B(true) => return 1
            }
        }
        fn main() {}
        """
        await assertCompileError(boolNotExhaustive) { err in
            guard case .nonExhaustiveMatch = err.kind else {
                XCTFail("expected nonExhaustiveMatch, got \(err)")
                return
            }
        }

        let duplicateLiteralArm = """
        fn f(o: Optional<Int>) -> Int {
            match o {
                Some(0) => return 1
                Some(0) => return 2
                Some(_) => return 3
                None => return 4
            }
        }
        fn main() {}
        """
        await assertCompileError(duplicateLiteralArm) { err in
            guard case .unreachableMatchArm = err.kind else {
                XCTFail("expected unreachableMatchArm, got \(err)")
                return
            }
        }

        let nonBoolGuard = """
        fn f(o: Optional<Int>) -> Int {
            match o {
                Some(x) if x => return x
                None => return 0
            }
        }
        fn main() {}
        """
        await assertCompileError(nonBoolGuard) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        }

        let takeInGuardRejected = """
        object Data { public let v: Int }
        fn consume(take p: single const ptr Data) -> Bool = p.v > 0
        fn main() {
            var p: single const ptr Data := Data(v: 1)
            let o := Some(4)
            var x := 0
            match o {
                Some(_) if consume(take p) => x := 1
                _ => x := 0
            }
            println(x)
        }
        """
        await assertCompileError(takeInGuardRejected) { err in
            guard case .pureReadConditionViolation(let msg) = err.kind else {
                XCTFail("expected pureReadConditionViolation for take inside match guard, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("'take'") && msg.contains("match"), "Unexpected message: \(msg)")
        }
    }

    // MARK: - 4. `union` Methods, Operators & Built-In `Optional`/`Result` Methods

    func testUnionMethodsOperatorsAndBuiltInMethods() async throws {
        let source = """
        typespec Describable = object {
            type Tag
            @sideEffects(Contained)
            fn tag() -> Tag
            @sideEffects(Contained)
            fn describe() -> String
        }

        @sideEffects(Contained)
        union Expr<T> implements Describable =
            | Lit(v: T)
            | Pair(a: T, b: T) {
            type Tag = String

            private fn prefix() -> String = "Expr"

            public fn tag() -> String = self.prefix()

            public fn describe() -> String {
                match self {
                    Lit(_) => return self.prefix() ++ ".Lit"
                    Pair(_, _) => return self.prefix() ++ ".Pair"
                }
            }
        }

        union Vec2U =
            | V(x: Int, y: Int) {
            public operator +(lhs: Self, rhs: Self) -> Self {
                match lhs {
                    V(lx, ly) => {
                        match rhs {
                            V(rx, ry) => { return V(lx + rx, ly + ry) }
                        }
                    }
                }
            }

            public operator -(v: Self) -> Self {
                match v {
                    V(x, y) => { return V(-x, -y) }
                }
            }

            public operator ==(lhs: Self, rhs: Self) -> Bool {
                match lhs {
                    V(lx, ly) => {
                        match rhs {
                            V(rx, ry) => { return lx == rx and ly == ry }
                        }
                    }
                }
            }
        }

        fn idTag<D: Describable>(d: D) -> D.Tag = d.tag()

        @sideEffects(IO.Console, Blocking)
        fn printDesc<D: Describable>(d: D) {
            println(d.describe())
        }

        fn voidRes(ok: Bool) -> Result<Void, String> {
            if ok { return Ok() } else { return Err("fail") }
        }

        comptime {
            let e := Expr<Int>.Lit(1)
            assertEq(e.describe(), "Expr.Lit")
            assertEq(Some(10).unwrapOr(0), 10)
        }

        fn main() {
            print(idTag(Expr<Int>.Lit(5)))
            print(":")
            printDesc(Expr<Int>.Lit(5))
            print(idTag(Expr<Int>.Pair(1, 2)))
            print(":")
            printDesc(Expr<Int>.Pair(1, 2))
            let a := V(1, 2)
            let b := V(3, 4)
            let c := a + (-b)
            println(c == V(-2, -2))

            let optSome: Optional<Int> := Some(25)
            let optNone: Optional<Int> := None
            println(optSome.isSome())
            println(optNone.isNone())
            println(optSome.unwrapOr(0))
            println(optNone.unwrapOr(7))
            println(optNone.unwrapOrElse(@sideEffects(Pure) fn() -> Int = 99))
            println(optSome.expect("present"))
            println(optNone.orElse(@sideEffects(Pure) fn() -> Optional<Int> = Some(12)).unwrapOr(0))
            println(optSome.filter(@sideEffects(Pure) fn(x: Int) -> Bool = x > 30).isNone())

            let rOk: Result<Int, String> := Ok(88)
            let rErr: Result<Int, String> := Err("oops")
            println(rOk.isOk())
            println(rErr.isErr())
            println(rOk.unwrapOr(0))
            println(rErr.unwrapOr(5))
            println(rErr.unwrapOrElse(@sideEffects(Pure) fn(e: String) -> Int = 44))
            println(rOk.expect("ok"))
            println(rOk.ok().unwrapOr(0))
            println(rErr.err().unwrapOr("none"))
            let rv := voidRes(false)
            println(rv.isErr())
            println(rv.err().unwrapOr("none"))
        }
        """
        let expected = """
        Expr:Expr.Lit
        Expr:Expr.Pair
        true
        true
        true
        25
        7
        99
        25
        12
        true
        true
        true
        88
        5
        44
        88
        88
        oops
        true
        fail
        """ + "\n"
        try await assertEqualAsync(try await run(source), expected.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
    }

    func testUnionInvalidMemberDeclarationsRejected() async throws {
        assertParseError("union U = | A { public mutating fn m() {} }", messageContaining: "mutating methods are not supported on unions; union methods are read-only", expectedLine: 1, expectedColumn: 24, file: #filePath, line: #line)
        assertParseError("union U = | A { private let x: Int := 1 }", messageContaining: "stored fields are not supported on unions; attach fields to variants instead", expectedLine: 1, expectedColumn: 17, file: #filePath, line: #line)
        assertParseError("union U = | A { public fn init() {} }", messageContaining: "'init' is not supported on unions; construct variants directly", expectedLine: 1, expectedColumn: 27, file: #filePath, line: #line)
        assertParseError("union U = | A { deinit {} }", messageContaining: "'deinit' is not supported on unions", expectedLine: 1, expectedColumn: 17, file: #filePath, line: #line)
        assertParseError("union U = | A { public fn A() -> Int = 1 }", messageContaining: "method 'A' in union 'U' conflicts with variant 'A'", expectedLine: 1, expectedColumn: 27, file: #filePath, line: #line)
        assertParseError("union U = | A { isolated fn f() {} }", messageContaining: "'isolated' is not supported on union members", expectedLine: 1, expectedColumn: 17, file: #filePath, line: #line)
    }

    // MARK: - 5. Generic Function Aliases

    func testGenericFunctionAliasesAllFormsAndFirstClass() async throws {
        let mod = ("util.lila", """
        module util

        public struct Pair<A, B> {
            first: A
            second: B
        }

        /// Generic identity.
        @sideEffects(Pure)
        public fn id<T>(x: T) -> T = x

        /// Makes a pair.
        public fn makePair<A, B>(a: A, b: B) -> Pair<A, B> = Pair<A, B>(a, b)

        /// Adds two numbers.
        public fn addNum<T: Number>(a: T, b: T) -> T = a + b

        /// Applies compile-time function twice.
        public fn applyTwice<T, comptime f: @sideEffects(Pure) (T) -> T>(x: T) -> T = f(f(x))

        /// Public generic alias.
        public alias pubId<T> = id<T>
        """)
        let main = ("main.lila", """
        alias bareId = util.id
        alias myId<T> = util.id<T>
        alias flipPair<B, A> = util.makePair<A, B>
        alias dupPair<T> = util.makePair<T, T>
        alias partialIntPair<U> = util.makePair<Int, U>
        alias intId = util.id<Int>
        alias chainedIntId = myId<Int>
        alias myNum<T> = util.addNum<T>

        @sideEffects(Pure)
        fn inc<T: Integer>(x: T) -> T = x + 1
        alias incInt = inc<Int>
        alias applyInc<T> = util.applyTwice<T, incInt>

        @sideEffects(Pure)
        fn doubleInt(x: Int) -> Int = x * 2

        @sideEffects(Pure)
        fn runTask(x: Int) -> Int = x + 5

        alias taskAlias<T> = util.id<T>

        fn main() {
            println(bareId(1))
            println(myId(2))
            println(myId<Int32>(Int32(3)))
            let p1 := flipPair("right", 10)
            println(p1.first)
            println(p1.second)
            let p2 := dupPair(7, 7)
            println(p2.first + p2.second)
            let p3 := partialIntPair(99, "ok")
            println(p3.second)
            println(intId(12))
            println(chainedIntId(13))
            println(myNum(20, 22))
            println(applyInc(5))
            println(util.applyTwice<Int, doubleInt>(3))
            println(util.pubId(55))

            // First-class function values
            let fnRef1 := intId
            let fnRef2: @sideEffects(Pure) (Int) -> Int := myId
            println(fnRef1(100))
            println(fnRef2(101))

            // Invocation
            let inv := invocation taskAlias(66)
            println(execute(take inv))

            // Local & where generic function aliases
            alias localInt = myId<Int>
            println(helper(4) + localInt(1))
        } where {
            alias wId<T> = util.id<T>
            fn helper(v: Int) -> Int = wId(v) * 2
        }
        """)
        try await assertEqualAsync(
            try await runFiles([mod, main]),
            "1\n2\n3\nright\n10\n14\nok\n12\n13\n42\n7\n12\n55\n100\n101\n66\n9\n"
        )
    }

    func testGenericFunctionAliasErrors() async throws {
        let declTimeConstraintViolation = """
        fn addNum<T: Number>(a: T, b: T) -> T = a + b
        alias badNum = addNum<String>
        fn main() {}
        """
        await assertCompileError(declTimeConstraintViolation) { err in
            guard case .constraintNotSatisfied = err.kind else {
                XCTFail("expected constraintNotSatisfied, got \(err)")
                return
            }
        }

        let callSiteConstraintViolation = """
        fn addNum<T: Number>(a: T, b: T) -> T = a + b
        alias anyAdd<T> = addNum<T>
        fn main() {
            println(anyAdd("a", "b"))
        }
        """
        await assertCompileError(callSiteConstraintViolation) { err in
            guard case .constraintNotSatisfied = err.kind else {
                XCTFail("expected constraintNotSatisfied, got \(err)")
                return
            }
        }

        let arityMismatch = """
        fn pair<A, B>(a: A, b: B) -> A = a
        alias badPair<T> = pair<T>
        fn main() {}
        """
        await assertCompileError(arityMismatch) { err in
            guard case .genericArgumentCountMismatch = err.kind else {
                XCTFail("expected genericArgumentCountMismatch, got \(err)")
                return
            }
        }

        let circularAlias = """
        alias a<T> = b<T>
        alias b<T> = a<T>
        fn main() {}
        """
        await assertCompileError(circularAlias) { err in
            guard case .circularAlias = err.kind else {
                XCTFail("expected circularAlias, got \(err)")
                return
            }
        }

        let modLeak = ("secret.lila", """
        module secret
        fn hidden<T>(x: T) -> T = x
        /// Leaked public alias.
        public alias leaked<T> = hidden<T>
        """)
        let user = ("main.lila", """
        fn main() {}
        """)
        await assertCompileErrorFiles([modLeak, user]) { err in
            guard case .publicSignatureExposesLessVisibleType = err.kind else {
                XCTFail("expected publicSignatureExposesLessVisibleType, got \(err)")
                return
            }
        }
    }

    // MARK: - 6. `print` and `println` as Regular Functions

    func testPrintAndPrintlnAsRegularFunctions() async throws {
        let source = """
        alias printStr = std.io.println<String>

        @sideEffects(IO.Console, Blocking)
        fn callLogger(f: @sideEffects(IO.Console, Blocking) (String) -> Void, msg: String) {
            f(msg)
        }

        fn shadowedByParam(println: Int) -> Int = println + 1

        fn main() {
            std.io.print("hi ")
            std.io.println(123)
            std.prelude.println("prelude")
            printStr("aliased")
            let logger: @sideEffects(IO.Console, Blocking) (String) -> Void := println
            logger("first-class")
            callLogger(println, "higher-order")
            let p := shadowedByParam(41)
            std.io.println(p)

            // Shadowed by local variable & inner scope fn
            if true {
                @sideEffects(IO.Console, Blocking)
                fn println(x: String) {
                    std.io.println("shadowed-fn:" ++ x)
                }
                println("ok")
            }
            let print := "variable-named-print"
            std.io.println(print)
        }
        """
        try await assertEqualAsync(
            try await run(source),
            "hi 123\nprelude\naliased\nfirst-class\nhigher-order\n42\nshadowed-fn:ok\nvariable-named-print\n"
        )
    }

    func testPrintAndPrintlnEffectAndPrintableRestrictions() async throws {
        let pureCallsPrintln = """
        @sideEffects(Pure)
        fn bad() {
            println("no io")
        }
        fn main() {}
        """
        await assertCompileError(pureCallsPrintln)

        let comptimeCallsPrintln = """
        comptime {
            println("no comptime io")
        }
        fn main() {}
        """
        await assertCompileError(comptimeCallsPrintln)

        let printFunctionValue = """
        fn foo() {}
        fn main() {
            println(foo)
        }
        """
        await assertCompileError(printFunctionValue) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "printable value", actual: "() -> Void"))
        }

        let printViewToFunction = """
        @sideEffects(IO.Console, Blocking)
        fn applyAndFail(f: view (Int) -> Int) {
            println(f)
        }
        fn idInt(x: Int) -> Int = x
        fn main() {
            applyAndFail(idInt)
        }
        """
        await assertCompileError(printViewToFunction) { err in
            guard case .typeMismatch(expected: "printable value", _) = err.kind else {
                XCTFail("expected printable value error, got \(err)")
                return
            }
        }
    }

    // MARK: - 7. Statement-Only `match` Parse Rejections & Acceptance Coverage

    func testMatchRejectedInExpressionPositions() throws {
        let cases: [(name: String, source: String)] = [
            ("let initializer", """
            fn f(opt: Optional<Int>) -> Int {
                let x := match opt {
                    Some(v) => v
                    None => 0
                }
                return x
            }
            """),
            ("var initializer", """
            fn f(opt: Optional<Int>) -> Int {
                var x := match opt {
                    Some(v) => v
                    None => 0
                }
                return x
            }
            """),
            ("return expression", """
            fn f(opt: Optional<Int>) -> Int {
                return match opt {
                    Some(v) => v
                    None => 0
                }
            }
            """),
            ("expression-bodied function", """
            fn f(x: Optional<Int>) -> Int = match x {
                Some(v) => v
                None => 0
            }
            """),
            ("assignment rhs", """
            fn f(opt: Optional<Int>) -> Int {
                var x := 0
                x := match opt {
                    Some(v) => v
                    None => 0
                }
                return x
            }
            """),
            ("call argument", """
            fn foo(v: Int) {}
            fn f(opt: Optional<Int>) {
                foo(match opt {
                    Some(v) => v
                    None => 0
                })
            }
            """),
        ]

        let expectedPositions: [(line: Int, column: Int)] = [
            (line: 2, column: 14),
            (line: 2, column: 14),
            (line: 2, column: 12),
            (line: 1, column: 33),
            (line: 3, column: 10),
            (line: 3, column: 9),
        ]
        for ((name, source), position) in zip(cases, expectedPositions) {
            assertParseError(
                source,
                messageContaining: "'match' is a statement in LILA and cannot be used as an expression",
                expectedLine: position.line,
                expectedColumn: position.column,
                file: #filePath,
                line: #line
            )
            _ = name
        }
    }

    func testStatementMatchArmsDefiniteReturnLoopsAndOwnership() async throws {
        let source = """
        open std.convert { intToString }

        struct DropItem {
            id: Int
            deinit {
                println("drop:" ++ intToString(id))
            }
        }

        @sideEffects(Contained)
        fn makeDropOpt(id: Int) -> Optional<single mut ptr DropItem> {
            return Some(DropItem(id: id))
        }

        fn bracedAndSingleStmtReturn(opt: Optional<Int>) -> Int {
            match opt {
                Some(v) if v > 10 => {
                    return v + 1
                }
                Some(v) => return v
                None => return -1
            }
        }

        @sideEffects(IO, Blocking)
        fn commaSeparatedVoidReturn(opt: Optional<Int>) {
            match opt {
                Some(_) => return,
                None => println("none")
            }
        }

        fn nestedUnbracedMatchAndIf(res: Result<Optional<Int>, String>) -> Int {
            match res {
                Ok(opt) => match opt {
                    Some(v) => if v > 0 {
                        return dbl(v) where @sideEffects(Pure) fn dbl(n: Int) -> Int = n * 2
                    } else {
                        return 0
                    }
                    None => return -2
                }
                Err(_) => return -3
            }
        }

        fn singleStmtLocalDeclAndOuterVar(opt: Optional<Int>) -> Int {
            var acc := 10
            match opt {
                Some(v) => let unused := v + 1
                None => {}
            }
            match opt {
                Some(v) => acc := acc + v
                None => acc := acc - 1
            }
            return acc
        }

        @sideEffects(IO, Blocking)
        fn divergeViaPanicOrLoop(mode: Int, opt: Optional<Int>) -> Int {
            match opt {
                Some(v) => return v
                None => {
                    if mode == 0 {
                        panic("empty")
                    }
                    while true {}
                }
            }
        }

        @sideEffects(IO, Blocking)
        fn loopBreakContinueInMatch() -> Int {
            var sum := 0
            var i := 0
            while i < 6 {
                i := i + 1
                var cur: Optional<Int> := Some(i)
                if i == 3 {
                    cur := Some(0)
                } else if i == 5 {
                    cur := None
                }
                match cur {
                    Some(0) => continue
                    Some(v) => sum := sum + v
                    None => break
                }
            }
            for j in 1..4 {
                var tag: Optional<Int> := Some(j)
                if j == 2 {
                    tag := None
                }
                match tag {
                    Some(v) => sum := sum + v
                    None => continue
                }
            }
            return sum
        }

        @sideEffects(IO, Blocking)
        fn ownershipAndNonCopyableIsSome() {
            var slot: Optional<single mut ptr DropItem> := Some(DropItem(id: 7))
            // Read-only borrow match
            match slot {
                Some(item) => println("borrow:" ++ intToString(item.id))
                None => println("empty")
            }
            println(slot.isSome())
            // Consuming match
            match take slot {
                Some(item) => println("owned:" ++ intToString(item.id))
                None => println("empty")
            }
            println(slot.isNone())
            // Rvalue non-copyable Optional.isSome() drops temporary payload cleanly
            println(makeDropOpt(9).isSome())
            println(makeDropOpt(10).isNone())
            println("after-rvalue-checks")
        }

        @sideEffects(IO, Blocking)
        fn panicArmStmt(opt: Optional<Int>) -> Int {
            match opt {
                Some(v) => return v
                None => panic("empty")
            }
        }

        fn main() {
            println(bracedAndSingleStmtReturn(Some(15)))
            println(bracedAndSingleStmtReturn(Some(4)))
            println(bracedAndSingleStmtReturn(None))
            commaSeparatedVoidReturn(Some(1))
            commaSeparatedVoidReturn(None)
            println(nestedUnbracedMatchAndIf(Ok(Some(5))))
            println(nestedUnbracedMatchAndIf(Ok(Some(-1))))
            println(nestedUnbracedMatchAndIf(Ok(None)))
            println(nestedUnbracedMatchAndIf(Err("x")))
            println(singleStmtLocalDeclAndOuterVar(Some(7)))
            println(singleStmtLocalDeclAndOuterVar(None))
            println(divergeViaPanicOrLoop(0, Some(99)))
            println(panicArmStmt(Some(42)))
            println(loopBreakContinueInMatch())
            ownershipAndNonCopyableIsSome()
        }
        """
        let expected = """
        16
        4
        -1
        none
        10
        0
        -2
        -3
        17
        9
        99
        42
        15
        borrow:7
        true
        owned:7
        drop:7
        true
        true
        drop:9
        false
        drop:10
        after-rvalue-checks
        """
        try await assertEqualAsync(try await run(source), expected + "\n")

        let missingReturnInMatch = """
        fn f(opt: Optional<Int>) -> Int {
            var x := 0
            match opt {
                Some(v) => return v
                None => x := 1
            }
        }
        fn main() {}
        """
        await assertCompileError(missingReturnInMatch) { err in
            XCTAssertEqual(err, .missingReturn(function: "f", expectedReturnType: "Int64"))
        }
    }
}
