import XCTest
@testable import LilaCompiler

final class LilaForwardPipeTests: LilaTestCase {
    private static func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private static func captureCompileError(_ source: String) async -> LilaCompileError? {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            return nil
        } catch let error as LilaCompileError {
            return error
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)")
            return nil
        }
    }

    private static func parseFirstExpr(_ exprSource: String) throws -> LilaExpr {
        let stmts = try parseLila(source: "let _r := \(exprSource)")
        guard case .letDecl(_, _, _, let value) = stmts.first else {
            throw LilaParseError(message: "expected letDecl", span: SourceSpan(line: 1, column: 1))
        }
        return value
    }

    // MARK: - 1. Lexer

    func testLexerTokenizesPipeForwardWithoutConflicts() throws {
        let spaced = try LilaLexer.tokenize(source: "x |> f()")
        XCTAssertEqual(
            spaced.filter { $0.kind != .eof }.map(\.kind),
            [.identifier("x"), .operatorSymbol("|>"), .identifier("f"), .lParen, .rParen]
        )

        let compact = try LilaLexer.tokenize(source: "x|>f()")
        XCTAssertEqual(
            compact.filter { $0.kind != .eof }.map(\.kind),
            [.identifier("x"), .operatorSymbol("|>"), .identifier("f"), .lParen, .rParen]
        )

        let barAndOr = try LilaLexer.tokenize(source: "typespec S = A | B\nlet z := p || q\nx |> g()")
        XCTAssertTrue(barAndOr.contains { $0.kind == .operatorSymbol("|") })
        XCTAssertTrue(barAndOr.contains { $0.kind == .operatorSymbol("||") })
        XCTAssertTrue(barAndOr.contains { $0.kind == .operatorSymbol("|>") })
    }

    // MARK: - 2. Core Desugaring (AST + Execution)

    func testCoreDesugaringAST() throws {
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> f()"),
            .call(name: "f", args: [LilaCallArg(expr: .variable("x"))])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> f(a, b)"),
            .call(name: "f", args: [
                LilaCallArg(expr: .variable("x")),
                LilaCallArg(expr: .variable("a")),
                LilaCallArg(expr: .variable("b")),
            ])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> f<Int>(a)"),
            .genericCall(
                name: "f",
                typeArgs: [.int64],
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> Mod.f(a, b)"),
            .methodCall(
                target: .variable("Mod"),
                method: "f",
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                    LilaCallArg(expr: .variable("b")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> Mod.f<Int>(a)"),
            .genericCall(
                name: "Mod.f",
                typeArgs: [.int64],
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> Wrapper(a)"),
            .call(name: "Wrapper", args: [
                LilaCallArg(expr: .variable("x")),
                LilaCallArg(expr: .variable("a")),
            ])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> Some()"),
            .call(name: "Some", args: [LilaCallArg(expr: .variable("x"))])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> f() |> g(c) |> h()"),
            .call(name: "h", args: [
                LilaCallArg(expr: .call(name: "g", args: [
                    LilaCallArg(expr: .call(name: "f", args: [LilaCallArg(expr: .variable("x"))])),
                    LilaCallArg(expr: .variable("c")),
                ])),
            ])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> Result<Int, String>.Ok()"),
            .qualifiedVariant(
                typeName: "Result",
                typeArgs: [.int64, .string],
                variant: "Ok",
                args: [LilaCallArg(expr: .variable("x"))]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> getHelper().run(a)"),
            .methodCall(
                target: .call(name: "getHelper", args: []),
                method: "run",
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> getHandler()(a)"),
            .callValue(
                callee: .call(name: "getHandler", args: []),
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> (fnRef)(a)"),
            .call(
                name: "fnRef",
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("x |> (getHandler())(a)"),
            .callValue(
                callee: .call(name: "getHandler", args: []),
                args: [
                    LilaCallArg(expr: .variable("x")),
                    LilaCallArg(expr: .variable("a")),
                ]
            )
        )
    }

    func testCoreDesugaringExecution() async throws {
        let source = """
        module MathOps {
            public fn scale(x: Int, factor: Int) -> Int = x * factor
            public fn id<T>(x: T) -> T = x
        }
        struct Wrapper {
            first: Int
            second: Int
        }
        object Acc {
            private let base: Int
            public fn init(base: Int) { self.base := base }
            public fn addWith(x: Int, extra: Int) -> Int = self.base + x + extra
        }
        struct NumBox {
            v: Int
        }
        fn double(x: Int) -> Int = x * 2
        fn add(x: Int, y: Int) -> Int = x + y
        fn id<T>(x: T) -> T = x
        fn getAcc(b: Int) -> Acc = Acc(base: b)
        fn combine(x: Int, take p: single const ptr NumBox) -> Int = x + p.v
        fn addInto(x: Int, target: mut NumBox) -> Int {
            target.v := target.v + x
            return target.v
        }

        fn main() {
            let a := 3 |> double() |> add(1)
            println(a)
            let b := 4 |> MathOps.scale(5) |> MathOps.id<Int>()
            println(b)
            let c := 10 |> id<Int>()
            println(c)
            let w := 7 |> Wrapper(9)
            println(w.first + w.second)
            let opt := 42 |> Some()
            match opt {
                Some(v) => println(v)
                None => println(-1)
            }
            let res: Result<Int, String> := 99 |> Result<Int, String>.Ok()
            match res {
                Ok(v) => println(v)
                Err(_) => println(-1)
            }
            let acc := Acc(base: 100)
            println(5 |> acc.addWith(6))
            println(5 |> getAcc(200).addWith(6))
            let fnRef: (Int, Int) -> Int := add
            println(10 |> fnRef(20))
            println(10 |> (fnRef)(20))
            println(10 |> (fn(v: Int) -> Int = v + 5)())
            let owned: single const ptr NumBox := NumBox(v: 8)
            println(2 |> combine(take owned))
            var total := NumBox(v: 1)
            println(4 |> addInto(mut total))
            println(total.v)
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "7\n20\n10\n16\n42\n99\n111\n211\n30\n30\n15\n10\n5\n5\n")
    }

    // MARK: - 3. Evaluation Order

    func testEvaluationOrderForFreeMethodAndIndirectCalls() async throws {
        let source = """
        fn trace(label: String, v: Int) -> Int {
            println(label)
            return v
        }
        fn freeCall(x: Int, a: Int, b: Int) -> Int {
            println("call")
            return x + a + b
        }
        object Recv {
            public fn init() {}
            public fn m(x: Int, a: Int) -> Int {
                println("method")
                return x + a
            }
        }
        fn makeRecv() -> Recv {
            println("recv")
            return Recv()
        }
        fn handler(x: Int, a: Int) -> Int {
            println("indirect")
            return x + a
        }
        fn getHandler() -> (Int, Int) -> Int {
            println("callee")
            return handler
        }

        fn main() {
            let _1 := trace("lhs", 1) |> freeCall(trace("a", 2), trace("b", 3))
            let _2 := trace("lhs", 1) |> makeRecv().m(trace("a", 2))
            let _3 := trace("lhs", 1) |> getHandler()(trace("a", 2))
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(
            output,
            [
                "lhs", "a", "b", "call",
                "recv", "lhs", "a", "method",
                "callee", "lhs", "a", "indirect",
            ].joined(separator: "\n") + "\n"
        )
    }

    // MARK: - 4. Precedence

    func testPrecedenceWithArithmeticRangeComparisonAndBoolean() async throws {
        let source = """
        fn double(x: Int) -> Int = x * 2
        fn sumRange(r: Range<Int>) -> Int {
            var s := 0
            for i in r { s := s + i }
            return s
        }
        fn sumClosed(r: ClosedRange<Int>) -> Int {
            var s := 0
            for i in r { s := s + i }
            return s
        }
        fn count(x: Int) -> Int = x
        fn isValid(x: Int) -> Bool = x > 0

        fn main() {
            println(1 + 2 |> double())
            println(0..<5 |> sumRange())
            println(1..5 |> sumClosed())
            println(3 |> count() > 0)
            println(1 |> isValid() == -1 |> isValid())
            println(1 |> isValid() and 2 |> isValid())
            println((5 |> double()) + 1)
            println(not (0 |> isValid()))
            println(-(5 |> double()))
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "6\n10\n15\ntrue\nfalse\ntrue\n11\ntrue\n-10\n")

        // Verify exact AST shape for comparison and boolean precedence
        XCTAssertEqual(
            try Self.parseFirstExpr("items |> count() > 0"),
            .binary(
                op: .greaterThan,
                lhs: .call(name: "count", args: [LilaCallArg(expr: .variable("items"))]),
                rhs: .intLiteral("0")
            )
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("a |> isValid() and b |> isValid()"),
            .binary(
                op: .logicalAnd,
                lhs: .call(name: "isValid", args: [LilaCallArg(expr: .variable("a"))]),
                rhs: .call(name: "isValid", args: [LilaCallArg(expr: .variable("b"))])
            )
        )
    }

    // MARK: - 5. Multiline & Comments

    func testMultilineLeadingAndTrailingPipesWithComments() async throws {
        let source = """
        fn add(x: Int, n: Int) -> Int = x + n
        fn double(x: Int) -> Int = x * 2
        fn same(x: Int) -> Int = x

        fn main() {
            let r1 := 2
                // double first
                |> double()
                /* outer /* nested */
                   comment */
                |> add(3)
            let r2 := 2 |>
                // trailing pipe comment
                double() |>
                /* multi-line
                   after trailing pipe */
                add(5)
            println(r1)
            println(r2)

            if r1
                |> double() > 10 {
                println("if-ok")
            }

            match r1
                |> add(1)
                |> Some() {
                Some(8) => println("match-ok")
                _ => println("match-bad")
            }

            let sq := singleFn(4)
            println(sq)

            let fromWhere := 10
                |> helper()
            where fn helper(v: Int) -> Int = v + 1
            println(fromWhere)

            var k := 0
            while k
                |> same() < 2 {
                k := k + 1
            }
            println(k)
        }

        fn singleFn(x: Int) -> Int = x
            |> double()
            |> add(1)
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "7\n9\nif-ok\nmatch-ok\n9\n11\n2\n")
    }

    func testAdjacentStatementsAndDocCommentsUnaffected() throws {
        let source = """
        /// Doc comment
        fn foo() -> Int {
            let a := 1
            let b := 2
            return a + b
        }
        /// Second doc
        fn bar() -> Int = 42
        """
        let stmts = try parseLila(source: source)
        XCTAssertEqual(stmts.count, 2)
        XCTAssertEqual(stmts[0].unwrappingDoc.doc, "Doc comment")
        XCTAssertEqual(stmts[1].unwrappingDoc.doc, "Second doc")
    }

    // MARK: - 6. Ownership, Borrowing & Contextual `take`

    func testTakeOnPipeLHSAndDestructiveOptionalTake() async throws {
        let source = """
        struct Num { v: Int }
        fn consume(take p: single mut ptr Num, delta: Int) -> Int = p.v + delta
        fn consumeConst(take p: single const ptr Num, delta: Int) -> Int = p.v + delta

        object BoxHolder {
            public var slot: Optional<single mut ptr Num>
            public fn init(v: Int) { self.slot := Some(Num(v: v)) }
            public mutating fn drain(delta: Int) -> Int {
                match take self.slot
                    |> idOpt() {
                    Some(p) => return take p |> consume(delta)
                    None => return -1
                }
            }
        }
        fn idOpt(take o: Optional<single mut ptr Num>) -> Optional<single mut ptr Num> = take o

        fn main() {
            var p: single mut ptr Num := Num(v: 10)
            println(take p |> consume(5))

            var cp: single const ptr Num := Num(v: 20)
            println(take cp
                |> consumeConst(7))

            var h := BoxHolder(v: 30)
            println(h.drain(3))
            println(h.drain(3))
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "15\n27\n33\n-1\n")

        // Use-after-move after `take p |> consume(5)`
        let moveErr = await Self.captureCompileError("""
        struct Num { v: Int }
        fn consume(take p: single mut ptr Num, delta: Int) -> Int = p.v + delta
        fn main() {
            var p: single mut ptr Num := Num(v: 10)
            let _ := take p |> consume(5)
            println(p.v)
        }
        """)
        let unwrappedMove = try XCTUnwrap(moveErr)
        guard case .pointerError(let msg) = unwrappedMove.kind else {
            return XCTFail("Expected pointerError, got \(unwrappedMove)")
        }
        XCTAssertTrue(msg.contains("moved"), "Expected moved-variable diagnostic, got: \(msg)")
    }

    func testContextualTakeIdentifierPreserved() async throws {
        let source = """
        struct TakeWrap {
            field: Int
        }
        fn take(x: Int) -> Int = x + 100
        fn bump(x: Int) -> Int = x + 1
        fn genTake<T>(x: T) -> T = x

        fn useTakeVar() {
            let take := 10
            println(take |> bump())
            println(take + 1 |> bump())
            println(take div 2 |> bump())
        }

        fn main() {
            println(take(5) |> bump())
            useTakeVar()
            let w := TakeWrap(field: 7)
            println(w.field |> bump())
            let arr: Array<Int> := [9, 8]
            println(arr[0] |> bump())
            println(genTake<Int>(3) |> bump())
            println(4 |> take())
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "106\n11\n12\n6\n8\n10\n4\n104\n")

        // Variable named `take` with `.field`, `[0]`, and generic call `<Int>()`
        XCTAssertEqual(
            try Self.parseFirstExpr("take.field |> f()"),
            .call(name: "f", args: [LilaCallArg(expr: .memberAccess(target: .variable("take"), member: "field"))])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("take[0] |> f()"),
            .call(name: "f", args: [LilaCallArg(expr: .subscriptAccess(target: .variable("take"), index: .intLiteral("0")))])
        )
        XCTAssertEqual(
            try Self.parseFirstExpr("take<Int>() |> f()"),
            .call(name: "f", args: [LilaCallArg(expr: .genericCall(name: "take", typeArgs: [.int64], args: []))])
        )
    }

    func testViewBorrowAndLifetimeProvenanceThroughPipe() async throws {
        let source = """
        struct Item { v: Int }
        @lifetime(a)
        fn pick(a: view Array<Item>, idx: Int) -> view Item = a.at(idx)
        fn readVal(v: view Item) -> Int = v.v

        fn main() {
            let nums: Array<Item> := [Item(v: 10), Item(v: 20), Item(v: 30)]
            println(nums |> pick(1) |> readVal())
        }
        """
        let output = try await Self.run(source)
        XCTAssertEqual(output, "20\n")

        // Borrow lock preserved when mutating while piped view is live
        let lockErr = await Self.captureCompileError("""
        struct Item { v: Int }
        @lifetime(a)
        fn pick(a: view Array<Item>, idx: Int) -> view Item = a.at(idx)
        fn main() {
            var nums: Array<Item> := [Item(v: 10), Item(v: 20), Item(v: 30)]
            let r: view Item := nums |> pick(1)
            nums.add(Item(v: 40))
            println(r.v)
        }
        """)
        let unwrappedLock = try XCTUnwrap(lockErr)
        guard case .pointerError = unwrappedLock.kind else {
            return XCTFail("Expected pointerError for borrow lock violation, got \(unwrappedLock)")
        }
    }

    func testPipeIntoLabeledConstructorRejected() async throws {
        let err = await Self.captureCompileError("""
        struct Point {
            x: Int
            y: Int
        }
        fn main() {
            let _ := 1 |> Point(y: 2)
        }
        """)
        let unwrapped = try XCTUnwrap(err)
        XCTAssertNotNil(unwrapped.span)
    }

    // MARK: - 7. Semantics Integration & Spans

    func testPureReadConditionComptimeAndPurityThroughPipe() async throws {
        // Pure-read condition in `if` rejects `take p |> check()`
        let ifErr = await Self.captureCompileError("""
        struct Flag { v: Int }
        fn check(take p: single const ptr Flag) -> Bool = p.v > 0
        fn main() {
            let p: single const ptr Flag := Flag(v: 1)
            if take p |> check() {
                println("yes")
            }
        }
        """)
        let unwrappedIf = try XCTUnwrap(ifErr)
        guard case .pureReadConditionViolation = unwrappedIf.kind else {
            return XCTFail("Expected pureReadConditionViolation for take in pure-read if condition, got \(unwrappedIf)")
        }

        // Pure-read RHS of `and` rejects `take p |> check()`
        let andErr = await Self.captureCompileError("""
        struct Flag { v: Int }
        fn check(take p: single const ptr Flag) -> Bool = p.v > 0
        fn main() {
            let ok := true
            let p: single const ptr Flag := Flag(v: 1)
            let _ := ok and take p |> check()
        }
        """)
        let unwrappedAnd = try XCTUnwrap(andErr)
        guard case .pureReadConditionViolation = unwrappedAnd.kind else {
            return XCTFail("Expected pureReadConditionViolation for take in pure-read and RHS, got \(unwrappedAnd)")
        }

        // Comptime folding through pipelines
        let comptimeSource = """
        comptime fn double(x: Int) -> Int = x * 2
        comptime fn add(x: Int, y: Int) -> Int = x + y
        comptime fn compute(x: Int) -> Int = x |> double() |> add(1)
        fn main() {
            println(comptime (3 |> double() |> add(1)))
            println(comptime compute(5))
        }
        """
        let comptimeOut = try await Self.run(comptimeSource)
        XCTAssertEqual(comptimeOut, "7\n11\n")

        // @sideEffects(Pure) rejects impure piped call
        let purityErr = await Self.captureCompileError("""
        var counter: Int := 0
        @sideEffects(Globals.Write)
        fn bump(x: Int) -> Int {
            counter := counter + x
            return counter
        }
        @sideEffects(Pure)
        fn pureCaller(x: Int) -> Int = x |> bump()
        fn main() {
            println(pureCaller(1))
        }
        """)
        let unwrappedPurity = try XCTUnwrap(purityErr)
        guard case .sideEffectNotPermitted = unwrappedPurity.kind else {
            return XCTFail("Expected sideEffectNotPermitted, got \(unwrappedPurity)")
        }
    }

    func testDiagnosticSpanOnPipedTypeMismatch() async throws {
        let source = """
        fn expectString(s: String) -> Int = 1
        fn main() {
            let x: Int := 42
            let _ := x |> expectString()
        }
        """
        let maybeErr = await Self.captureCompileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .typeMismatch(expected: "String", actual: "Int64"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 4)
    }

    // MARK: - 8. Parse Error Diagnostics

    func testParseErrorCasesAndSpans() {
        assertParseError(
            "let r := x |> f",
            messageContaining: "Right-hand side of '|>' must be a call expression",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> Mod.f",
            messageContaining: "Right-hand side of '|>' must be a call expression",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> Result<Int, String>.None",
            messageContaining: "Right-hand side of '|>' must be a call expression",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> 42",
            messageContaining: "Right-hand side of '|>' must be a call expression",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> f() + 1",
            messageContaining: "wrap the pipe in parentheses: '(x |> f()) + 1'",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> not f()",
            messageContaining: "wrap the pipe in parentheses: '(x |> f()) + 1'",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> -f()",
            messageContaining: "wrap the pipe in parentheses: '(x |> f()) + 1'",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> (f())",
            messageContaining: "not a parenthesized expression",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := mut x |> transform()",
            messageContaining: "'mut' is not allowed on the left-hand side of '|>'",
            expectedLine: 1,
            expectedColumn: 10
        )
        assertParseError(
            "let r := mut self.slot\n    |> transform()",
            messageContaining: "'mut' is not allowed on the left-hand side of '|>'",
            expectedLine: 1,
            expectedColumn: 10
        )
        assertParseError(
            "fn main() { println(mut x |> transform()) }",
            messageContaining: "'mut' is not allowed on the left-hand side of '|>'",
            expectedLine: 1,
            expectedColumn: 21
        )
        assertParseError(
            "let r := x |> take f()",
            messageContaining: "'take' cannot appear on the right-hand side of '|>'",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "let r := x |> mut f()",
            messageContaining: "'mut' cannot appear on the right-hand side of '|>'",
            expectedLine: 1,
            expectedColumn: 15
        )
        assertParseError(
            "fn main() {\n    x; |> f()\n}",
            messageContaining: "unexpected token '|>' at start of expression",
            expectedLine: 2,
            expectedColumn: 8
        )
        assertParseError(
            "let r := |> f()",
            messageContaining: "unexpected token '|>' at start of expression",
            expectedLine: 1,
            expectedColumn: 10
        )
        assertParseError(
            "object O { operator |>(a: O, b: O) -> O = a }",
            messageContaining: "expected operator symbol"
        )
    }
}
