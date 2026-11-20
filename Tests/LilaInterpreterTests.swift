import XCTest
@testable import LilaCompiler

final class LilaInterpreterTests: XCTestCase {

    // MARK: - Entry Point & Top-Level Validation

    func testMissingMainEntryPointThrows() {
        let source = """
        let x: Int32 := 10
        func notMain() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .missingEntryPoint("main"))
        }
    }

    func testMainWithParametersThrows() {
        let source = """
        func main(x: Int32) {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .invalidEntryPoint("entry point 'main' must take no parameters"))
        }
    }

    func testMainWithInvalidReturnTypeThrows() {
        let source = """
        func main() -> String {
            return "not allowed"
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .invalidEntryPoint("entry point 'main' must return 'Void' or 'Int32', found 'String'"))
        }
    }

    func testMainReturnsExitCode() throws {
        let source = """
        func main() -> Int32 {
            return 42
        }
        """
        let interpreter = LilaInterpreter()
        let exitCode = try interpreter.run(source: source)
        XCTAssertEqual(exitCode, 42)
    }

    func testMainVoidReturnsZeroExitCode() throws {
        let source = """
        func main() {
            println("running")
        }
        """
        let interpreter = LilaInterpreter()
        let exitCode = try interpreter.run(source: source)
        XCTAssertEqual(exitCode, 0)
    }

    func testTopLevelExecutableStatementsRejected() {
        let badSources: [(String, LilaRuntimeError)] = [
            ("println(\"bad\")\nfunc main() {}", .invalidTopLevelStatement("call to 'println'")),
            ("if true {}\nfunc main() {}", .invalidTopLevelStatement("if")),
            ("while true {}\nfunc main() {}", .invalidTopLevelStatement("while")),
            ("for i in 1..2 {}\nfunc main() {}", .invalidTopLevelStatement("for")),
            ("x := 10\nfunc main() {}", .invalidTopLevelStatement("assignment to 'x'")),
        ]
        for (source, expectedError) in badSources {
            XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaRuntimeError, expectedError)
            }
        }
    }

    func testGlobalVariablesAccessibleAndMutable() throws {
        let source = """
        let gConst: Int32 := 100
        var gCounter: Int32 := 50

        func main() {
            gCounter := gCounter + gConst
            println(gCounter)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "150\n")
    }

    // MARK: - Interactive REPL Mode

    func testInteractiveModeAllowsImmediateStatements() throws {
        let env = LilaEnvironment()
        let (out1, _) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "var x: Int32 := 10", environment: env)
        XCTAssertEqual(out1, "")

        let (out2, _) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "x := x + 5", environment: env)
        XCTAssertEqual(out2, "")

        let (out3, val3) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "x", environment: env)
        XCTAssertEqual(out3, "15\n")
        XCTAssertEqual(val3, .integer(15))

        let (out4, val4) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "2 + 3 * 4", environment: env)
        XCTAssertEqual(out4, "14\n")
        XCTAssertEqual(val4, .integer(14))
    }

    // MARK: - Arithmetic & Expressions

    func testArithmeticEvaluation() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
            let a: Int32 := 10 + 2 * 5
            let b: Int32 := (10 + 2) * 5
            let c: Int32 := 20 - 5 - 3
            let d: Int32 := 24 / 4 / 2
            println(a)
            println(b)
            println(c)
            println(d)
        }
        """)
        XCTAssertEqual(output, "20\n60\n12\n3\n")
    }

    func testDivisionByZero() {
        let source = """
        func main() {
            let x: Int32 := 10 / 0
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .divisionByZero)
        }
    }

    func testIntegerOverflowOnAddition() {
        let maxInt = Int32.max
        let source = """
        func main() {
            let x: Int32 := \(maxInt) + 1
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnSubtraction() {
        let minInt = Int32.min
        let source = """
        func main() {
            let x: Int32 := \(minInt) - 1
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnMultiplication() {
        let maxInt = Int32.max
        let source = """
        func main() {
            let x: Int32 := \(maxInt) * 2
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnDivision() {
        let minInt = Int32.min
        let source = """
        func main() {
            let x: Int32 := \(minInt) / -1
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    // MARK: - Strings and Built-ins

    func testStringConcatenationAndPrinting() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
            var greeting: String := "Hello" ++ " " ++ "world!"
            print(greeting)
            println(" - Done.")
        }
        """)
        XCTAssertEqual(output, "Hello world! - Done.\n")
    }

    // MARK: - Comparisons

    func testComparisons() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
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

    func testComparisonTypeMismatch() {
        let source = """
        func main() {
            let b: Bool := 10 == true
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            guard case .typeMismatch(let expected, let actual) = error as? LilaRuntimeError else {
                XCTFail("Expected typeMismatch error, got \(error)")
                return
            }
            XCTAssertEqual(expected, "Int32")
            XCTAssertEqual(actual, "Bool")
        }
    }

    // MARK: - Scoping and Declarations

    func testVariableLookupAndShadowing() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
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

    func testUndefinedVariable() {
        let source = """
        func main() {
            println(unknownVar)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .undefinedVariable("unknownVar"))
        }
    }

    func testDuplicateVariableInSameScope() {
        let source = """
        func main() {
            let x: Int32 := 1
            let x: Int32 := 2
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .duplicateVariable("x"))
        }
    }

    func testInnerVariableOutOfScope() {
        let source = """
        func main() {
            if true {
                let inner: Int32 := 42
            }
            println(inner)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .undefinedVariable("inner"))
        }
    }

    func testDeclarationTypeMismatch() {
        let source = """
        func main() {
            let x: Int32 := "not an int"
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testCustomTypeDeclarationFails() {
        let source = """
        func main() {
            let x: MyType := 10
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "MyType", actual: "Int32"))
        }
    }

    // MARK: - Control Flow

    func testIfElseBranching() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        func main() {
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

    func testNonBooleanConditionInIf() {
        let source = """
        func main() {
            if 42 {
                println("bad")
            }
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "Bool", actual: "Int32"))
        }
    }

    func testPromptScenarioMultiLineProgram() throws {
        let source = """
        let count: Int32 := 20
        var name: String := "Hello " ++ "world"

        func main() {
            if count == 20 {
                println(name)
            } else {
                print("No")
            }
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Hello world\n")
    }

    // MARK: - Comments Execution

    func testCommentsIgnoredAtRuntime() throws {
        let source = """
        // Top level comment
        let x: Int32 := 10 /* inline */ + 20
        /* Multi-line
           comment block */
        func main() {
            println(x) // Trailing comment
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n")
    }

    // MARK: - Variable Reassignment

    func testVariableReassignment() throws {
        let source = """
        func main() {
            var x: Int32 := 1
            x := 10
            println(x)
            x := x + 5
            println(x)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "10\n15\n")
    }

    func testReassignImmutableVariableThrows() {
        let source = """
        func main() {
            let x: Int32 := 10
            x := 20
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .cannotAssignToImmutableVariable("x"))
        }
    }

    func testReassignTypeMismatchThrows() {
        let source = """
        func main() {
            var x: Int32 := 10
            x := "hello"
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testReassignOuterScopeVariable() throws {
        let source = """
        func main() {
            var x: Int32 := 1
            if true {
                x := 99
            }
            println(x)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "99\n")
    }

    // MARK: - Loops & Loop Control

    func testWhileLoop() throws {
        let source = """
        func main() {
            var sum: Int32 := 0
            var i: Int32 := 1
            while i <= 5 {
                sum := sum + i
                i := i + 1
            }
            println(sum)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "15\n")
    }

    func testForLoopClosedRange() throws {
        let source = """
        func main() {
            var sum: Int32 := 0
            for i in 1..5 {
                sum := sum + i
            }
            println(sum)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "15\n")
    }

    func testForLoopEmptyRangeDoesNotExecute() throws {
        let source = """
        func main() {
            var executed: Bool := false
            for i in 5..1 {
                executed := true
            }
            println(executed)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "false\n")
    }

    func testBreakInLoop() throws {
        let source = """
        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "3\n")
    }

    func testContinueInLoop() throws {
        let source = """
        func main() {
            var sum: Int32 := 0
            for i in 1..5 {
                if i == 3 {
                    continue
                }
                sum := sum + i
            }
            println(sum)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "12\n")
    }

    func testBreakOutsideLoopThrows() {
        let source = """
        func main() {
            break
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .invalidControlFlow("break outside of loop"))
        }
    }

    // MARK: - Logical Operators

    func testLogicalOperators() throws {
        let source = """
        func main() {
            println(true && true)
            println(true && false)
            println(false || true)
            println(false || false)
            println(!true)
            println(!false)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\nfalse\ntrue\nfalse\nfalse\ntrue\n")
    }

    func testLogicalAndShortCircuit() throws {
        let source = """
        func main() {
            let res: Bool := false && (10 / 0 == 0)
            println(res)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "false\n")
    }

    func testLogicalOrShortCircuit() throws {
        let source = """
        func main() {
            let res: Bool := true || (10 / 0 == 0)
            println(res)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\n")
    }

    // MARK: - Unary Negation

    func testUnaryNegation() throws {
        let source = """
        func main() {
            let a: Int32 := 10
            let b: Int32 := -a
            let c: Int32 := -(a + 5)
            let d: Int32 := - -a
            println(b)
            println(c)
            println(d)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "-10\n-15\n10\n")
    }

    func testUnaryNegationOverflow() {
        let minInt = Int32.min
        let source = """
        func main() {
            let min: Int32 := \(minInt)
            let negMin: Int32 := -min
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    // MARK: - Functions

    func testUserDefinedFunctions() throws {
        let source = """
        func add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        func main() {
            let result: Int32 := add(15, 27)
            println(result)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "42\n")
    }

    func testRecursiveFunction() throws {
        let source = """
        func factorial(n: Int32) -> Int32 {
            if n <= 1 {
                return 1
            }
            return n * factorial(n - 1)
        }
        func main() {
            println(factorial(5))
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "120\n")
    }

    func testVoidFunction() throws {
        let source = """
        func greet(name: String) {
            println("Hello, " ++ name ++ "!")
        }
        func main() {
            greet("Lila")
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Hello, Lila!\n")
    }

    func testFunctionArgumentCountMismatch() {
        let source = """
        func add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        func main() {
            let res: Int32 := add(1)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .argumentCountMismatch(expected: 2, actual: 1))
        }
    }

    // MARK: - Structs & Field Mutation

    func testStructDeclarationAndInstantiation() throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        func main() {
            let p: Point := Point(x: 10, y: 20)
            println(p.x)
            println(p.y)
            println(p)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "10\n20\nPoint(x: 10, y: 20)\n")
    }

    func testStructFieldMutation() throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        func main() {
            var p: Point := Point(x: 1, y: 2)
            p.x := 100
            p.y := 200
            println(p.x)
            println(p.y)
            println(p)
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "100\n200\nPoint(x: 100, y: 200)\n")
    }

    func testStructFieldMutationOnImmutableThrows() {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        func main() {
            let p: Point := Point(x: 1, y: 2)
            p.x := 100
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .cannotAssignToImmutableVariable("p"))
        }
    }

    func testStructUndefinedMemberThrows() {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        func main() {
            let p: Point := Point(x: 1, y: 2)
            println(p.z)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .undefinedMember(type: "Point", member: "z"))
        }
    }
}
