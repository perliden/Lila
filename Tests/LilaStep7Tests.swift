import XCTest
@testable import LilaCompiler

final class LilaStep7Tests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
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

    // MARK: - 1. Basic Union Declarations & Construction

    func testBasicUnionWithoutAndWithAssociatedValues() async throws {
        let source = """
        union ParseError =
            | UnexpectedToken(token: String, line: Int32)
            | EmptyInput
            | OutOfBounds

        @sideEffects(IO.Console)
        func describe(err: ParseError) {
            match err {
                UnexpectedToken(token, line) => {
                    println(token)
                    println(line)
                }
                EmptyInput => {
                    println("Empty input")
                }
                OutOfBounds => {
                    println("Out of bounds")
                }
            }
        }

        func main() {
            let e1 := UnexpectedToken(";", 12)
            let e2 := UnexpectedToken(line: 7, token: "}")
            let e3 := EmptyInput
            let e4 := ParseError.OutOfBounds
            describe(e1)
            describe(e2)
            describe(e3)
            describe(e4)
            println(e1 == UnexpectedToken(";", 12))
            println(e1 != e2)
            println(e3)
            println(e2)
        }
        """
        let expected = """
        ;
        12
        }
        7
        Empty input
        Out of bounds
        true
        true
        EmptyInput
        UnexpectedToken(token: }, line: 7)

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testSingleLineUnionSyntax() async throws {
        let source = """
        union Switch = Off | On(level: Int32)

        func main() {
            let s1 := Off
            let s2 := On(5)
            match s1 {
                Off => { println("off") }
                On(lvl) => { println(lvl) }
            }
            match s2 {
                Switch.Off => { println("off") }
                Switch.On(lvl) => { println(lvl) }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "off\n5\n")
    }

    // MARK: - 2. Generic Unions & Inference

    func testGenericUnionAndQualification() async throws {
        let source = """
        union Result<T, E> =
            | Ok(value: T)
            | Err(error: E)

        alias IntResult = Result<Int, String>

        @sideEffects(IO.Console)
        func showResult(r: Result<Int, String>) {
            match r {
                Ok(value) => { println(value) }
                Err(error) => { println(error) }
            }
        }

        func main() {
            let r1: Result<Int, String> := Ok(42)
            let r2: Result<Int, String> := Err("Something went wrong")
            let r3 := Result<Int, String>.Ok(99)
            let r4: Result<Int, String> := Result.Err("qualified")
            let r5 := IntResult.Ok(7)
            let r6 := IntResult.Err("alias")
            showResult(r1)
            showResult(r2)
            showResult(r3)
            showResult(r4)
            showResult(r5)
            showResult(r6)
            println(r1 == Result<Int, String>.Ok(42))
            println(r1 == Err("no"))
        }
        """
        let expected = """
        42
        Something went wrong
        99
        qualified
        7
        alias
        true
        false

        """
        try await assertEqualAsync(try await run(source), expected)
    }

    func testGenericUnionUnconstrainedTypeParamError() async throws {
        await assertCompileError("""
        union Result<T, E> =
            | Ok(value: T)
            | Err(error: E)

        func main() {
            let r := Ok(42)
        }
        """) { err in
            XCTAssertEqual(err, .cannotInferTypeArgument(param: "E", target: "Result"))
        }
    }

    func testAmbiguousVariantAndDisambiguation() async throws {
        await assertCompileError("""
        union A = | Empty | Val(x: Int)
        union B = | Empty | Other(s: String)

        func main() {
            let x := Empty
        }
        """) { err in
            XCTAssertEqual(err, .ambiguousVariant(variant: "Empty", unions: ["A", "B"]))
        }

        let disambiguated = """
        union A = | Empty | Val(x: Int)
        union B = | Empty | Other(s: String)

        func main() {
            let a: A := Empty
            let b := B.Empty
            match a {
                Empty => { println("a empty") }
                Val(x) => { println(x) }
            }
            match b {
                B.Empty => { println("b empty") }
                B.Other(s) => { println(s) }
            }
        }
        """
        try await assertEqualAsync(try await run(disambiguated), "a empty\nb empty\n")
    }

    // MARK: - 3. Recursive Unions

    func testNonGenericRecursiveUnion() async throws {
        let source = """
        union Expr =
            | Num(value: Int)
            | Neg(inner: Expr)
            | Add(lhs: Expr, rhs: Expr)

        func eval(e: Expr) -> Int {
            match e {
                Num(v) => { return v }
                Neg(inner) => { return -eval(inner) }
                Add(l, r) => { return eval(l) + eval(r) }
            }
        }

        func main() {
            let expr := Add(Num(10), Neg(Num(3)))
            println(eval(expr))
        }
        """
        try await assertEqualAsync(try await run(source), "7\n")
    }

    func testGenericRecursiveUnion() async throws {
        let source = """
        union List<T> =
            | Empty
            | Node(value: T, next: List<T>)

        func sumList(xs: List<Int>) -> Int {
            match xs {
                Empty => { return 0 }
                Node(head, tail) => { return head + sumList(tail) }
            }
        }

        func length<T>(xs: List<T>) -> Int {
            match xs {
                Empty => { return 0 }
                Node(_, tail) => { return 1 + length(tail) }
            }
        }

        func main() {
            let xs := Node(10, Node(20, Node(12, Empty)))
            let ys: List<Int32> := Node(1, Node(2, List<Int32>.Empty))
            println(sumList(xs))
            println(length(xs))
            println(length(ys))
            println(ys == Node(Int32(1), Node(Int32(2), Empty)))
        }
        """
        try await assertEqualAsync(try await run(source), "42\n3\n2\ntrue\n")
    }

    // MARK: - 4. Pattern Matching, Scoping, Wildcards & Nested Patterns

    func testWildcardAndNestedPatterns() async throws {
        let source = """
        union Result<T, E> =
            | Ok(value: T)
            | Err(error: E)

        union Option<T> =
            | None
            | Some(value: T)

        union List<T> =
            | Empty
            | Node(value: T, next: List<T>)

        func main() {
            let a := Some(Result<Int, String>.Ok(42))
            let b: Option<Result<Int, String>> := Some(Err("boom"))
            let c: Option<Result<Int, String>> := None
            match a {
                None => { println("none") }
                Some(Ok(v)) => { println(v) }
                Some(Err(_)) => { println("err") }
            }
            match b {
                Some(Ok(_)) => { println("ok") }
                _ => { println("fallback") }
            }
            match c {
                None => { println("none") }
                _ => { println("some") }
            }

            let list := Node(1, Node(2, Empty))
            match list {
                Node(x, Node(y, Empty)) => {
                    println(x + y)
                }
                _ => {
                    println(0)
                }
            }
        }
        """
        try await assertEqualAsync(try await run(source), "42\nfallback\nnone\n3\n")
    }

    func testMatchBranchScopeAndControlFlow() async throws {
        let source = """
        union Step = | Skip | Add(n: Int) | Stop

        func main() {
            var total := 0
            for i in 1..5 {
                var s := Skip
                if i == 2 { s := Add(10) }
                if i == 3 { s := Add(20) }
                if i == 4 { s := Stop }
                match s {
                    Skip => { continue }
                    Add(n) => { total := total + n }
                    Stop => { break }
                }
            }
            println(total)
        }
        """
        try await assertEqualAsync(try await run(source), "30\n")

        // Bound variable is not visible outside arm
        await assertCompileError("""
        union Opt = | None | Some(v: Int)
        func main() {
            let x := Some(5)
            match x {
                None => {}
                Some(v) => { println(v) }
            }
            println(v)
        }
        """) { err in
            XCTAssertEqual(err, .undefinedVariable("v"))
        }

        // Bound variable is immutable
        await assertCompileError("""
        union Opt = | None | Some(v: Int)
        func main() {
            let x := Some(5)
            match x {
                None => {}
                Some(v) => { v := 10 }
            }
        }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("v"))
        }
    }

    // MARK: - 5. Exhaustiveness & Unreachability Checking

    func testNonExhaustiveMatchDiagnostics() async throws {
        await assertCompileError("""
        union Result<T, E> =
            | Ok(value: T)
            | Err(error: E)

        func main() {
            let r: Result<Int, String> := Ok(1)
            match r {
                Ok(value) => { println(value) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .nonExhaustiveMatch(union: "Result<Int64, String>", missing: ["Err"]))
        }

        await assertCompileError("""
        union Result<T, E> = | Ok(v: T) | Err(e: E)
        union Option<T> = | None | Some(v: T)

        func main() {
            let x: Option<Result<Int, String>> := None
            match x {
                None => { println("none") }
                Some(Ok(v)) => { println(v) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .nonExhaustiveMatch(union: "Option<Result<Int64, String>>", missing: ["Some(Err)"]))
        }
    }

    func testUnreachableAndDuplicateArms() async throws {
        // After wildcard
        await assertCompileError("""
        union Result<T, E> = | Ok(value: T) | Err(error: E)
        func main() {
            let r: Result<Int, String> := Ok(1)
            match r {
                _ => { println("first") }
                Ok(value) => { println(value) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .unreachableMatchArm(pattern: "Ok(value)"))
        }

        // Duplicate variant
        await assertCompileError("""
        union Result<T, E> = | Ok(value: T) | Err(error: E)
        func main() {
            let r: Result<Int, String> := Ok(1)
            match r {
                Ok(a) => { println(a) }
                Ok(b) => { println(b) }
                Err(e) => { println(e) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .unreachableMatchArm(pattern: "Ok(b)"))
        }

        // Nested subsumption
        await assertCompileError("""
        union Result<T, E> = | Ok(v: T) | Err(e: E)
        union Option<T> = | None | Some(v: T)

        func main() {
            let x: Option<Result<Int, String>> := None
            match x {
                Some(_) => { println("some") }
                Some(Ok(v)) => { println(v) }
                None => { println("none") }
            }
        }
        """) { err in
            XCTAssertEqual(err, .unreachableMatchArm(pattern: "Some(Ok(v))"))
        }
    }

    // MARK: - 6. Type Checking Errors, Sealed, Typespecs, REPL

    func testMatchTypeAndPatternErrors() async throws {
        // Non-union match target
        await assertCompileError("""
        func main() {
            let x := 42
            match x {
                _ => { println("ok") }
            }
        }
        """) { err in
            XCTAssertEqual(err, .invalidMatchTarget("Int64"))
        }

        // Invalid variant in pattern
        await assertCompileError("""
        union Color = | Red | Blue
        func main() {
            let c := Red
            match c {
                Red => {}
                Green => {}
            }
        }
        """) { err in
            XCTAssertEqual(err, .invalidMatchVariant(union: "Color", variant: "Green"))
        }

        // Wrong number of fields in pattern
        await assertCompileError("""
        union Pair = | Two(a: Int, b: Int)
        func main() {
            let p := Two(1, 2)
            match p {
                Two(a) => { println(a) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .matchVariantArityMismatch(variant: "Two", expected: 2, actual: 1))
        }

        // Duplicate binding name in same pattern
        await assertCompileError("""
        union Pair = | Two(a: Int, b: Int)
        func main() {
            let p := Two(1, 2)
            match p {
                Two(x, x) => { println(x) }
            }
        }
        """) { err in
            XCTAssertEqual(err, .duplicateVariable("x"))
        }

        // Wrong argument count or unknown/missing field label in construction
        await assertCompileError("""
        union Boxed = | Item(x: Int, y: String)
        func main() {
            let b := Item(1)
        }
        """) { err in
            XCTAssertEqual(err, .argumentCountMismatch(expected: 2, actual: 1))
        }

        await assertCompileError("""
        union Boxed = | Item(x: Int, y: String)
        func main() {
            let b := Item(x: 1, z: "hi")
        }
        """) { err in
            XCTAssertEqual(err, .unknownVariantField(union: "Boxed", variant: "Item", field: "z"))
        }

        await assertCompileError("""
        union Boxed = | Item(x: Int, y: String)
        func main() {
            let b := Item(x: 1)
        }
        """) { err in
            XCTAssertEqual(err, .missingVariantField(union: "Boxed", variant: "Item", field: "y"))
        }

        // Top-level match disallowed
        await assertCompileError("""
        union Flag = | A | B
        match A {
            A => {}
            B => {}
        }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .invalidTopLevelStatement("match"))
        }

        // `pub` keyword is not part of LILA syntax
        await assertThrowsAsync(try await run("pub union Err = | E\nfunc main() {}")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
    }

    func testUnionInlineImplementsAndCompleteDeclaration() async throws {
        let valid = """
        typespec Marker

        union Status implements Marker, Equatable =
            | Active
            | Paused(reason: String)

        @sideEffects(IO.Console)
        func sameStatus<T: Marker & Equatable>(a: T, b: T) {
            println(a == b)
        }

        func main() {
            let s1 := Active
            let s2 := Paused("lunch")
            sameStatus(s1, s1)
            sameStatus(s1, s2)
        }
        """
        try await assertEqualAsync(try await run(valid), "true\nfalse\n")

        // External `extend` and `sealed union` are rejected at parse time
        XCTAssertThrowsError(try parseLila(source: """
        typespec Marker
        union Status = | One | Two
        extend Status implements Marker {}
        """)) { err in
            XCTAssertTrue(err is LilaParseError)
        }

        XCTAssertThrowsError(try parseLila(source: """
        sealed union Locked = | One | Two
        """)) { err in
            XCTAssertTrue(err is LilaParseError)
        }
    }

    func testInteractiveREPLWithUnions() async throws {
        let env = LilaEnvironment()
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "union Opt<T> = | None | Some(val: T)",
            environment: env
        )
        _ = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "let x := Some(123)",
            environment: env
        )
        let res = try await LilaInterpreter.runInteractiveAndCaptureOutput(
            source: "match x { None => { println(0) }\n Some(v) => { println(v) } }",
            environment: env
        )
        XCTAssertEqual(res.output, "123\n")
    }

    func testMutuallyRecursiveAndStructWrappedUnionsAndPatternQualifierErrors() async throws {
        let mutual = """
        union Even =
            | Zero
            | Succ(prev: Odd)

        union Odd =
            | Pred(prev: Even)

        struct Step { next: Chain }
        union Chain =
            | Done
            | More(step: Step)

        func countEven(e: Even) -> Int {
            match e {
                Zero => { return 0 }
                Succ(Pred(inner)) => { return 2 + countEven(inner) }
            }
        }

        func countChain(c: Chain) -> Int {
            match c {
                Done => { return 0 }
                More(s) => { return 1 + countChain(s.next) }
            }
        }

        func main() {
            let e := Succ(Pred(Succ(Pred(Zero))))
            println(countEven(e))
            let ch := More(Step(next: More(Step(next: Done))))
            println(countChain(ch))
        }
        """
        try await assertEqualAsync(try await run(mutual), "4\n2\n")

        await assertCompileError("""
        struct Point { x: Int }
        union Flag = | A | B
        func main() {
            let f := A
            match f {
                Point.A => {}
                B => {}
            }
        }
        """) { err in
            XCTAssertEqual(err, .typeMismatch(expected: "Flag", actual: "Point"))
        }
    }

    func testRecursiveNonUnionValueTypesRejectedAndNestedVariantNameArityError() async throws {
        // Direct struct cycle
        await assertCompileError("""
        struct Loop { next: Loop }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("Loop"))
        }

        // Direct object cycle via Self
        await assertCompileError("""
        object SelfNode { public let next: Self }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("SelfNode"))
        }

        // Mutual struct <-> object cycle
        await assertCompileError("""
        struct A { b: B }
        object B { public let a: A }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("A"))
        }

        // Cycle through newtype and generic wrapper struct
        await assertCompileError("""
        struct Holder<T> { val: T }
        struct Bad { h: Holder<Bad> }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("Bad"))
        }
        await assertCompileError("""
        struct Box<T> { val: T }
        struct Inf<T> { next: Inf<Box<T>> }
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("Inf"))
        }
        await assertCompileError("""
        struct S { w: Wrap }
        newtype Wrap = S
        func main() {}
        """) { err in
            XCTAssertEqual(err, .recursiveValueType("S"))
        }

        // Finite generic nesting and function-broken cycles remain valid
        let validSource = """
        struct Box<T> { val: T }
        struct Ok { nested: Box<Box<Int>> }
        struct Handler { cb: (Handler) -> Void }
        func noop(h: Handler) {}
        func main() {
            let ok := Ok(nested: Box(val: Box(val: 42)))
            let h := Handler(cb: noop)
            h.cb(h)
            println(ok.nested.val.val)
        }
        """
        try await assertEqualAsync(try await run(validSource), "42\n")

        // Nested bare identifier matching a field-bearing variant of the expected union reports arity mismatch
        await assertCompileError("""
        union List = | Empty | Node(head: Int, tail: List)
        union Opt = | None | Some(list: List)
        func main() {
            let x := Some(Empty)
            match x {
                Some(Node) => {}
                _ => {}
            }
        }
        """) { err in
            XCTAssertEqual(err, .matchVariantArityMismatch(variant: "Node", expected: 2, actual: 0))
        }
    }
}
