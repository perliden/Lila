import XCTest
@testable import LilaCompiler

final class LilaRuntimeTests: LilaTestCase {

    // MARK: - Entry Point & Top-Level Validation

    func testMissingMainEntryPointThrows() async throws {
        let source = """
        let x: Int32 := 10
        fn notMain() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .missingEntryPoint("main"))
        }
    }

    func testMainWithParametersThrows() async throws {
        let source = """
        fn main(x: Int32) {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidEntryPoint("entry point 'main' must take no parameters"))
        }
    }

    func testMainWithInvalidReturnTypeThrows() async throws {
        let source = """
        fn main() -> String {
            return "not allowed"
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidEntryPoint("entry point 'main' must return 'Void', 'Int32', or 'Int', found 'String'"))
        }
    }

    func testMainReturnsExitCode() async throws {
        let source = """
        fn main() -> Int32 {
            return 42
        }
        """
        let interpreter = LilaRunner()
        let exitCode = try await interpreter.run(source: source)
        XCTAssertEqual(exitCode, 42)
    }

    func testMainVoidReturnsZeroExitCode() async throws {
        let source = """
        fn main() {
            println("running")
        }
        """
        let interpreter = LilaRunner()
        let exitCode = try await interpreter.run(source: source)
        XCTAssertEqual(exitCode, 0)
    }

    func testTopLevelExecutableStatementsRejected() async throws {
        let badSources: [(String, LilaCompileError)] = [
            ("println(\"bad\")\nfn main() {}", .invalidTopLevelStatement("expression statement")),
            ("if true {}\nfn main() {}", .invalidTopLevelStatement("if")),
            ("while true {}\nfn main() {}", .invalidTopLevelStatement("while")),
            ("for i in 1..2 {}\nfn main() {}", .invalidTopLevelStatement("for")),
            ("x := 10\nfn main() {}", .invalidTopLevelStatement("assignment to 'x'")),
        ]
        for (source, expectedError) in badSources {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaCompileError, expectedError)
            }
        }
    }

    func testGlobalVariablesAccessibleAndMutable() async throws {
        let source = """
        let gConst: Int32 := 100
        var gCounter: Int32 := 50

        fn main() {
            gCounter := gCounter + gConst
            println(gCounter)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "150\n")
    }

    // MARK: - Interactive REPL Mode

    func testInteractiveModeAllowsImmediateStatements() async throws {
        let env = LilaREPLSession()
        let (out1, _) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "var x: Int32 := 10", session: env)
        XCTAssertEqual(out1, "")

        let (out2, _) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "x := x + 5", session: env)
        XCTAssertEqual(out2, "")

        let (out3, val3) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "x", session: env)
        XCTAssertEqual(out3, "15\n")
        XCTAssertEqual(val3, .int32(15))

        let (out4, val4) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "2 + 3 * 4", session: env)
        XCTAssertEqual(out4, "14\n")
        XCTAssertEqual(val4, .int64(14))
    }

    // MARK: - Arithmetic & Expressions

    func testArithmeticEvaluation() async throws {
        let output = try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let a: Int32 := 10 + 2 * 5
            let b: Int32 := (10 + 2) * 5
            let c: Int32 := 20 - 5 - 3
            let d: Int32 := 24 div 4 div 2
            println(a)
            println(b)
            println(c)
            println(d)
        }
        """)
        XCTAssertEqual(output, "20\n60\n12\n3\n")
    }

    func testDivisionByZero() async throws {
        let source = """
        fn main() {
            let x: Int32 := 10 div 0
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .divisionByZero)
        }
    }

    func testIntegerOverflowOnAddition() async throws {
        let maxInt = Int32.max
        let source = """
        fn main() {
            let x: Int32 := \(maxInt) + 1
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnSubtraction() async throws {
        let minInt = Int32.min
        let source = """
        fn main() {
            let x: Int32 := \(minInt) - 1
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnMultiplication() async throws {
        let maxInt = Int32.max
        let source = """
        fn main() {
            let x: Int32 := \(maxInt) * 2
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnDivision() async throws {
        let minInt = Int32.min
        let source = """
        fn main() {
            let x: Int32 := \(minInt) div -1
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    // MARK: - Strings and Built-ins

    func testStringConcatenationAndPrinting() async throws {
        let output = try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            var greeting: String := "Hello" ++ " " ++ "world!"
            print(greeting)
            println(" - Done.")
        }
        """)
        XCTAssertEqual(output, "Hello world! - Done.\n")
    }

    // MARK: - Comparisons

    func testComparisons() async throws {
        let output = try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            println(10 == 10)
            println(10 != 10)
            println(5 < 10)
            println(10 <= 10)
            println(15 > 10)
            println(10 >= 11)
            println("abc" == "abc")
            println("abc" != "def")
            println(true == true)
            println(true != false)
        }
        """)
        XCTAssertEqual(output, "true\nfalse\ntrue\ntrue\ntrue\nfalse\ntrue\ntrue\ntrue\ntrue\n")
    }

    func testComparisonTypeMismatch() async throws {
        let source = """
        fn main() {
            let b: Bool := 10 == true
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            guard let typedErr = error as? LilaCompileError,
                  case .typeMismatch(let expected, let actual) = typedErr.kind else {
                XCTFail("Expected typeMismatch compile error, got \(error)")
                return
            }
            XCTAssertEqual(expected, "Int64")
            XCTAssertEqual(actual, "Bool")
        }
    }

    // MARK: - Scoping and Declarations

    func testVariableLookupAndShadowing() async throws {
        let output = try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let x: Int32 := 100
            if true {
                let x: Int32 := 200
                println(x)
            }
            println(x)
        }
        """)
        XCTAssertEqual(output, "200\n100\n")
    }

    func testUndefinedVariable() async throws {
        let source = """
        fn main() {
            println(unknownVar)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("unknownVar"))
        }
    }

    func testDuplicateVariableInSameScope() async throws {
        let source = """
        fn main() {
            let x: Int32 := 1
            let x: Int32 := 2
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateVariable("x"))
        }
    }

    func testInnerVariableOutOfScope() async throws {
        let source = """
        fn main() {
            if true {
                let inner: Int32 := 42
            }
            println(inner)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("inner"))
        }
    }

    func testDeclarationTypeMismatch() async throws {
        let source = """
        fn main() {
            let x: Int32 := "not an int"
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testCustomTypeDeclarationFails() async throws {
        let source = """
        fn main() {
            let x: MyType := 10
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("MyType"))
        }
    }

    // MARK: - Control Flow

    func testIfElseBranching() async throws {
        let output = try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let flag: Bool := false
            if flag {
                println("Branch true")
            } else {
                println("Branch false")
            }
        }
        """)
        XCTAssertEqual(output, "Branch false\n")
    }

    func testNonBooleanConditionInIf() async throws {
        let source = """
        fn main() {
            if 42 {
                println("bad")
            }
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Bool", actual: "Int64"))
        }
    }

    func testPromptScenarioMultiLineProgram() async throws {
        let source = """
        let count: Int32 := 20
        var name: String := "Hello " ++ "world"

        fn main() {
            if count == 20 {
                println(name)
            } else {
                print("No")
            }
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Hello world\n")
    }

    // MARK: - Comments Execution

    func testCommentsIgnoredAtRuntime() async throws {
        let source = """
        // Top level comment
        let x: Int32 := 10 /* inline */ + 20
        /* Multi-line
           comment block */
        fn main() {
            println(x) // Trailing comment
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n")
    }

    // MARK: - Variable Reassignment

    func testVariableReassignment() async throws {
        let source = """
        fn main() {
            var x: Int32 := 1
            x := 10
            println(x)
            x := x + 5
            println(x)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "10\n15\n")
    }

    func testReassignImmutableVariableThrows() async throws {
        let source = """
        fn main() {
            let x: Int32 := 10
            x := 20
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("x"))
        }
    }

    func testReassignTypeMismatchThrows() async throws {
        let source = """
        fn main() {
            var x: Int32 := 10
            x := "hello"
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testReassignOuterScopeVariable() async throws {
        let source = """
        fn main() {
            var x: Int32 := 1
            if true {
                x := 99
            }
            println(x)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "99\n")
    }

    // MARK: - Loops & Loop Control

    func testWhileLoop() async throws {
        let source = """
        fn main() {
            var sum: Int32 := 0
            var i: Int32 := 1
            while i <= 5 {
                sum := sum + i
                i := i + 1
            }
            println(sum)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "15\n")
    }

    func testForLoopClosedRange() async throws {
        let source = """
        fn main() {
            var sum: Int := 0
            for i in 1..5 {
                sum := sum + i
            }
            println(sum)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "15\n")
    }

    func testForLoopEmptyRangeDoesNotExecute() async throws {
        let source = """
        fn main() {
            var executed: Bool := false
            for i in 5..1 {
                executed := true
            }
            println(executed)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "false\n")
    }

    func testForLoopMaxIntBoundDoesNotOverflow() async throws {
        let source = """
        fn main() {
            var count: Int32 := 0
            let max32: Int32 := 2147483647
            for i in max32..2147483647 {
                let bound: Int32 := i
                println(bound)
                count := count + 1
            }
            for j in 9223372036854775807..9223372036854775807 {
                let bound64: Int := j
                println(bound64)
                count := count + 1
            }
            println(count)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "2147483647\n9223372036854775807\n2\n")
    }

    func testBreakInLoop() async throws {
        let source = """
        fn main() {
            var count: Int32 := 0
            for i in 1..10 {
                if i == 4 {
                    break
                }
                count := count + 1
            }
            println(count)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "3\n")
    }

    func testContinueInLoop() async throws {
        let source = """
        fn main() {
            var sum: Int := 0
            for i in 1..5 {
                if i == 3 {
                    continue
                }
                sum := sum + i
            }
            println(sum)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "12\n")
    }

    func testBreakOutsideLoopThrows() async throws {
        let source = """
        fn main() {
            break
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidControlFlow("break outside of loop"))
        }
    }

    // MARK: - Logical Operators

    func testLogicalOperators() async throws {
        let source = """
        fn main() {
            println(true and true)
            println(true and false)
            println(false or true)
            println(false or false)
            println(not true)
            println(not false)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\nfalse\ntrue\nfalse\nfalse\ntrue\n")
    }

    func testLogicalAndShortCircuit() async throws {
        let source = """
        fn main() {
            let res: Bool := false and (10 div 0 == 0)
            println(res)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "false\n")
    }

    func testLogicalOrShortCircuit() async throws {
        let source = """
        fn main() {
            let res: Bool := true or (10 div 0 == 0)
            println(res)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\n")
    }

    // MARK: - Unary Negation

    func testUnaryNegation() async throws {
        let source = """
        fn main() {
            let a: Int32 := 10
            let b: Int32 := -a
            let c: Int32 := -(a + 5)
            let d: Int32 := - -a
            println(b)
            println(c)
            println(d)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "-10\n-15\n10\n")
    }

    func testUnaryNegationOverflow() async throws {
        let minInt = Int32.min
        let source = """
        fn main() {
            let min: Int32 := \(minInt)
            let negMin: Int32 := -min
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    // MARK: - Functions

    func testUserDefinedFunctions() async throws {
        let source = """
        fn add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        fn main() {
            let result: Int32 := add(15, 27)
            println(result)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "42\n")
    }

    func testRecursiveFunction() async throws {
        let source = """
        fn factorial(n: Int32) -> Int32 {
            if n <= 1 {
                return 1
            }
            return n * factorial(n - 1)
        }
        fn main() {
            println(factorial(5))
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "120\n")
    }

    func testVoidFunction() async throws {
        let source = """
        @effects(IO.Console, Blocking)
        fn greet(name: String) {
            println("Hello, " ++ name ++ "!")
        }
        fn main() {
            greet("Lila")
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Hello, Lila!\n")
    }

    func testFunctionArgumentCountMismatch() async throws {
        let source = """
        fn add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        fn main() {
            let res: Int32 := add(1)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .argumentCountMismatch(expected: 2, actual: 1))
        }
    }

    // MARK: - Structs & Field Mutation

    func testStructDeclarationAndInstantiation() async throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        fn main() {
            let p: Point := Point(x: 10, y: 20)
            println(p.x)
            println(p.y)
            println(p)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "10\n20\nPoint(x: 10, y: 20)\n")
    }

    func testStructFieldMutation() async throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        fn main() {
            var p: Point := Point(x: 1, y: 2)
            p.x := 100
            p.y := 200
            println(p.x)
            println(p.y)
            println(p)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "100\n200\nPoint(x: 100, y: 200)\n")
    }

    func testStructFieldMutationOnImmutableThrows() async throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        fn main() {
            let p: Point := Point(x: 1, y: 2)
            p.x := 100
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("p"))
        }
    }

    func testStructUndefinedMemberThrows() async throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        fn main() {
            let p: Point := Point(x: 1, y: 2)
            println(p.z)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedMember(type: "Point", member: "z"))
        }
    }

    func testStructDoesNotAllowMethods() async throws {
        assertParseError("struct Point { x: Int32\n fn foo() {} }", messageContaining: "'fn' is a reserved keyword and cannot be used as field name", expectedLine: 2, expectedColumn: 2, file: #filePath, line: #line)
    }

    // MARK: - Objects

    func testObjectInitAndMethods() async throws {
        let source = """
        object Person {
            private var age: Int32
            public fn init(age: Int32) {
                self.age := age
            }
            public fn getAge() -> Int32 {
                return self.age
            }
            public mutating fn setAge(age: Int32) -> Int32 {
                self.age := age
                return self.age
            }
        }
        fn main() {
            var p: Person := Person(30)
            println(p.getAge())
            let updated: Int32 := p.setAge(31)
            println(updated)
            println(p.getAge())
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n31\n31\n")
    }

    func testObjectDefaultInitializersAndAutomaticConstructor() async throws {
        let source = """
        object Person {
            private var age: Int32 := 18
            public let name: String := "Anonymous"
        }
        fn main() {
            let p1: Person := Person()
            let p2: Person := Person(30)
            let p3: Person := Person(name: "Alice")
            let p4: Person := Person(age: 40, name: "Bob")
            println(p1.name)
            println(p2)
            println(p3)
            println(p4)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Anonymous\nPerson(age: 30, name: Anonymous)\nPerson(age: 18, name: Alice)\nPerson(age: 40, name: Bob)\n")
    }

    func testObjectAutomaticConstructorErrors() async throws {
        let missingField = """
        object Person {
            private var age: Int32
            private var name: String := "A"
        }
        fn main() {
            let p: Person := Person(name: "Bob")
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: missingField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .missingObjectField(objectName: "Person", fieldName: "age"))
        }

        let unknownField = """
        object Person {
            private var age: Int32 := 0
        }
        fn main() {
            let p: Person := Person(height: 180)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unknownField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .unknownObjectField(objectName: "Person", fieldName: "height"))
        }
    }

    func testObjectExplicitInitFieldRules() async throws {
        let uninitialized = """
        object Person {
            private var age: Int32
            fn init() {}
        }
        fn main() {
            let p: Person := Person()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: uninitialized)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Person", field: "age"))
        }

        let letAssignedTwiceInInit = """
        object Person {
            private let id: Int32
            fn init() {
                self.id := 1
                self.id := 2
            }
        }
        fn main() {
            let p: Person := Person()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: letAssignedTwiceInInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Person", field: "id"))
        }

        let returnExprInInit = """
        object Person {
            fn init() {
                return 1
            }
        }
        fn main() {
            let p: Person := Person()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: returnExprInInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Void", actual: "Int64"))
        }
    }

    func testObjectLetFieldAllowedOnceInInitAndImmutableLater() async throws {
        let source = """
        object Person {
            public let id: Int32
            fn init(id: Int32) {
                self.id := id
            }
            public mutating fn tryChange(newId: Int32) {
                self.id := newId
            }
        }
        fn main() {
            var p: Person := Person(10)
            println(p.id)
            p.tryChange(20)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Person", field: "id"))
        }
    }

    func testObjectVisibilityRules() async throws {
        let sameTypeSuccess = """
        object Person {
            private var age: Int32
            fn init(age: Int32) {
                self.age := age
            }
            fn secretAdd(delta: Int32) -> Int32 {
                return self.age + delta
            }
            public fn combinedAge(other: Person) -> Int32 {
                return self.secretAdd(other.age)
            }
        }
        fn main() {
            let a: Person := Person(20)
            let b: Person := Person(22)
            println(a.combinedAge(b))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: sameTypeSuccess), "42\n")

        // Private field read externally
        let privateFieldRead = """
        object Person {
            private var age: Int32 := 10
        }
        fn main() {
            let p: Person := Person()
            println(p.age)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateFieldRead)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "age"))
        }

        // Private field write externally
        let privateFieldWrite = """
        object Person {
            private var age: Int32 := 10
        }
        fn main() {
            var p: Person := Person()
            p.age := 20
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateFieldWrite)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "age"))
        }

        // Private method call externally
        let privateMethodCall = """
        object Person {
            var age: Int32 := 10
            fn secret() -> Int32 { return self.age }
        }
        fn main() {
            let p: Person := Person()
            println(p.secret())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateMethodCall)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "secret"))
        }

        // Private init externally vs factory method
        let privateInitFail = """
        object Token {
            public let code: Int32
            private fn init(code: Int32) {
                self.code := code
            }
        }
        fn main() {
            let t: Token := Token(99)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: privateInitFail)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Token", member: "init"))
        }

        let otherObjectPrivateAccess = """
        object A {
            private var x: Int32 := 1
        }
        object B {
            public fn peek(a: A) -> Int32 {
                return a.x
            }
        }
        fn main() {
            let a: A := A()
            let b: B := B()
            println(b.peek(a))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: otherObjectPrivateAccess)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "A", member: "x"))
        }
    }

    func testObjectSelfRequirementAndErrors() async throws {
        let implicitFieldAccess = """
        object Person {
            private var age: Int32 := 10
            public fn getAge() -> Int32 {
                return age
            }
        }
        fn main() {
            let p: Person := Person()
            println(p.getAge())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: implicitFieldAccess)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("age"))
        }

        let implicitMethodCall = """
        object Person {
            fn helper() -> Int32 { return 5 }
            public fn run() -> Int32 { return helper() }
        }
        fn main() {
            let p: Person := Person()
            println(p.run())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: implicitMethodCall)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedFunction("helper"))
        }

        let selfOutside = """
        fn main() {
            println(self)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: selfOutside)) { error in
            XCTAssertEqual(error as? LilaCompileError, .selfOutsideObject)
        }
    }

    func testObjectMutabilityAndMutatingMethods() async throws {
        // Mutating method on let variable fails
        let mutateLetObject = """
        object Counter {
            public var count: Int32 := 0
            public mutating fn inc() {
                self.count := self.count + 1
            }
        }
        fn main() {
            let c: Counter := Counter()
            c.inc()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutateLetObject)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("c"))
        }

        // Public var field assignment on let variable fails
        let assignPublicFieldOnLet = """
        object Counter {
            public var count: Int32 := 0
        }
        fn main() {
            let c: Counter := Counter()
            c.count := 5
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: assignPublicFieldOnLet)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("c"))
        }

        // Mutating method on temporary fails
        let mutateTemporary = """
        object Counter {
            public var count: Int32 := 0
            public mutating fn inc() {
                self.count := self.count + 1
            }
        }
        fn main() {
            Counter().inc()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutateTemporary)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotMutateTemporary(method: "inc"))
        }

        // Mutating field inside non-mutating method fails
        let mutateInNonMutating = """
        object Counter {
            public var count: Int32 := 0
            public fn badInc() {
                self.count := self.count + 1
            }
        }
        fn main() {
            var c: Counter := Counter()
            c.badInc()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mutateInNonMutating)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "count"))
        }

        // Calling self.mutatingMethod() inside non-mutating method fails
        let callMutatingFromNonMutating = """
        object Counter {
            public var count: Int32 := 0
            mutating fn inc() {
                self.count := self.count + 1
            }
            public fn badCaller() {
                self.inc()
            }
        }
        fn main() {
            var c: Counter := Counter()
            c.badCaller()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: callMutatingFromNonMutating)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "inc"))
        }

        // Calling self.mutatingMethod() inside mutating method succeeds and propagates
        let nestedSelfMutating = """
        object Counter {
            public var count: Int32 := 0
            mutating fn inc() {
                self.count := self.count + 1
            }
            public mutating fn incTwice() -> Int32 {
                self.inc()
                self.inc()
                return self.count
            }
        }
        fn main() {
            var c: Counter := Counter()
            println(c.incTwice())
            println(c.count)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: nestedSelfMutating), "2\n2\n")
    }

    func testObjectValueSemanticsAndNestedMutation() async throws {
        let source = """
        object Person {
            private var age: Int32
            fn init(age: Int32) {
                self.age := age
            }
            public fn getAge() -> Int32 {
                return self.age
            }
            public mutating fn setAge(age: Int32) {
                self.age := age
            }
        }
        object Wrapper {
            public var person: Person
            public let fixedPerson: Person
        }
        fn tryMutateArg(p: Person) {
            // Parameter is read-only by default; explicit local `var` copy leaves caller unaffected
            var copy := p
            copy.setAge(99)
        }
        fn main() {
            var p1: Person := Person(20)
            var p2: Person := p1
            println(p1 == p2)
            p2.setAge(30)
            println(p1.getAge())
            println(p2.getAge())
            println(p1 != p2)

            tryMutateArg(p1)
            println(p1.getAge())

            var w: Wrapper := Wrapper(person: p1, fixedPerson: p1)
            w.person.setAge(55)
            println(w.person.getAge())
            println(p1.getAge())
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\n20\n30\ntrue\n20\n55\n20\n")

        // Mutating through immutable object field fails
        let nestedImmutableField = """
        object Person {
            private var age: Int32
            fn init(age: Int32) { self.age := age }
            public mutating fn setAge(age: Int32) { self.age := age }
        }
        object Wrapper {
            public let fixedPerson: Person
        }
        fn main() {
            var w: Wrapper := Wrapper(fixedPerson: Person(20))
            w.fixedPerson.setAge(25)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: nestedImmutableField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Wrapper", field: "fixedPerson"))
        }
    }

    func testInteractiveModeSupportsObjects() async throws {
        let env = LilaREPLSession()
        let objDecl = """
        object Person {
            private var age: Int32 := 0
            public fn init(age: Int32) {
                self.age := age
            }
            public fn getAge() -> Int32 {
                return self.age
            }
            public mutating fn setAge(age: Int32) {
                self.age := age
            }
        }
        """
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: objDecl, session: env)
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "var p: Person := Person(25)", session: env)
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "p.setAge(26)", session: env)
        let (out, val) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "p.getAge()", session: env)
        XCTAssertEqual(out, "26\n")
        XCTAssertEqual(val, .int32(26))
    }

    // MARK: - Audit: Float IEEE 754, Nested Mutation, Control Flow & Shadowing

    func testNonFiniteFloatsAndConversions() async throws {
        let source = """
        fn main() {
            let huge := 1.0e308
            let infVal := huge * 10.0
            let nanVal := infVal - infVal
            println(infVal)
            println(nanVal)
            println(nanVal == nanVal)
            println(nanVal != nanVal)
            println(nanVal < 0.0)
            let f32Inf := Float32(infVal)
            println(f32Inf)
        }
        """
        try await assertEqualAsync(
            try await LilaRunner.runAndCaptureOutput(source: source),
            "inf\nnan\nfalse\ntrue\nfalse\ninf\n"
        )

        let nanToInt = """
        fn main() {
            let infVal := 1.0e308 * 10.0
            let nanVal := infVal - infVal
            let i := Int(nanVal)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: nanToInt)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .conversionOverflow(from: "Float64", to: "Int64"))
        }

        let infToInt = """
        fn main() {
            let infVal := 1.0e308 * 10.0
            let i := Int32(infVal)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: infToInt)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .conversionOverflow(from: "Float64", to: "Int32"))
        }
    }

    func testNestedSelfMutationInitMethodAndControlFlowEdgeCases() async throws {
        let nestedMutation = """
        struct Inner { x: Int32 }
        object Holder {
            public var inner: Inner
            public mutating fn bump() {
                self.inner.x := self.inner.x + 1
            }
        }
        object Outer {
            public var holder: Holder
            public mutating fn advance() {
                self.holder.bump()
                self.holder.inner.x := self.holder.inner.x + 10
            }
        }
        fn main() {
            var o := Outer(holder: Holder(inner: Inner(x: 1)))
            o.advance()
            println(o.holder.inner.x)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: nestedMutation), "12\n")

        let uninitMethodReadInInit = """
        object Bad {
            private let val: Int32
            fn init() {
                let x := self.readVal()
                self.val := x
            }
            fn readVal() -> Int32 {
                return self.val
            }
        }
        fn main() {
            let b := Bad()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: uninitMethodReadInInit)) { err in
            XCTAssertEqual(err as? LilaCompileError, .selfUsedBeforeInit(type: "Bad", uninitializedField: "val"))
        }

        let missingReturn = """
        fn f(flag: Bool) -> Int {
            if flag {
                return 1
            }
        }
        fn main() {
            println(f(false))
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: missingReturn)) { err in
            XCTAssertEqual(err as? LilaCompileError, .missingReturn(function: "f", expectedReturnType: "Int64"))
        }

        let globalInitFailure = """
        @effects(IO.Console, Blocking)
        fn boom() -> Int {
            println("before boom")
            return 1 div 0
        }
        let g := boom()
        fn main() {
            println("main reached")
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: globalInitFailure)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .divisionByZero)
        }

        let whileMatchAndForBounds = """
        union Step = | Skip | Stop | Value(n: Int)
        fn main() {
            var i := 0
            var acc := 0
            while i < 5 {
                i := i + 1
                var s := Value(i)
                if i == 2 { s := Skip }
                if i == 4 { s := Stop }
                match s {
                    Skip => { continue }
                    Stop => { break }
                    Value(n) => { acc := acc + n }
                }
            }
            println(acc)

            var end := 3
            var sum := 0
            for k in 1..end {
                end := 100
                sum := sum + k
            }
            println(sum)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: whileMatchAndForBounds), "4\n6\n")

        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { continue }")) { err in
            XCTAssertEqual(err as? LilaCompileError, .invalidControlFlow("continue outside of loop"))
        }
    }

    func testCrossCategoryLexicalShadowing() async throws {
        let source = """
        struct Foo { x: Int }
        fn main() {
            fn Foo(v: Int) -> Int {
                return v * 10
            }
            println(Foo(4))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "40\n")
    }

    func testMutatingMethodReevaluatesReceiverAfterArgsAndDefaultedLetOverride() async throws {
        // Receiver mutation occurring while evaluating call arguments must not be overwritten.
        let receiverMutation = """
        object Counter {
            public var n: Int
            public mutating fn incAndReturn() -> Int {
                self.n := self.n + 1
                return self.n * 10
            }
            public mutating fn add(delta: Int) {
                self.n := self.n + delta
            }
        }
        fn main() {
            var c := Counter(n: 0)
            c.add(c.incAndReturn())
            println(c.n)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: receiverMutation), "11\n")

        // A defaulted `let` field may be overridden once in `fn init`, but not twice.
        let overrideOnce = """
        object Config {
            public let port: Int := 8080
            fn init(port: Int) {
                self.port := port
            }
        }
        fn main() {
            let c := Config(port: 9090)
            println(c.port)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: overrideOnce), "9090\n")

        let overrideTwice = """
        object BadConfig {
            public let port: Int := 8080
            fn init() {
                self.port := 1000
                self.port := 2000
            }
        }
        fn main() {
            let c := BadConfig()
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: overrideTwice)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotAssignToImmutableField(type: "BadConfig", field: "port"))
        }
    }

    func testLoopScopeReuseAndLocalClosureIsolationAndChainedMutatingPath() async throws {
        // Loop scope reuse resets local variables safely while isolating local declarations
        let loops = """
        fn main() {
            var total := 0
            for i in 1..100 {
                let doubled := i * 2
                var acc := doubled
                acc := acc + 1
                total := total + acc
            }
            println(total)

            var savedFn: Optional<single const ptr @effects(Pure) () -> Int> := None
            var j := 0
            var funcsSum := 0
            while j < 4 {
                let captured := j * 10 + 1
                let f: single const ptr @effects(Pure) () -> Int := @effects(Pure) fn [captured] () -> Int {
                    return captured
                }
                funcsSum := funcsSum + f()
                if j == 0 {
                    savedFn := Some(take f)
                }
                j := j + 1
            }
            println(funcsSum)
            match take savedFn {
                Some(fn0) => { println(fn0()) }
                None => { println(-1) }
            }
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: loops), "10200\n64\n1\n")

        // Chained nested mutating method call on struct->object path updates through ResolvedMutableTarget
        let chainedMutating = """
        object Leaf {
            public var count: Int
            public mutating fn addAndGet(n: Int) -> Int {
                self.count := self.count + n
                return self.count
            }
        }
        struct Branch { leaf: Leaf }
        struct Root { branch: Branch }
        fn main() {
            var r := Root(branch: Branch(leaf: Leaf(count: 5)))
            let res := r.branch.leaf.addAndGet(r.branch.leaf.addAndGet(3))
            println(res)
            println(r.branch.leaf.count)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: chainedMutating), "16\n16\n")
    }

    func testSingleExpressionFunctions() async throws {
        let source = """
        fn isPositive(n: Int32) -> Bool = n > 0

        fn square(n: Int32) -> Int32 = n * n

        fn add(a: Int32, b: Int32) -> Int32 =
            a + b

        @effects(IO.Console, Blocking)
        fn printHello() -> Void = println("Hello!")

        fn identity<T>(x: T) -> T = x

        comptime fn ctDouble(n: Int) -> Int = n * 2

        object Vec2 {
            public var x: Int32
            public var y: Int32

            public fn sum() -> Int32 = self.x + self.y

            public mutating fn bumpX() -> Int32 {
                self.x := self.x + 1
                return self.x
            }

            public mutating fn bumpTwice() -> Int32 = self.bumpX() + self.bumpX()

            public operator +(lhs: Vec2, rhs: Vec2) -> Vec2 = Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
        }

        fn apply(f: (Int32) -> Int32, x: Int32) -> Int32 = f(x)

        fn main() {
            println(isPositive(5))
            println(isPositive(-2))
            println(square(6))
            println(add(10, 25))
            printHello()
            println(identity<String>("hi"))
            let ctVal := comptime ctDouble(21)
            println(ctVal)
            var v := Vec2(x: 2, y: 3)
            println(v.sum())
            let v2 := v + Vec2(x: 10, y: 20)
            println(v2.sum())
            println(v.bumpTwice())
            println(v.x)
            println(apply(square, 7))
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\nfalse\n36\n35\nHello!\nhi\n42\n5\n35\n7\n4\n49\n")

        // Single-expression `main` returning Void works directly.
        let singleExprMain = #"fn main() -> Void = println("single-expr main")"#
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: singleExprMain), "single-expr main\n")

        // Type mismatch on return value is rejected at compile time.
        let wrongReturnType = """
        fn bad(n: Int32) -> Bool = n * n
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: wrongReturnType)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typeMismatch(expected: "Bool", actual: "Int32"))
        }

        // Returning a non-Void expression from a `-> Void` single-expression function is rejected.
        let nonVoidInVoid = """
        fn bad() -> Void = 42
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: nonVoidInVoid)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typeMismatch(expected: "Void", actual: "Int64"))
        }

        // Unannotated single-expression functions default to Outside (so println works);
        // explicit @effects(Contained) still enforces effect checking on = expr bodies.
        let outsideDefaultExpr = """
        fn printHello() -> Void = println("Hello-expr!")
        fn main() { printHello() }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: outsideDefaultExpr), "Hello-expr!\n")

        let disallowedSideEffects = """
        @effects(Contained)
        fn printHello() -> Void = println("Hello!")
        fn main() { printHello() }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: disallowedSideEffects)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted(_, let required, let allowed) = typedErr.kind else {
                XCTFail("Expected sideEffectNotPermitted, got \(err)")
                return
            }
            XCTAssertEqual(required, "IO.Console")
            XCTAssertEqual(allowed, "Contained")
        }
    }
}
