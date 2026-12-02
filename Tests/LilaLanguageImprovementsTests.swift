import XCTest
@testable import LilaCompiler

final class LilaLanguageImprovementsTests: XCTestCase {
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

        XCTAssertThrowsError(try parseLila(source: "fn f(x: Bool) {\nif x {\n}\nelse if x {\n}\n}"))
        XCTAssertThrowsError(try parseLila(source: "fn f(x: Bool) {\nif x {\n} else\nif x {\n}\n}"))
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

        fn runClosure(c: local ptr @pure (Int) -> Int) -> Int = c(4)

        fn main() {
            let f := @pure fn(x: Int) -> Int {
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
            guard case .missingReturn = err else {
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
            guard case .missingReturn = err else {
                XCTFail("expected missingReturn, got \(err)")
                return
            }
        }

        let missingInClosure = """
        fn main() {
            let f := @pure fn(flag: Bool) -> Int {
                if flag { return 1 }
            }
        }
        """
        await assertCompileError(missingInClosure) { err in
            guard case .missingReturn = err else {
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

    func testMatchExpressionsPatternGuardsAndLiteralSubpatterns() async throws {
        let source = """
        union Eval =
            | Num(n: Int)
            | Flag(b: Bool)
            | Text(s: String)
            | Pair(a: Int, b: Int)

        fn score(e: Eval) -> Int = match e {
            Num(0) => 100
            Num(n) if n > 10 => n * 2
            Num(n) => n
            Flag(true) => 1
            Flag(false) => 0
            Text("vip") => 999
            Text(_) => 10
            Pair(a, b) if a == b => a * 10
            Pair(a, b) => a + b
        }

        @pure
        fn comptimeScore(x: Int) -> Int {
            return match Some(x) {
                Some(0) => 42
                Some(n) if n < 0 => {
                    let negated := -n
                    negated + 1
                }
                Some(n) => n
                None => panic("never")
            }
        }

        fn withWhereAndClosure(opt: Optional<Int>) -> Int {
            let fnMatch := @pure fn(o: Optional<Int>) -> Int = match o {
                Some(x) => x + 1
                None => 0
            }
            return helper(opt) + fnMatch(opt)
        } where {
            fn helper(o: Optional<Int>) -> Int {
                let res := match o {
                    Some(v) if v > 5 => v
                    Some(_) => 5
                    None => 0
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
        fn f(o: Optional<Int>) -> Int = match o {
            Some(x) if x > 0 => x
            None => 0
        }
        fn main() {}
        """
        await assertCompileError(guardedNotExhaustive) { err in
            guard case .nonExhaustiveMatch = err else {
                XCTFail("expected nonExhaustiveMatch, got \(err)")
                return
            }
        }

        let boolNotExhaustive = """
        union Wrap = | B(v: Bool)
        fn f(w: Wrap) -> Int = match w {
            B(true) => 1
        }
        fn main() {}
        """
        await assertCompileError(boolNotExhaustive) { err in
            guard case .nonExhaustiveMatch = err else {
                XCTFail("expected nonExhaustiveMatch, got \(err)")
                return
            }
        }

        let duplicateLiteralArm = """
        fn f(o: Optional<Int>) -> Int = match o {
            Some(0) => 1
            Some(0) => 2
            Some(_) => 3
            None => 4
        }
        fn main() {}
        """
        await assertCompileError(duplicateLiteralArm) { err in
            guard case .unreachableMatchArm = err else {
                XCTFail("expected unreachableMatchArm, got \(err)")
                return
            }
        }

        let nonBoolGuard = """
        fn f(o: Optional<Int>) -> Int = match o {
            Some(x) if x => x
            None => 0
        }
        fn main() {}
        """
        await assertCompileError(nonBoolGuard) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        }

        let takesInGuardRejected = """
        object Data { public let v: Int }
        fn consume(takes p: single ptr Data) -> Bool = p.v > 0
        fn main() {
            var p: single ptr Data := Data(v: 1)
            let o := Some(4)
            let x := match o {
                Some(_) if consume(takes p) => 1
                _ => 0
            }
            println(x)
        }
        """
        await assertCompileError(takesInGuardRejected) { err in
            guard case .pointerError = err else {
                XCTFail("expected pointerError for takes inside match guard, got \(err)")
                return
            }
        }
    }

    // MARK: - 4. `union` Methods, Operators & Built-In `Optional`/`Result` Methods

    func testUnionMethodsOperatorsAndBuiltInMethods() async throws {
        let source = """
        typespec Describable = object {
            type Tag
            fn tag() -> Tag
            fn describe() -> String
        }

        union Expr<T> implements Describable =
            | Lit(v: T)
            | Pair(a: T, b: T) {
            type Tag = String

            private fn prefix() -> String = "Expr"

            public fn tag() -> String = self.prefix()

            public fn describe() -> String {
                return match self {
                    Lit(_) => self.prefix() ++ ".Lit"
                    Pair(_, _) => self.prefix() ++ ".Pair"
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

        @sideEffects(IO.Console)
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
            println(optNone.unwrapOrElse(@pure fn() -> Int = 99))
            println(optSome.expect("present"))
            println(optNone.orElse(Some(12)).unwrapOr(0))
            println(optSome.filter(@pure fn(x: Int) -> Bool = x > 30).isNone())

            let rOk: Result<Int, String> := Ok(88)
            let rErr: Result<Int, String> := Err("oops")
            println(rOk.isOk())
            println(rErr.isErr())
            println(rOk.unwrapOr(0))
            println(rErr.unwrapOr(5))
            println(rErr.unwrapOrElse(@pure fn(e: String) -> Int = 44))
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
        XCTAssertThrowsError(try parseLila(source: "union U = | A { public mutating fn m() {} }"))
        XCTAssertThrowsError(try parseLila(source: "union U = | A { private let x: Int := 1 }"))
        XCTAssertThrowsError(try parseLila(source: "union U = | A { public fn init() {} }"))
        XCTAssertThrowsError(try parseLila(source: "union U = | A { deinit {} }"))
        XCTAssertThrowsError(try parseLila(source: "union U = | A { public fn A() -> Int = 1 }"))
        XCTAssertThrowsError(try parseLila(source: "union U = | A { isolated fn f() {} }"))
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
        @pure
        public fn id<T>(x: T) -> T = x

        /// Makes a pair.
        public fn makePair<A, B>(a: A, b: B) -> Pair<A, B> = Pair<A, B>(a, b)

        /// Adds two numbers.
        public fn addNum<T: Number>(a: T, b: T) -> T = a + b

        /// Applies compile-time function twice.
        public fn applyTwice<T, comptime f: @pure (T) -> T>(x: T) -> T = f(f(x))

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

        @pure
        fn inc<T: Integer>(x: T) -> T = x + 1
        alias incInt = inc<Int>
        alias applyInc<T> = util.applyTwice<T, incInt>

        @pure
        fn doubleInt(x: Int) -> Int = x * 2

        @pure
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
            let fnRef2: @pure (Int) -> Int := myId
            println(fnRef1(100))
            println(fnRef2(101))

            // Invocation
            let inv := invocation taskAlias(66)
            println(execute(takes inv))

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
            guard case .constraintNotSatisfied = err else {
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
            guard case .constraintNotSatisfied = err else {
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
            guard case .genericArgumentCountMismatch = err else {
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
            guard case .circularAlias = err else {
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
            guard case .publicSignatureExposesLessVisibleType = err else {
                XCTFail("expected publicSignatureExposesLessVisibleType, got \(err)")
                return
            }
        }
    }

    // MARK: - 6. `print` and `println` as Regular Functions

    func testPrintAndPrintlnAsRegularFunctions() async throws {
        let source = """
        alias printStr = std.io.println<String>

        @sideEffects(IO.Console)
        fn callLogger(f: @sideEffects(IO.Console) (String) -> Void, msg: String) {
            f(msg)
        }

        fn shadowedByParam(println: Int) -> Int = println + 1

        fn main() {
            std.io.print("hi ")
            std.io.println(123)
            std.prelude.println("prelude")
            printStr("aliased")
            let logger: @sideEffects(IO.Console) (String) -> Void := println
            logger("first-class")
            callLogger(println, "higher-order")
            let p := shadowedByParam(41)
            std.io.println(p)

            // Shadowed by local variable & inner scope fn
            if true {
                @sideEffects(IO.Console)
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
        @pure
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

        let printLocalPtrToFunction = """
        @sideEffects(IO.Console)
        fn applyAndFail(f: local ptr (Int) -> Int) {
            println(f)
        }
        fn idInt(x: Int) -> Int = x
        fn main() {
            applyAndFail(idInt)
        }
        """
        await assertCompileError(printLocalPtrToFunction) { err in
            guard case .typeMismatch(expected: "printable value", _) = err else {
                XCTFail("expected printable value error, got \(err)")
                return
            }
        }
    }
}
