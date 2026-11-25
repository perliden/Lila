import XCTest
@testable import LilaCompiler

final class LilaStep6Tests: XCTestCase {
    private func run(_ body: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: body)
    }

    private func assertCompileError(_ source: String, file: StaticString = #filePath, line: UInt = #line) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            XCTAssertTrue(error is LilaCompileError, "expected compile error, got \(error)", file: file, line: line)
        }
    }

    func testFunctionAssignment() async throws {
        try await assertEqualAsync(try await run("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func main() {
            var operation: (Int, Int) -> Int := add
            println(operation(10, 20))
        }
        """), "30\n")
    }

    func testFunctionArgument() async throws {
        try await assertEqualAsync(try await run("""
        func apply(operation: (Int, Int) -> Int) -> Int { return operation(5, 10) }
        func multiply(a: Int, b: Int) -> Int { return a * b }
        func main() { println(apply(multiply)) }
        """), "50\n")
    }

    func testFunctionReturnAndChainedCall() async throws {
        try await assertEqualAsync(try await run("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func getOperation() -> (Int, Int) -> Int { return add }
        func main() {
            var operation := getOperation()
            println(operation(3, 4))
            println(getOperation()(5, 6))
        }
        """), "7\n11\n")
    }

    func testFunctionTypeMismatch() async throws {
        await assertCompileError("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func main() { var operation: (String) -> String := add }
        """)
    }

    func testFunctionTypeAlias() async throws {
        try await assertEqualAsync(try await run("""
        alias Operation = (Int, Int) -> Int
        func add(a: Int, b: Int) -> Int { return a + b }
        func calculate(operation: Operation) -> Int { return operation(10, 20) }
        func main() {
            var operation: Operation := add
            println(calculate(operation))
        }
        """), "30\n")
    }

    func testParameterNamesNotPartOfType() async throws {
        try await assertEqualAsync(try await run("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func multiply(x: Int, y: Int) -> Int { return x * y }
        func main() {
            var f := add
            println(f(2, 3))
            f := multiply
            println(f(2, 3))
        }
        """), "5\n6\n")
    }

    func testNoArgAndVoidFunctionTypes() async throws {
        try await assertEqualAsync(try await run("""
        func answer() -> Int { return 42 }
        @sideEffects(IO.Console)
        func hello(n: Int) { println(n) }
        func main() {
            let a: () -> Int := answer
            let h: @sideEffects(IO.Console) (Int) -> Void := hello
            h(a())
        }
        """), "42\n")
    }

    func testFunctionReturningFunctionType() async throws {
        try await assertEqualAsync(try await run("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func make() -> () -> (Int, Int) -> Int { return getAdd }
        func getAdd() -> (Int, Int) -> Int { return add }
        func main() { println(make()()(1, 2)) }
        """), "3\n")
    }

    func testFunctionInStructAndObject() async throws {
        try await assertEqualAsync(try await run("""
        func double(v: Int) -> Int { return v * 2 }
        struct Handler { name: String, run: (Int) -> Int }
        object Worker {
            public var op: (Int) -> Int := double
            public func go(v: Int) -> Int { return self.op(v) + 1 }
        }
        func main() {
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
        func inc(v: Int) -> Int { return v + 1 }
        struct Box<T> { value: T }
        func main() {
            let b := Box<(Int) -> Int>(value: inc)
            println(b.value(1))
        }
        """), "2\n")
    }

    func testGenericFunctionTakingFunction() async throws {
        try await assertEqualAsync(try await run("""
        func inc(v: Int) -> Int { return v + 1 }
        func twice<T>(f: (T) -> T, v: T) -> T { return f(f(v)) }
        func main() { println(twice(inc, 5)) }
        """), "7\n")
    }

    func testFunctionParameterShadowsAndRecursion() async throws {
        try await assertEqualAsync(try await run("""
        func fact(n: Int) -> Int {
            if n <= 1 { return 1 }
            return n * fact(n - 1)
        }
        func apply(fact: (Int) -> Int, n: Int) -> Int { return fact(n) }
        func main() { println(apply(fact, 5)) }
        """), "120\n")
    }

    func testArgumentCountAndTypeErrors() async throws {
        await assertCompileError("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func main() { var f := add; println(f(1)) }
        """)
        await assertCompileError("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func main() { var f := add; println(f("x", 2)) }
        """)
        await assertCompileError("""
        func add(a: Int, b: Int) -> Int { return a + b }
        func main() { var f := add; println(f(a: 1, b: 2)) }
        """)
        await assertCompileError("""
        func main() { var n := 5; println(n(1)) }
        """)
    }

    func testFunctionEqualityAndPrintingRejected() async throws {
        await assertCompileError("""
        func a() -> Int { return 1 }
        func main() { println(a == a) }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        func main() { println(a) }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        func main() { print(a) }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        struct Holder { fn: () -> Int }
        func main() {
            let h1 := Holder(fn: a)
            let h2 := Holder(fn: a)
            println(h1 == h2)
        }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        object Worker { public let fn: () -> Int }
        func main() {
            let w1 := Worker(fn: a)
            let w2 := Worker(fn: a)
            println(w1 != w2)
        }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        union Action =
            | Run(fn: () -> Int)
            | Stop
        func main() {
            let x := Run(fn: a)
            let y := Stop
            println(x == y)
        }
        """)
        await assertCompileError("""
        func a() -> Int { return 1 }
        newtype Thunk = () -> Int
        func main() {
            let t1 := Thunk(a)
            let t2 := Thunk(a)
            println(t1 == t2)
        }
        """)
    }

    func testCustomEqualityAllowedOnObjectWithFunctionField() async throws {
        try await assertEqualAsync(try await run("""
        func inc(v: Int) -> Int { return v + 1 }
        func dec(v: Int) -> Int { return v - 1 }
        object NamedOp {
            public let id: Int
            public let op: (Int) -> Int

            public operator ==(a: Self, b: Self) -> Bool {
                return a.id == b.id
            }
        }
        func main() {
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
        func id<T>(v: T) -> T { return v }
        func main() { var f := id }
        """)
    }

    func testAnonymousFunctionNotSupported() async throws {
        await assertThrowsAsync(try await run("""
        func main() { var f := func(a: Int) -> Int { return a } }
        """))
    }

    func testNestedFunctionAsValue() async throws {
        try await assertEqualAsync(try await run("""
        func make() -> (Int) -> Int {
            func local(v: Int) -> Int { return v * 3 }
            return local
        }
        func main() { println(make()(4)) }
        """), "12\n")
    }

    func testNewtypeFunctionPrintingAndVoidNewtypeRejected() async throws {
        await assertCompileError("""
        func a() -> Int { return 1 }
        newtype Thunk = () -> Int
        func main() {
            let t := Thunk(a)
            println(t)
        }
        """)
        await assertCompileError("""
        newtype Nothing = Void
        func main() {}
        """)
    }
}
