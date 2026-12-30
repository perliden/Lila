import XCTest
@testable import LilaCompiler

final class LilaDiagnosticSpanPrecisionTests: LilaTestCase {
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

    private static func runtimeError(_ source: String) async -> LilaRuntimeError? {
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: source)
            return nil
        } catch let error as LilaRuntimeError {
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
        struct Holder { cb: single const ptr @effects(Pure) (Int) -> Int }
        @effects(Pure) fn inc(x: Int) -> Int = x + 1
        @effects(Contained) fn useHolder(take h: Holder) -> Int { return 0 }
        fn main() {
            let h := Holder(cb: inc)
            let t := std.threads.launch(invocation useHolder(take h))
            println(std.threads.join(take t))
        }
        """
        let maybeStdlibErr = await Self.compileError(stdlibGeneric)
        let stdlibErr = try XCTUnwrap(maybeStdlibErr)
        guard case .comptimeError(let message) = stdlibErr.kind else {
            return XCTFail("Expected comptimeError, got \(stdlibErr)")
        }
        XCTAssertTrue(message.contains("cannot cross threads"), "got: \(message)")
        let stdlibSpan = try XCTUnwrap(stdlibErr.span)
        XCTAssertNil(stdlibSpan.file)
        XCTAssertEqual(stdlibSpan.line, 6)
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
        async let first = Self.compileError(firstSource)
        async let second = Self.compileError(secondSource)
        let firstValue = await first
        let secondValue = await second
        let firstErr = try XCTUnwrap(firstValue)
        let secondErr = try XCTUnwrap(secondValue)
        XCTAssertEqual(firstErr, secondErr)
        XCTAssertEqual(firstErr.span?.line, 2)
        XCTAssertEqual(firstErr.span?.column, 22)
        XCTAssertEqual(secondErr.span?.line, 4)
        XCTAssertEqual(secondErr.span?.column, 22)
        XCTAssertNotEqual(firstErr.span, secondErr.span)
    }

    func testConcurrentRuntimeTrapSpansAreIsolatedPerErrorInstance() async throws {
        let firstSource = """
        fn main() {
            let bad := 1 div 0
        }
        """
        let secondSource = """
        fn main() {
            let pad := 1
            let bad := 1 div 0
        }
        """
        async let first = Self.runtimeError(firstSource)
        async let second = Self.runtimeError(secondSource)
        let firstValue = await first
        let secondValue = await second
        let firstErr = try XCTUnwrap(firstValue)
        let secondErr = try XCTUnwrap(secondValue)
        XCTAssertEqual(firstErr, .divisionByZero)
        XCTAssertEqual(secondErr, .divisionByZero)
        XCTAssertEqual(firstErr.span?.line, 2)
        XCTAssertEqual(secondErr.span?.line, 3)
        XCTAssertNotEqual(firstErr.span, secondErr.span)
    }

    func testManualDiagnosticHasNoSpanWithoutProducedLocation() {
        XCTAssertNil(LilaCompileError.typeMismatch(expected: "Bool", actual: "String").span)
        XCTAssertNil(LilaRuntimeError.divisionByZero.span)
    }

    func testManualDiagnosticsDoNotCollideWithPreviouslyObservedSpans() async throws {
        let compileSource = """
        fn main() {
            let bad: Bool := missing
        }
        """
        let observedCompileValue = await Self.compileError(compileSource)
        let observedCompile = try XCTUnwrap(observedCompileValue)
        XCTAssertNotNil(observedCompile.span)
        let manualCompile = LilaCompileError.undefinedVariable("missing")
        XCTAssertEqual(manualCompile, observedCompile)
        XCTAssertNil(manualCompile.span)
        XCTAssertNotNil(observedCompile.span)

        let runtimeSource = """
        fn main() {
            let bad := 1 div 0
        }
        """
        let observedRuntimeValue = await Self.runtimeError(runtimeSource)
        let observedRuntime = try XCTUnwrap(observedRuntimeValue)
        XCTAssertNotNil(observedRuntime.span)
        let manualRuntime = LilaRuntimeError.divisionByZero
        XCTAssertEqual(manualRuntime, observedRuntime)
        XCTAssertNil(manualRuntime.span)
        XCTAssertNotNil(observedRuntime.span)
    }

    func testRepeatedSpanQueriesAreStable() async throws {
        let compileSource = """
        fn main() {
            let bad: Bool := 1 + 2
        }
        """
        let compileErrValue = await Self.compileError(compileSource)
        let compileErr = try XCTUnwrap(compileErrValue)
        let compileSpan = try XCTUnwrap(compileErr.span)
        XCTAssertEqual(compileErr.span, compileSpan)
        XCTAssertEqual(compileErr.span, compileSpan)
        XCTAssertEqual(compileErr.span?.line, 2)
        XCTAssertEqual(compileErr.span?.column, 22)
        XCTAssertEqual(compileErr.span?.length, 5)

        let runtimeSource = """
        fn main() {
            let bad := 1 div 0
        }
        """
        let runtimeErrValue = await Self.runtimeError(runtimeSource)
        let runtimeErr = try XCTUnwrap(runtimeErrValue)
        let runtimeSpan = try XCTUnwrap(runtimeErr.span)
        XCTAssertEqual(runtimeErr.span, runtimeSpan)
        XCTAssertEqual(runtimeErr.span, runtimeSpan)
        XCTAssertEqual(runtimeErr.span?.line, 2)
        XCTAssertEqual(runtimeErr.span?.column, 16)
    }

    func testLocatedCompileErrorSpanSurvivesTaskBoundary() async throws {
        let source = """
        fn main() {
            let bad: Bool := 1 + 2
        }
        """
        let task = Task.detached { () async -> LilaCompileError? in
            do {
                _ = try await LilaRunner.runAndCaptureOutput(source: source)
                return nil
            } catch let error as LilaCompileError {
                return error
            } catch {
                return nil
            }
        }
        let value = await task.value
        let err = try XCTUnwrap(value)
        XCTAssertEqual(err, .typeMismatch(expected: "Bool", actual: "Int64"))
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 2)
        XCTAssertEqual(span.column, 22)
        XCTAssertEqual(span.length, 5)
    }

    func testLocatedRuntimeErrorSpanSurvivesThreadErrorWrapping() async throws {
        let source = """
        fn failSoon() -> Int {
            let x := 0
            return 10 div x
        }
        fn main() {
            let h := std.threads.launch(invocation failSoon())
            println(std.threads.join(take h))
        }
        """
        let maybeErr = await Self.runtimeError(source)
        let err = try XCTUnwrap(maybeErr)
        guard case .threadError(thread: let thread, message: let message) = err.kind else {
            return XCTFail("Expected threadError, got \(err)")
        }
        XCTAssertTrue(thread.hasPrefix("LiThread-"))
        XCTAssertTrue(message.contains("division by zero"), "got: \(message)")
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 3)
        XCTAssertEqual(span.column, 12)
        XCTAssertEqual(span.length, 8)
    }
}
