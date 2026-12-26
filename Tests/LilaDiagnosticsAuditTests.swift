import XCTest
@testable import LilaCompiler

final class LilaDiagnosticsAuditTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    func testCompileErrorSpansPointToOffendingExpression() async throws {
        let source = """
        fn main() {
            let x: Int32 := "hi"
        }
        """
        await assertThrowsAsync(try await run(source)) { err in
            guard let compileErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError, got \(err)")
            }
            XCTAssertEqual(compileErr, .typeMismatch(expected: "Int32", actual: "String"))
            XCTAssertEqual(compileErr.span?.line, 2)
            XCTAssertEqual(compileErr.span?.column, 21)
            XCTAssertEqual(compileErr.span?.length, 4)
        }
    }

    func testBorrowLockConflictSpanAndSyntheticNameHygiene() async throws {
        let source = """
        fn main() {
            var xs := [1, 2, 3]
            let v := xs.iter()
            xs.add(4)
        }
        """
        await assertThrowsAsync(try await run(source)) { err in
            guard let compileErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError, got \(err)")
            }
            guard case .pointerError(let message) = compileErr.kind else {
                return XCTFail("Expected pointerError, got \(compileErr)")
            }
            XCTAssertTrue(message.contains("cannot mutate 'xs'"), "got: \(message)")
            XCTAssertFalse(message.contains("$__"), "leaked synthetic variable name: \(message)")
            XCTAssertEqual(compileErr.span?.line, 4)
            XCTAssertEqual(compileErr.span?.column, 5)
        }

        let iterSource = """
        open std.collections
        fn main() {
            var xs := [1, 2, 3]
            for x in xs.iter() {
                xs.add(4)
            }
        }
        """
        await assertThrowsAsync(try await run(iterSource)) { err in
            guard let compileErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError, got \(err)")
            }
            XCTAssertFalse(compileErr.description.contains("$__"), "got: \(compileErr.description)")
            XCTAssertFalse(compileErr.description.contains("__iter"), "got: \(compileErr.description)")
            XCTAssertEqual(compileErr.span?.line, 5)
            XCTAssertEqual(compileErr.span?.column, 9)
        }
    }

    func testRuntimeTrapSpansPointToOffendingExpression() async throws {
        let divSource = """
        fn main() {
            let x := 1 div 0
            println(x)
        }
        """
        await assertThrowsAsync(try await run(divSource)) { err in
            guard let runtimeErr = err as? LilaRuntimeError else {
                return XCTFail("Expected LilaRuntimeError, got \(err)")
            }
            XCTAssertEqual(runtimeErr, .divisionByZero)
            XCTAssertEqual(runtimeErr.span?.line, 2)
            XCTAssertEqual(runtimeErr.span?.column, 14)
            XCTAssertEqual(runtimeErr.span?.length, 7)
        }

        let overflowSource = """
        fn main() {
            let x: Int8 := 120
            let y: Int8 := 100
            let z := x + y
            println(z)
        }
        """
        await assertThrowsAsync(try await run(overflowSource)) { err in
            guard let runtimeErr = err as? LilaRuntimeError else {
                return XCTFail("Expected LilaRuntimeError, got \(err)")
            }
            XCTAssertEqual(runtimeErr, .integerOverflow)
            XCTAssertEqual(runtimeErr.span?.line, 4)
            XCTAssertEqual(runtimeErr.span?.column, 14)
            XCTAssertEqual(runtimeErr.span?.length, 5)
        }

        let conversionSource = """
        fn main() {
            let x: Int8 := Int8(999)
            println(x)
        }
        """
        await assertThrowsAsync(try await run(conversionSource)) { err in
            guard let runtimeErr = err as? LilaRuntimeError else {
                return XCTFail("Expected LilaRuntimeError, got \(err)")
            }
            XCTAssertEqual(runtimeErr, .conversionOverflow(from: "Int64", to: "Int8"))
            XCTAssertEqual(runtimeErr.span?.line, 2)
            XCTAssertEqual(runtimeErr.span?.column, 20)
        }

        let boundsSource = """
        fn main() {
            let a := [1, 2]
            println(a[5])
        }
        """
        await assertThrowsAsync(try await run(boundsSource)) { err in
            guard let runtimeErr = err as? LilaRuntimeError else {
                return XCTFail("Expected LilaRuntimeError, got \(err)")
            }
            XCTAssertEqual(runtimeErr, .trap("Array index out of bounds"))
            XCTAssertEqual(runtimeErr.span?.line, 3)
            XCTAssertEqual(runtimeErr.span?.column, 13)
            XCTAssertEqual(runtimeErr.span?.length, 4)
        }
    }

    func testDiagnosticsUseCanonicalTypeSpellingsAndHideSyntheticNames() async throws {
        let tupleSource = """
        fn main() {
            let p := (1, "a")
            let q: (Int32, String) := p
        }
        """
        await assertThrowsAsync(try await run(tupleSource)) { err in
            guard let compileErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError, got \(err)")
            }
            XCTAssertEqual(
                compileErr,
                .typeMismatch(expected: "(Int32, String)", actual: "(Int64, String)")
            )
            XCTAssertFalse(compileErr.description.contains("(Int,"), "got: \(compileErr.description)")
        }

        let genericSource = """
        struct Box<T> { v: T }
        fn grow<T>(x: T) {
            grow(Box(v: x))
        }
        fn main() { grow(1) }
        """
        await assertThrowsAsync(try await run(genericSource)) { err in
            guard let compileErr = err as? LilaCompileError else {
                return XCTFail("Expected LilaCompileError, got \(err)")
            }
            guard case .genericRecursionLimitExceeded(let name) = compileErr.kind else {
                return XCTFail("Expected genericRecursionLimitExceeded, got \(compileErr)")
            }
            XCTAssertTrue(name.hasPrefix("Box<Box<"), "got: \(name)")
            XCTAssertFalse(compileErr.description.contains("__mono"), "got: \(compileErr.description)")
            XCTAssertFalse(compileErr.description.contains("__Tuple"), "got: \(compileErr.description)")
        }

        // Defensive formatting for any diagnostic value constructed with an internal name.
        XCTAssertFalse(LilaCompileError.undefinedVariable("$__iter_coll#7").description.contains("$__"))
        XCTAssertFalse(LilaCompileError.undefinedVariable("$__iter_coll#7").description.contains("#7"))
        XCTAssertFalse(LilaCompileError.pointerError("__op_add_2 failed").description.contains("__op_"))
        XCTAssertTrue(LilaCompileError.pointerError("__op_add_2 failed").description.contains("operator +"))
        XCTAssertFalse(LilaCompileError.undefinedFunction("fn#1").description.contains("fn#"))
        XCTAssertFalse(LilaRuntimeError.undefinedFunction("fn#1").description.contains("fn#"))
    }

    func testTupleReflectionUsesCanonicalScalarSpellings() async throws {
        let source = """
        comptime {
            if reflect.name((Int, String)) != "(Int64, String)" { compileError("tuple name") }
            if reflect.name(reflect.tupleElement((Int, String), 0)) != "Int64" { compileError("element") }
        }
        fn main() {}
        """
        try await assertEqualAsync(try await run(source), "")
    }
}
