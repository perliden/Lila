import XCTest
@testable import LilaCompiler

final class LilaDiagnosticSpanPrecisionTests: XCTestCase {
    private static func compileError(_ source: String) async -> LilaCompileError? {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            return nil
        } catch let error as LilaCompileError {
            return error
        } catch {
            return nil
        }
    }

    func testRepeatedIdenticalSubexpressionsResolveSecondOccurrence() async throws {
        let source = """
        fn main() {
            let ok := 1 + 2
            let bad: Bool := 1 + 2
        }
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 3)
        XCTAssertEqual(span.column, 22)
        XCTAssertEqual(span.length, 5)
    }

    func testRepeatedIdenticalCallsResolveSecondOccurrence() async throws {
        let source = """
        fn identity(x: Int64) -> Int64 { return x }
        fn main() {
            let ok := identity(7)
            let bad: Bool := identity(7)
        }
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 4)
        XCTAssertEqual(span.column, 22)
        XCTAssertEqual(span.length, 11)
    }

    func testGenericInstantiationCheckedOutOfSourceOrderUsesDeclarationSpan() async throws {
        let source = """
        fn first<T>(x: T) -> T {
            let repeated := 1 + 2
            let bad: Bool := x
            return x
        }
        fn second<T>(x: T) -> T {
            let repeated := 1 + 2
            let bad: Bool := x
            return x
        }
        fn main() {
            let a := second(1)
            let b := first(2)
        }
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "T"))
        let span = try XCTUnwrap(err.span)
        // Calls are source-ordered `second` then `first`; the generic body error must
        // still resolve inside `second`'s declaration rather than the caller or sibling.
        XCTAssertEqual(span.line, 3)
        XCTAssertEqual(span.column, 22)
    }


    func testMonomorphizedGenericComptimeErrorsUseInstantiatedDeclaration() async throws {
        let source = """
        fn first<T>(x: T) -> Int {
            comptime {
                if reflect.name(T) == "String" { compileError("bad") }
            }
            return 0
        }
        fn second<T>(x: T) -> Int {
            comptime {
                if reflect.name(T) == "String" { compileError("bad") }
            }
            return 0
        }
        fn main() {
            println(second<String>("x"))
        }
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .comptimeError("bad"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 9)
        XCTAssertEqual(span.column, 42)
    }


    func testRepeatedIdenticalExpressionsInSameStatementResolveSecondChild() async throws {
        let source = """
        struct Pair {
            a: Int64
            b: Bool
        }
        fn make() -> Pair {
            return Pair(a: 1 + 2, b: 1 + 2)
        }
        fn main() { let _ := make() }
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 6)
        XCTAssertEqual(span.column, 30)
        XCTAssertEqual(span.length, 5)
    }

    func testRuntimeTrapUsesExecutedOccurrenceSpan() async throws {
        let source = """
        fn main() {
            if false {
                let skipped := 1 div 0
                println(skipped)
            }
            let bad := 1 div 0
            println(bad)
        }
        """
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            XCTFail("Expected runtime division by zero")
        } catch let error as LilaRuntimeError {
            XCTAssertEqual(error, .divisionByZero)
            let span = try XCTUnwrap(error.span)
            XCTAssertEqual(span.line, 6)
            XCTAssertEqual(span.column, 16)
            XCTAssertEqual(span.length, 7)
        }
    }

    func testDirectAndStdlibGenericComptimeErrorsCarryExactSpans() async throws {
        let direct = """
        fn main() {
            comptime {
                let x := 1
                compileError("boom")
            }
        }
        """
        let maybeDirectErr = await Self.compileError(direct)
        let directErr = try XCTUnwrap(maybeDirectErr)
        XCTAssertEqual(directErr, .comptimeError("boom"))
        let directSpan = try XCTUnwrap(directErr.span)
        XCTAssertEqual(directSpan.line, 4)
        XCTAssertEqual(directSpan.column, 9)

        let stdlibGeneric = """
        struct Box { val: Int }
        fn read(p: view Box) -> Int { return p.val }
        fn main() {
            let x := Box(val: 10)
            let h := std.threads.launch(invocation read(x))
            println(std.threads.join(take h))
        }
        """
        let maybeStdlibErr = await Self.compileError(stdlibGeneric)
        let stdlibErr = try XCTUnwrap(maybeStdlibErr)
        guard case .comptimeError(let message) = stdlibErr else {
            return XCTFail("Expected comptimeError, got \(stdlibErr)")
        }
        XCTAssertTrue(message.contains("local borrow cannot cross threads"), "got: \(message)")
        let stdlibSpan = try XCTUnwrap(stdlibErr.span)
        XCTAssertNil(stdlibSpan.file)
        XCTAssertEqual(stdlibSpan.line, 5)
        XCTAssertEqual(stdlibSpan.column, 14)
    }


    func testTopLevelStdlibComptimeCompileErrorHasCallSiteSpan() async throws {
        let source = """
        comptime { std.assert.staticAssert(false, "boom static") }
        fn main() {}
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        XCTAssertEqual(err, .comptimeError("boom static"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 1)
        XCTAssertEqual(span.column, 12)
        XCTAssertEqual(span.length, 45)
    }

    func testConcurrentCompilationsIsolateEqualDiagnosticSpans() async throws {
        let firstSource = """
        fn main() {
            let bad: Bool := missing
        }
        """
        let secondSource = """
        fn main() {
            let pad := 1
            let pad2 := 2
            let bad: Bool := missing
        }
        """
        async let firstLine: Int? = {
            let error = await Self.compileError(firstSource)
            return error?.span?.line
        }()
        async let secondLine: Int? = {
            let error = await Self.compileError(secondSource)
            return error?.span?.line
        }()
        let lines = await (firstLine, secondLine)
        XCTAssertEqual(lines.0, 2)
        XCTAssertEqual(lines.1, 4)
    }

    func testManualDiagnosticHasNoSpanWithoutProducedLocation() {
        XCTAssertNil(LilaCompileError.typeMismatch(expected: "Bool", actual: "String").span)
        XCTAssertNil(LilaRuntimeError.divisionByZero.span)
    }
}
