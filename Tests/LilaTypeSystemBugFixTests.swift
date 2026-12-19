import XCTest
@testable import LilaCompiler

final class LilaTypeSystemBugFixTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (LilaCompileError) -> Void
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            check(compileError)
        }
    }

    // MARK: - Invocation unification effects/purity

    func testUnifyInvocationChecksEffectsAndPurity() {
        var bindings: [String: LilaType] = [:]
        XCTAssertFalse(LilaTypeChecker.unifyType(
            pattern: .invocation(returnType: .custom("T"), effects: .none, isPure: true),
            concrete: .invocation(returnType: .int64, effects: .ioConsole, isPure: false),
            typeParamNames: ["T"],
            bindings: &bindings
        ))
        XCTAssertTrue(bindings.isEmpty)

        bindings = [:]
        XCTAssertFalse(LilaTypeChecker.unifyType(
            pattern: .invocation(returnType: .custom("T"), effects: .none, isPure: true),
            concrete: .invocation(returnType: .int64, effects: .none, isPure: false),
            typeParamNames: ["T"],
            bindings: &bindings
        ))
        XCTAssertTrue(bindings.isEmpty)

        bindings = [:]
        XCTAssertTrue(LilaTypeChecker.unifyType(
            pattern: .invocation(returnType: .custom("T"), effects: .ioConsole, isPure: false),
            concrete: .invocation(returnType: .int64, effects: .none, isPure: true),
            typeParamNames: ["T"],
            bindings: &bindings
        ))
        XCTAssertEqual(bindings["T"], .int64)
    }

    // MARK: - Operator-requirement modifiers

    func testTakeOperatorRequirementMatchesTakeImplementation() async throws {
        let source = """
        typespec TakeAddable = object {
            operator +(a: Self, take b: single const ptr Self) -> Self
        }

        object Totals implements TakeAddable {
            public let value: Int
            public fn init(value: Int) { self.value := value }
            public operator +(a: Self, take b: single const ptr Self) -> Self {
                return a
            }
        }
        fn main() {}
        """
        try await assertEqualAsync(try await run(source), "")
    }

    func testOperatorRequirementModifierMismatchIsRejected() async {
        let source = """
        typespec TakeAddable = object {
            operator +(a: Self, b: single const ptr Self) -> Self
        }

        object Totals implements TakeAddable {
            public let value: Int
            public fn init(value: Int) { self.value := value }
            public operator +(a: Self, take b: single const ptr Self) -> Self {
                return a
            }
        }
        fn main() {}
        """
        await assertCompileError(source) { error in
            XCTAssertEqual(error, .conformanceViolation(
                type: "Totals",
                typespec: "TakeAddable",
                reason: "parameter 2 of operator '+' 'take' modifier does not match requirement"
            ))
        }
    }

    func testBuiltInOperatorRejectsMutableRequirement() async {
        let source = """
        typespec MutableAddable = object {
            operator +(var a: Self, b: Self) -> Self
        }
        fn sum<T: MutableAddable>(a: T, b: T) -> T { return a + b }
        fn main() { println(sum(1, 2)) }
        """
        await assertCompileError(source) { error in
            XCTAssertEqual(error, .constraintNotSatisfied(type: "Int64", constraint: "MutableAddable", param: "T"))
        }
    }


    // MARK: - Behavior typespec associated types in named args

    func testBehavioralAssociatedTypeInNamedConstraint() async throws {
        let source = """
        struct Box<T> {
            value: T
        }

        typespec Boxed<T> = object {
            fn get() -> T
        }

        object IntBox implements Boxed<Int> {
            public let value: Int
            public fn init(value: Int) { self.value := value }
            public fn get() -> Int { return self.value }
        }

        typespec BoxedInt = object {
            type Item
            type Container: Boxed<Item>
            fn make(value: Item) -> Container
        }

        object IntBoxFactory implements BoxedInt {
            type Item = Int
            type Container = IntBox
            public fn init() {}
            public fn make(value: Int) -> IntBox { return IntBox(value: value) }
        }

        fn main() {
            let factory := IntBoxFactory()
            println(factory.make(value: 42).get())
        }
        """
        try await assertEqualAsync(try await run(source), "42\n")
    }

    // MARK: - Abstract generic monomorphization parity

    func testAbstractGenericObjectInitializerAndDefaultsSubstituteTypeParams() async throws {
        let source = """
        object Box<Item> {
            public let value: Item
            public var fallback: Item
            public fn init(value: Item, fallback: Item) {
                self.value := value
                self.fallback := fallback
            }
            public fn current() -> Item { return self.value }
            public fn backup() -> Item { return self.fallback }
        }

        fn readFirst<T>(value: T, fallback: T) -> T {
            let box := Box<T>(value: value, fallback: fallback)
            return box.current()
        }

        fn main() {
            println(readFirst(7, 9))
        }
        """
        try await assertEqualAsync(try await run(source), "7\n")
    }
}
