import XCTest
@testable import LilaCompiler

private final class CodeHealthOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ value: String) {
        lock.lock()
        text += value
        lock.unlock()
    }

    func read() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
    func testEscapingPointerIntoMaterializedTemporaryBufferRejected() throws {
        let capacity = LoweredExpr(id: LoweredExprID(0), kind: .int64(1))
        let alloc = LoweredExpr(
            id: LoweredExprID(1),
            kind: .intrinsicCall(name: "__bufAlloc", typeArgs: [.int64], args: [capacity])
        )
        let index = LoweredExpr(id: LoweredExprID(2), kind: .int64(0))
        let ptr = LoweredExpr(
            id: LoweredExprID(3),
            kind: .intrinsicCall(name: "__bufAt", typeArgs: [.int64], args: [alloc, index])
        )
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .void,
            body: [
                .letDecl(
                    visibility: .private,
                    name: "p",
                    type: .pointer(.local(isMutable: false), .int64),
                    value: ptr
                ),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .void
        )
        XCTAssertThrowsError(try LilaIRLowerer.lowerProgram(program)) { error in
            guard case LilaIRLowererError.unsupportedConstruct(let message) = error else {
                return XCTFail("Expected unsupportedConstruct, got \(error)")
            }
            XCTAssertTrue(message.contains("temporary buffer"), "unexpected message: \(message)")
        }
    }
}

final class LilaCodeHealthRegressionTests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        matching check: (LilaCompileError) -> Bool,
        expectedDescription: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileErr = error as? LilaCompileError, check(compileErr) else {
                XCTFail("Expected \(expectedDescription), got: \(error)", file: file, line: line)
                return
            }
        }
    }

    func testStructDeinitInIsolatedObjectWhereClauseHasLinkContext() async throws {
        let source = """
        isolated object Box {
            var count: Int := 0
            public fn init() {}
            public fn run() -> Int {
                let holder := Holder(v: 3)
                return holder.v
            }
        } where {
            struct Item { v: Int }
            struct Holder {
                v: Int
                deinit {
                    let n: link Item := Item(v: 7)
                    println(n.v)
                }
            }
        }
        fn main() {
            println(Box().run())
        }
        """
        try await assertEqualAsync(try await run(source), "7\n3\n")
    }

    func testIsolatedWhereHelperConstructsPlainWhereStruct() async throws {
        let source = """
        isolated object Box {
            public fn init() {}
            public fn run() -> Int = helper()
        } where {
            struct Point { v: Int }
            fn helper() -> Int {
                let p := Point(v: 5)
                return p.v
            }
        }
        fn main() {
            println(Box().run())
        }
        """
        try await assertEqualAsync(try await run(source), "5\n")
    }

    func testNestedAmbiguousPatternIdentifierReportsAmbiguousName() async {
        let source = """
        union Shape = | Dot | Circle(r: Int)
        union Outer = | Wrap(v: Shape) | Nothing
        @sideEffects(Pure) fn Dot() -> Int = 42
        fn main() {
            let o: Outer := Outer.Nothing
            match o {
                Wrap(Dot) => {}
                Wrap(Circle(r)) => {}
                Nothing => {}
            }
        }
        """
        await assertCompileError(
            source,
            matching: { error in
                if case .ambiguousName(let name, let candidates) = error.kind {
                    return name == "Dot" && candidates.contains("variant of 'Shape'")
                }
                return false
            },
            expectedDescription: "ambiguousName"
        )
    }

    func testFunctionArgumentTemporaryDroppedWhenLaterArgumentTraps() async {
        let source = """
        struct Res {
            id: Int
            deinit { println("res") }
        }
        @sideEffects(Pure) fn boom() -> Int {
            panic("boom")
            return 0
        }
        fn use(r: Res, n: Int) {}
        fn main() {
            use(Res(id: 1), boom())
        }
        """
        let box = CodeHealthOutputBox()
        let host = LilaRuntimeHost(output: { box.append($0) })
        let runner = LilaRunner(runtimeHost: host)
        do {
            _ = try await runner.run(files: [LilaSourceFile(name: "main.lila", source: source)])
            XCTFail("Expected runtime trap")
        } catch {
            XCTAssertEqual(error as? LilaRuntimeError, .trap("boom"))
        }
        XCTAssertEqual(box.read(), "res\n")
    }

    func testCapturedNestedFunctionInvocationRejectedDuringTyping() async {
        let source = """
        fn main() {
            fn inner() -> Int = 3
            fn outer() -> Int = inner()
            let inv := invocation inner()
        }
        """
        await assertCompileError(
            source,
            matching: { error in
                if case .invalidInvocation(let message) = error.kind {
                    return message.contains("captured")
                }
                return false
            },
            expectedDescription: "invalidInvocation"
        )
    }
    func testEscapingPointerIntoMaterializedTemporaryBufferRejected() throws {
        let capacity = LoweredExpr(id: LoweredExprID(0), kind: .int64(1))
        let alloc = LoweredExpr(
            id: LoweredExprID(1),
            kind: .intrinsicCall(name: "__bufAlloc", typeArgs: [.int64], args: [capacity])
        )
        let index = LoweredExpr(id: LoweredExprID(2), kind: .int64(0))
        let ptr = LoweredExpr(
            id: LoweredExprID(3),
            kind: .intrinsicCall(name: "__bufAt", typeArgs: [.int64], args: [alloc, index])
        )
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .void,
            body: [
                .letDecl(
                    visibility: .private,
                    name: "p",
                    type: .pointer(.local(isMutable: false), .int64),
                    value: ptr
                ),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .void
        )
        XCTAssertThrowsError(try LilaIRLowerer.lowerProgram(program)) { error in
            guard case LilaIRLowererError.unsupportedConstruct(let message) = error else {
                return XCTFail("Expected unsupportedConstruct, got \(error)")
            }
            XCTAssertTrue(message.contains("temporary buffer"), "unexpected message: \(message)")
        }
    }
}
