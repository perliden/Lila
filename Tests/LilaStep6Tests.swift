import XCTest
@testable import LilaCompiler

final class LilaStep6Tests: LilaTestCase {
    private func run(_ body: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: body)
    }

    private func assertCompileError(
        _ source: String,
        expected: LilaCompileError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            XCTAssertEqual(error as? LilaCompileError, expected, "Unexpected compile error: \(error)", file: file, line: line)
        }
    }

    func testFunctionAssignment() async throws {
        try await assertEqualAsync(try await run("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn main() {
            var operation: (Int, Int) -> Int := add
            println(operation(10, 20))
        }
        """), "30\n")
    }

    func testFunctionArgument() async throws {
        try await assertEqualAsync(try await run("""
        fn apply(operation: (Int, Int) -> Int) -> Int { return operation(5, 10) }
        fn multiply(a: Int, b: Int) -> Int { return a * b }
        fn main() { println(apply(multiply)) }
        """), "50\n")
    }

    func testFunctionReturnAndChainedCall() async throws {
        try await assertEqualAsync(try await run("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn getOperation() -> (Int, Int) -> Int { return add }
        fn main() {
            var operation := getOperation()
            println(operation(3, 4))
            println(getOperation()(5, 6))
        }
        """), "7\n11\n")
    }

    func testFunctionTypeMismatch() async throws {
        await assertCompileError("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn main() { var operation: (String) -> String := add }
        """, expected: .typeMismatch(expected: "(String) -> String", actual: "(Int64, Int64) -> Int64"))
    }

    func testFunctionTypeAlias() async throws {
        try await assertEqualAsync(try await run("""
        alias Operation = (Int, Int) -> Int
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn calculate(operation: Operation) -> Int { return operation(10, 20) }
        fn main() {
            var operation: Operation := add
            println(calculate(operation))
        }
        """), "30\n")
    }

    func testParameterNamesNotPartOfType() async throws {
        try await assertEqualAsync(try await run("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn multiply(x: Int, y: Int) -> Int { return x * y }
        fn main() {
            var f: (Int, Int) -> Int := add
            println(f(2, 3))
            f := multiply
            println(f(2, 3))
        }
        """), "5\n6\n")
    }

    func testNoArgAndVoidFunctionTypes() async throws {
        try await assertEqualAsync(try await run("""
        fn answer() -> Int { return 42 }
        @sideEffects(IO.Console, Blocking)
        fn hello(n: Int) { println(n) }
        fn main() {
            let a: () -> Int := answer
            let h: @sideEffects(IO.Console, Blocking) (Int) -> Void := hello
            h(a())
        }
        """), "42\n")
    }

    func testFunctionReturningFunctionType() async throws {
        try await assertEqualAsync(try await run("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn make() -> () -> (Int, Int) -> Int { return getAdd }
        fn getAdd() -> (Int, Int) -> Int { return add }
        fn main() { println(make()()(1, 2)) }
        """), "3\n")
    }

    func testFunctionInStructAndObject() async throws {
        try await assertEqualAsync(try await run("""
        fn double(v: Int) -> Int { return v * 2 }
        struct Handler { name: String, run: (Int) -> Int }
        object Worker {
            public var op: (Int) -> Int := double
            public fn go(v: Int) -> Int { return self.op(v) + 1 }
        }
        fn main() {
            let h := Handler(name: "d", run: double)
            println(h.run(21))
            let w := Worker()
            println(w.go(4))
            println(w.op(5))
        }
        """), "42\n9\n10\n")
    }

    func testFunctionInGenericStruct() async throws {
        try await assertEqualAsync(try await run("""
        fn inc(v: Int) -> Int { return v + 1 }
        struct Box<T> { value: T }
        fn main() {
            let b := Box<(Int) -> Int>(value: inc)
            println(b.value(1))
        }
        """), "2\n")
    }

    func testGenericFunctionTakingFunction() async throws {
        try await assertEqualAsync(try await run("""
        fn inc(v: Int) -> Int { return v + 1 }
        fn twice<T>(f: (T) -> T, v: T) -> T { return f(f(v)) }
        fn main() { println(twice(inc, 5)) }
        """), "7\n")
    }

    func testFunctionParameterShadowsAndRecursion() async throws {
        try await assertEqualAsync(try await run("""
        fn fact(n: Int) -> Int {
            if n <= 1 { return 1 }
            return n * fact(n - 1)
        }
        fn apply(fact: (Int) -> Int, n: Int) -> Int { return fact(n) }
        fn main() { println(apply(fact, 5)) }
        """), "120\n")
    }

    func testArgumentCountAndTypeErrors() async throws {
        await assertCompileError("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn main() { var f := add; println(f(1)) }
        """, expected: .argumentCountMismatch(expected: 2, actual: 1))
        await assertCompileError("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn main() { var f := add; println(f("x", 2)) }
        """, expected: .typeMismatch(expected: "Int64", actual: "String"))
        await assertCompileError("""
        fn add(a: Int, b: Int) -> Int { return a + b }
        fn main() { var f := add; println(f(a: 1, b: 2)) }
        """, expected: .labeledArgumentOnFunctionValue(functionType: "(Int64, Int64) -> Int64", label: "a"))
        await assertCompileError("""
        fn main() { var n := 5; println(n(1)) }
        """, expected: .undefinedFunction("n"))
    }

    func testFunctionEqualityAndPrintingRejected() async throws {
        await assertCompileError("""
        fn a() -> Int { return 1 }
        fn main() { println(a == a) }
        """, expected: .typeMismatch(expected: "comparable value (function equality is not supported)", actual: "() -> Int64"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        fn main() { println(a) }
        """, expected: .typeMismatch(expected: "printable value", actual: "() -> Int64"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        fn main() { print(a) }
        """, expected: .typeMismatch(expected: "printable value", actual: "() -> Int64"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        struct Holder { cb: () -> Int }
        fn main() {
            let h1 := Holder(cb: a)
            let h2 := Holder(cb: a)
            println(h1 == h2)
        }
        """, expected: .typeMismatch(expected: "comparable value (function equality is not supported)", actual: "Holder"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        object Worker { public let cb: () -> Int }
        fn main() {
            let w1 := Worker(cb: a)
            let w2 := Worker(cb: a)
            println(w1 != w2)
        }
        """, expected: .typeMismatch(expected: "comparable value (function equality is not supported)", actual: "Worker"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        union Action =
            | Run(cb: () -> Int)
            | Stop
        fn main() {
            let x := Run(cb: a)
            let y := Stop
            println(x == y)
        }
        """, expected: .typeMismatch(expected: "comparable value (function equality is not supported)", actual: "Action"))
        await assertCompileError("""
        fn a() -> Int { return 1 }
        newtype Thunk = () -> Int
        fn main() {
            let t1 := Thunk(a)
            let t2 := Thunk(a)
            println(t1 == t2)
        }
        """, expected: .typeMismatch(expected: "comparable value (function equality is not supported)", actual: "Thunk"))
    }

    func testCustomEqualityAllowedOnObjectWithFunctionField() async throws {
        try await assertEqualAsync(try await run("""
        fn inc(v: Int) -> Int { return v + 1 }
        fn dec(v: Int) -> Int { return v - 1 }
        object NamedOp {
            public let id: Int
            public let op: (Int) -> Int

            public operator ==(a: Self, b: Self) -> Bool {
                return a.id == b.id
            }
        }
        fn main() {
            let o1 := NamedOp(id: 1, op: inc)
            let o2 := NamedOp(id: 1, op: dec)
            let o3 := NamedOp(id: 2, op: inc)
            println(o1 == o2)
            println(o1 == o3)
        }
        """), "true\nfalse\n")
    }

    func testGenericFunctionAsValueRejected() async throws {
        await assertCompileError("""
        fn id<T>(v: T) -> T { return v }
        fn main() { var f := id }
        """, expected: .typeMismatch(expected: "non-generic function", actual: "generic function 'id'"))
    }

    func testAnonymousFunctionNotSupported() async throws {
        // Standalone closures without effect annotations now default to Outside and run cleanly.
        try await assertEqualAsync(try await run("""
        fn main() {
            let f := fn(a: Int) -> Int { return a + 1 }
            println(f(4))
        }
        """), "5\n")
        // Omitting parameter type on standalone closure is rejected.
        await assertCompileError("""
        fn main() { var f := fn(a) -> Int { return a } }
        """, expected: .closureError("standalone closure parameter 'a' must have an explicit type"))
    }

    func testNestedFunctionAsValue() async throws {
        try await assertEqualAsync(try await run("""
        fn make() -> (Int) -> Int {
            fn local(v: Int) -> Int { return v * 3 }
            return local
        }
        fn main() { println(make()(4)) }
        """), "12\n")
    }

    func testNewtypeFunctionPrintingAndVoidNewtypeRejected() async throws {
        await assertCompileError("""
        fn a() -> Int { return 1 }
        newtype Thunk = () -> Int
        fn main() {
            let t := Thunk(a)
            println(t)
        }
        """, expected: .typeMismatch(expected: "printable value", actual: "Thunk"))
        await assertCompileError("""
        newtype Nothing = Void
        fn main() {}
        """, expected: .voidVariable("Nothing"))
    }
}
