import XCTest
@testable import LilaCompiler

final class LilaHeaderDiagnosticSpanTests: LilaTestCase {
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

    private func assertCompileSpan(
        _ source: String,
        expectedError: LilaCompileError,
        line: Int,
        column: Int,
        length: Int,
        file: StaticString = #filePath,
        testLine: UInt = #line
    ) async throws {
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr, file: file, line: testLine)
        XCTAssertEqual(err, expectedError, file: file, line: testLine)
        let span = try XCTUnwrap(err.span, "expected span for \(err)", file: file, line: testLine)
        XCTAssertEqual(span.line, line, file: file, line: testLine)
        XCTAssertEqual(span.column, column, file: file, line: testLine)
        XCTAssertEqual(span.length, length, file: file, line: testLine)
    }

    func testInvalidGenericArgumentInFunctionParameterAndReturnUseArgumentSpan() async throws {
        try await assertCompileSpan(
            """
            open std.collections
            fn takeNeg(x: FixedArray<Int, -2>) {}
            fn main() {}
            """,
            expectedError: .comptimeError("FixedArray size N must be non-negative"),
            line: 2,
            column: 31,
            length: 2
        )
        try await assertCompileSpan(
            """
            open std.collections
            fn bad() -> FixedArray<Int, -2> { return FixedArray<Int, -2>() }
            fn main() {}
            """,
            expectedError: .comptimeError("FixedArray size N must be non-negative"),
            line: 2,
            column: 29,
            length: 2
        )
    }

    func testUnknownTypesInStructFieldParameterAndReturnUseTypeSpans() async throws {
        try await assertCompileSpan(
            """
            struct Box {
                value: MissingField
            }
            fn main() {}
            """,
            expectedError: .undefinedType("MissingField"),
            line: 2,
            column: 12,
            length: 12
        )
        try await assertCompileSpan(
            """
            fn take(x: MissingParam) {}
            fn main() {}
            """,
            expectedError: .undefinedType("MissingParam"),
            line: 1,
            column: 12,
            length: 12
        )
        try await assertCompileSpan(
            """
            fn give() -> MissingReturn { return 1 }
            fn main() {}
            """,
            expectedError: .undefinedType("MissingReturn"),
            line: 1,
            column: 14,
            length: 13
        )
        try await assertCompileSpan(
            """
            fn main() {
                let x: MissingLocal := 1
            }
            """,
            expectedError: .undefinedType("MissingLocal"),
            line: 2,
            column: 12,
            length: 12
        )
    }

    func testDuplicateParameterSyntaxErrorHasExactNameSpan() {
        let source = """
        fn dup(a: Int, a: Int) {}
        fn main() {}
        """
        do {
            _ = try parseLila(source: source)
            XCTFail("Expected duplicate parameter parse error")
        } catch let error as LilaParseError {
            XCTAssertTrue(error.message.contains("duplicate parameter name 'a'"), "got: \(error.message)")
            let span = error.span
            XCTAssertEqual(span?.line, 1)
            XCTAssertEqual(span?.column, 16)
            XCTAssertEqual(span?.length, 1)
        } catch {
            XCTFail("Expected LilaParseError, got \(error)")
        }
    }

    func testDuplicateDeclarationUsesSecondDeclarationNameSpan() async throws {
        try await assertCompileSpan(
            """
            fn helper() {}
            fn helper() {}
            fn main() {}
            """,
            expectedError: .duplicateDeclaration("helper"),
            line: 2,
            column: 4,
            length: 6
        )
    }

    func testBadGenericAliasAndTypeArgumentsUseUsageSpans() async throws {
        try await assertCompileSpan(
            """
            alias Bad = Int
            struct S { f: Bad<Int> }
            fn main() {}
            """,
            expectedError: .genericArgumentCountMismatch(name: "Int64", expected: 0, actual: 1),
            line: 2,
            column: 15,
            length: 8
        )
        try await assertCompileSpan(
            """
            alias Bad<T> = Missing<T>
            fn main() {}
            """,
            expectedError: .undefinedType("Missing"),
            line: 1,
            column: 16,
            length: 10
        )
        try await assertCompileSpan(
            """
            struct Box<T> { v: T }
            alias Bad = Box<Int, Int>
            fn main() {}
            """,
            expectedError: .genericArgumentCountMismatch(name: "Box", expected: 1, actual: 2),
            line: 2,
            column: 13,
            length: 13
        )
    }

    func testGenericArgumentCountMismatchUsesUsageNotTypeDeclaration() async throws {
        try await assertCompileSpan(
            """
            struct Box<T> { v: T }
            fn f(x: Box<Int, Int>) {}
            fn main() {}
            """,
            expectedError: .genericArgumentCountMismatch(name: "Box", expected: 1, actual: 2),
            line: 2,
            column: 9,
            length: 13
        )
        try await assertCompileSpan(
            """
            struct Box<T> { v: T }
            fn f() -> Box<Int, Int> { return Box<Int, Int>(v: 1) }
            fn main() {}
            """,
            expectedError: .genericArgumentCountMismatch(name: "Box", expected: 1, actual: 2),
            line: 2,
            column: 11,
            length: 13
        )
    }

    func testObjectFieldAndInitializerHeaderSpans() async throws {
        try await assertCompileSpan(
            """
            object Obj {
                let value: MissingObjField
                public fn init() {}
            }
            fn main() {}
            """,
            expectedError: .undefinedType("MissingObjField"),
            line: 2,
            column: 16,
            length: 15
        )
        try await assertCompileSpan(
            """
            object Obj {
                public fn init(x: MissingInitParam) {}
            }
            fn main() {}
            """,
            expectedError: .undefinedType("MissingInitParam"),
            line: 2,
            column: 23,
            length: 16
        )
    }

    func testInvalidAliasAndNewtypeTargetSpans() async throws {
        try await assertCompileSpan(
            """
            let x := 42
            alias Bad = x
            fn main() {}
            """,
            expectedError: .invalidAliasTarget(
                alias: "Bad",
                target: "x",
                reason: "variables and constants cannot be aliased"
            ),
            line: 2,
            column: 13,
            length: 1
        )
        try await assertCompileSpan(
            """
            newtype N = MissingNewtype
            fn main() {}
            """,
            expectedError: .undefinedType("MissingNewtype"),
            line: 1,
            column: 13,
            length: 14
        )
    }

    func testMissingStrictnessDocumentationUsesDeclarationNameSpan() async throws {
        try await assertCompileSpan(
            """
            @strictness(laborious)
            module M {
                @sideEffects(Pure)
                public fn foo() {}
            }
            fn main() {}
            """,
            expectedError: .strictnessMissingDocumentation(kind: "function", name: "M.foo"),
            line: 4,
            column: 15,
            length: 3
        )
    }

    func testMissingSideEffectsUsesDeclarationNameSpan() async throws {
        let source = """
        @strictness(laborious)
        public fn foo() {}
        fn main() {}
        """
        let maybeErr = await Self.compileError(source)
        let err = try XCTUnwrap(maybeErr)
        guard case .strictnessMissingSideEffects(let target, _) = err.kind else {
            return XCTFail("Expected strictnessMissingSideEffects, got \(err)")
        }
        XCTAssertTrue(target.hasSuffix("foo"), "target: \(target)")
        let span = try XCTUnwrap(err.span)
        XCTAssertEqual(span.line, 2)
        XCTAssertEqual(span.column, 11)
        XCTAssertEqual(span.length, 3)
    }

    func testPublicSignatureExposureUsesExactTypeSpan() async throws {
        let leakMod = LilaSourceFile(name: "leak.lila", source: """
        module Leak

        struct Secret { code: Int }

        public fn expose() -> Optional<Secret> {
            return None
        }
        """)
        let leakMain = LilaSourceFile(name: "main.lila", source: "fn main() {}")
        do {
            _ = try await LilaRunner.runAndCaptureOutput(files: [leakMod, leakMain])
            XCTFail("Expected public signature visibility error")
        } catch let error as LilaCompileError {
            XCTAssertEqual(
                error,
                .publicSignatureExposesLessVisibleType(declaration: "Leak.expose", type: "Leak.Secret")
            )
            let span = try XCTUnwrap(error.span)
            XCTAssertEqual(span.line, 5)
            XCTAssertEqual(span.column, 32)
            XCTAssertEqual(span.length, 6)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)")
        }
    }
}
