import XCTest
@testable import LilaCompiler

final class LilaCodeHealthFixes20270101Tests: LilaTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    func testObjectInitReassignmentDropsOnlyInitializedValues() async throws {
        let source = """
        struct Track {
            id: Int
            deinit {
                println("drop:" ++ std.convert.intToString(self.id))
            }
        }
        object Holder {
            var t: Track
            public fn init(flag: Bool) {
                if flag {
                    self.t := Track(id: 1)
                } else {
                    self.t := Track(id: 3)
                }
                self.t := Track(id: 2)
            }
            @effects(Pure) public fn id() -> Int = self.t.id
        }
        fn main() {
            let a := Holder(flag: true)
            let b := Holder(flag: false)
            println(a.id() + b.id())
        }
        """
        let vm = try await LilaRunner.runAndCaptureIO(source: source)
        XCTAssertEqual(vm.stdout, "drop:1\ndrop:3\n4\ndrop:2\ndrop:2\n")
        let c = try LilaCBackend.compileAndRun(source: source)
        XCTAssertEqual(c.exitCode, 0, c.stderr)
        XCTAssertEqual(c.stdout, vm.stdout)
    }

    func testEarlyUnionAndTypespecValidationSpansUseUserDeclaration() async throws {
        let unionSource = """
        synchronized object Counter {
            isolated var n: Int := 0
            public fn get() -> Int = self.n
        }
        union Holder = | Some(value: sync mut ptr Counter) | None {
            @lifetime(self)
            public fn bad<U>(x: U) -> view Holder = self
        }
        fn main() {}
        """
        do {
            try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: unionSource)])
            XCTFail("Expected compile error")
        } catch let error as LilaCompileError {
            guard case .pointerError(let message) = error.kind else {
                return XCTFail("Expected pointerError, got \\(error)")
            }
            XCTAssertTrue(message.contains("sync-bearing union"))
            let span = try XCTUnwrap(error.span)
            XCTAssertEqual(span.line, 5)
            XCTAssertEqual(span.column, 1)
        }

        let typespecSource = """
        typespec S = object { fn f<local? T: Number>(x: T) -> Int }
        fn main() {}
        """
        do {
            try LilaRunner.checkOnly(files: [LilaSourceFile(name: "main.lila", source: typespecSource)])
            XCTFail("Expected compile error")
        } catch let error as LilaCompileError {
            guard case .pointerError(let message) = error.kind else {
                return XCTFail("Expected pointerError, got \\(error)")
            }
            XCTAssertTrue(message.contains("Escapable"))
            let span = try XCTUnwrap(error.span)
            XCTAssertEqual(span.line, 1)
            XCTAssertEqual(span.column, 1)
        }
    }

    func testGenericDefaultEffectsValidatedEagerlyAgainstImplementorHeader() async throws {
        let source = """
        typespec S = object {
            fn req() -> Int
            @effects(Pure) fn m<U>(x: U) -> Int = self.req()
        }
        object Impl implements S {
            @effects(IO.Console) public fn req() -> Int { println("x"); return 1 }
        }
        fn main() {}
        """
        do {
            _ = try await run(source)
            XCTFail("Expected pure violation")
        } catch let error as LilaCompileError {
            guard case .pureViolation = error.kind else {
                return XCTFail("Expected pureViolation, got \\(error)")
            }
        }
    }

    func testStaticGenericInvocationAndConsumedMutationLockRelease() async throws {
        let source = """
        open std.parallel { scopedJoin2 }
        object Builder {
            @effects(Pure)
            public static fn id<U>(x: U) -> U = x
        }
        object Counter {
            var n: Int := 0
            public fn init() {}
            @effects(Contained)
            public mutating fn inc(d: Int) -> Int {
                self.n := self.n + d
                return self.n
            }
            @effects(Pure) public fn get() -> Int = self.n
        }
        fn main() {
            var c := Counter()
            let inv := invocation c.inc(1)
            let a := execute(take inv)
            let b := execute(invocation c.inc(2))
            let (x, y) := scopedJoin2(
                invocation Builder.id<Int>(4),
                invocation Builder.id<Int>(5)
            )
            println(a + b + c.get() + x + y)
        }
        """
        let out = try await run(source)
        XCTAssertEqual(out, "16\n")
    }
}
