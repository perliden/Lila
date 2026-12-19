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

        bindings = [:]
        XCTAssertFalse(LilaTypeChecker.unifyType(
            pattern: .invocation(returnType: .custom("T"), effects: .none, isPure: true),
            concrete: .invocation(returnType: .int64, effects: .none, isPure: false),
            typeParamNames: ["T"],
            bindings: &bindings
        ))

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

    // MARK: - Comptime-parameter call lifetime validation

    func testComptimeParameterCallRejectsSyncMutPtrLifetimeBorrow() async {
        let source = """
        synchronized object Counter {
            isolated var count: Int := 0
            public fn init() {}
            @sideEffects(none) public fn get() -> Int { return self.count }
        }
        @sideEffects(none)
        fn makeCounter() -> sync mut ptr Counter { return Counter() }
        @lifetime(p)
        fn peek<comptime N: Int>(p: sync mut ptr Counter) -> view Int { panic("unused") }
        fn main() {
            let c := makeCounter()
            let _ := peek<1>(c)
        }
        """
        await assertCompileError(source) { error in
            XCTAssertEqual(error, .pointerError("cannot derive a borrowed view through 'sync mut ptr' parameter 'p'"))
        }
    }

    // MARK: - Closure annotation validation in eager statement-where

    func testEagerStatementWhereClosureRejectsGlobalsAnnotation() async {
        let source = """
        fn main() {
            let _ := f()
            where @sideEffects(Globals) fn f() -> Int = 1
        }
        """
        await assertCompileError(source) { error in
            XCTAssertEqual(error, .closureError("closures in v1 cannot declare 'Globals' side effects"))
        }
    }

    // MARK: - Variable resolution shortcuts

    func testCapturedSelfClosureStillCompilesAndRuns() async throws {
        let source = """
        object Holder {
            public let value: Int
            public fn init(value: Int) { self.value := value }
            public fn make() -> @pure () -> Int {
                return @pure fn [self] () -> Int = self.value
            }
        }
        fn main() {
            let h := Holder(value: 7)
            let f := h.make()
            println(f())
        }
        """
        try await assertEqualAsync(try await run(source), "7\n")
    }

    func testTakeVariableInWhereHelperRespectsCaptureGuard() async {
        let source = """
        struct Box { v: Int }
        @sideEffects(none)
        fn outer() -> Int {
            var p: single mut ptr Box := Box(v: 5)
            return helper()
            where {
                @sideEffects(none) fn helper() -> Int {
                    let q := take p
                    return q.v
                }
            }
        }
        fn main() { println(outer()) }
        """
        await assertCompileError(source) { error in
            XCTAssertEqual(error, .cannotCaptureLocalVariable(name: "p", whereContext: "<statement where>"))
        }
    }

    func testSimpleAliasInLocalBlockSeesAssociatedType() async throws {
        let source = """
        object Holder {
            type Item = Int
            public fn init() {}
            public fn make() -> Int {
                alias Local = Item
                let x: Local := 3
                return x
            }
        }
        fn main() { println(Holder().make()) }
        """
        try await assertEqualAsync(try await run(source), "3\n")
    }

    func testLocalClosureCanUseEnclosingAssociatedType() async throws {
        let source = """
        object Holder {
            type Item = Int
            public fn init() {}
            public fn make() -> Int {
                let f := @pure fn (x: Item) -> Item = x
                return f(4)
            }
        }
        fn main() { println(Holder().make()) }
        """
        try await assertEqualAsync(try await run(source), "4\n")
    }
}
