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
            XCTAssertEqual(error as? LilaCompileError, .missingEntryPoint("main"))
        }
    }

    func testMainWithParametersThrows() {
        let source = """
        func main(x: Int32) {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidEntryPoint("entry point 'main' must take no parameters"))
        }
    }

    func testMainWithInvalidReturnTypeThrows() {
        let source = """
        func main() -> String {
            return "not allowed"
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidEntryPoint("entry point 'main' must return 'Void', 'Int32', or 'Int', found 'String'"))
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
        let badSources: [(String, LilaCompileError)] = [
            ("println(\"bad\")\nfunc main() {}", .invalidTopLevelStatement("call to 'println'")),
            ("if true {}\nfunc main() {}", .invalidTopLevelStatement("if")),
            ("while true {}\nfunc main() {}", .invalidTopLevelStatement("while")),
            ("for i in 1..2 {}\nfunc main() {}", .invalidTopLevelStatement("for")),
            ("x := 10\nfunc main() {}", .invalidTopLevelStatement("assignment to 'x'")),
        ]
        for (source, expectedError) in badSources {
            XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaCompileError, expectedError)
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
        XCTAssertEqual(val3, .int32(15))

        let (out4, val4) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "2 + 3 * 4", environment: env)
        XCTAssertEqual(out4, "14\n")
        XCTAssertEqual(val4, .int64(14))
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
            guard case .typeMismatch(let expected, let actual) = error as? LilaCompileError else {
                XCTFail("Expected typeMismatch compile error, got \(error)")
                return
            }
            XCTAssertEqual(expected, "Int64")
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
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("unknownVar"))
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
            XCTAssertEqual(error as? LilaCompileError, .duplicateVariable("x"))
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
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("inner"))
        }
    }

    func testDeclarationTypeMismatch() {
        let source = """
        func main() {
            let x: Int32 := "not an int"
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testCustomTypeDeclarationFails() {
        let source = """
        func main() {
            let x: MyType := 10
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("MyType"))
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
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Bool", actual: "Int64"))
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
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("x"))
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
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Int32", actual: "String"))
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
            var sum: Int := 0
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

    func testForLoopMaxIntBoundDoesNotOverflow() throws {
        let source = """
        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "2147483647\n9223372036854775807\n2\n")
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
            XCTAssertEqual(error as? LilaCompileError, .invalidControlFlow("break outside of loop"))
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
        @sideEffects(IO.Console)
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
            XCTAssertEqual(error as? LilaCompileError, .argumentCountMismatch(expected: 2, actual: 1))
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
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("p"))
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
            XCTAssertEqual(error as? LilaCompileError, .undefinedMember(type: "Point", member: "z"))
        }
    }

    func testStructDoesNotAllowMethods() {
        XCTAssertThrowsError(try parseLila(source: "struct Point { x: Int32\n func foo() {} }"))
    }

    // MARK: - Objects

    func testObjectInitAndMethods() throws {
        let source = """
        object Person {
            private var age: Int32
            public func init(age: Int32) {
                self.age := age
            }
            public func getAge() -> Int32 {
                return self.age
            }
            public mutating func setAge(age: Int32) -> Int32 {
                self.age := age
                return self.age
            }
        }
        func main() {
            var p: Person := Person(30)
            println(p.getAge())
            let updated: Int32 := p.setAge(31)
            println(updated)
            println(p.getAge())
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "30\n31\n31\n")
    }

    func testObjectDefaultInitializersAndAutomaticConstructor() throws {
        let source = """
        object Person {
            private var age: Int32 := 18
            public let name: String := "Anonymous"
        }
        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Anonymous\nPerson(age: 30, name: Anonymous)\nPerson(age: 18, name: Alice)\nPerson(age: 40, name: Bob)\n")
    }

    func testObjectAutomaticConstructorErrors() {
        let missingField = """
        object Person {
            private var age: Int32
            private var name: String := "A"
        }
        func main() {
            let p: Person := Person(name: "Bob")
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: missingField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .missingObjectField(objectName: "Person", fieldName: "age"))
        }

        let unknownField = """
        object Person {
            private var age: Int32 := 0
        }
        func main() {
            let p: Person := Person(height: 180)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: unknownField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .unknownObjectField(objectName: "Person", fieldName: "height"))
        }
    }

    func testObjectExplicitInitFieldRules() {
        let uninitialized = """
        object Person {
            private var age: Int32
            func init() {}
        }
        func main() {
            let p: Person := Person()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: uninitialized)) { error in
            XCTAssertEqual(error as? LilaCompileError, .uninitializedField(type: "Person", field: "age"))
        }

        let letAssignedTwiceInInit = """
        object Person {
            private let id: Int32
            func init() {
                self.id := 1
                self.id := 2
            }
        }
        func main() {
            let p: Person := Person()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: letAssignedTwiceInInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Person", field: "id"))
        }

        let returnExprInInit = """
        object Person {
            func init() {
                return 1
            }
        }
        func main() {
            let p: Person := Person()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: returnExprInInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Void", actual: "Int64"))
        }
    }

    func testObjectLetFieldAllowedOnceInInitAndImmutableLater() throws {
        let source = """
        object Person {
            public let id: Int32
            func init(id: Int32) {
                self.id := id
            }
            public mutating func tryChange(newId: Int32) {
                self.id := newId
            }
        }
        func main() {
            var p: Person := Person(10)
            println(p.id)
            p.tryChange(20)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Person", field: "id"))
        }
    }

    func testObjectVisibilityRules() throws {
        let sameTypeSuccess = """
        object Person {
            private var age: Int32
            func init(age: Int32) {
                self.age := age
            }
            func secretAdd(delta: Int32) -> Int32 {
                return self.age + delta
            }
            public func combinedAge(other: Person) -> Int32 {
                return self.secretAdd(other.age)
            }
        }
        func main() {
            let a: Person := Person(20)
            let b: Person := Person(22)
            println(a.combinedAge(b))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: sameTypeSuccess), "42\n")

        // Private field read externally
        let privateFieldRead = """
        object Person {
            private var age: Int32 := 10
        }
        func main() {
            let p: Person := Person()
            println(p.age)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: privateFieldRead)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "age"))
        }

        // Private field write externally
        let privateFieldWrite = """
        object Person {
            private var age: Int32 := 10
        }
        func main() {
            var p: Person := Person()
            p.age := 20
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: privateFieldWrite)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "age"))
        }

        // Private method call externally
        let privateMethodCall = """
        object Person {
            var age: Int32 := 10
            func secret() -> Int32 { return self.age }
        }
        func main() {
            let p: Person := Person()
            println(p.secret())
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: privateMethodCall)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Person", member: "secret"))
        }

        // Private init externally vs factory method
        let privateInitFail = """
        object Token {
            public let code: Int32
            private func init(code: Int32) {
                self.code := code
            }
        }
        func main() {
            let t: Token := Token(99)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: privateInitFail)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "Token", member: "init"))
        }

        let otherObjectPrivateAccess = """
        object A {
            private var x: Int32 := 1
        }
        object B {
            public func peek(a: A) -> Int32 {
                return a.x
            }
        }
        func main() {
            let a: A := A()
            let b: B := B()
            println(b.peek(a))
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: otherObjectPrivateAccess)) { error in
            XCTAssertEqual(error as? LilaCompileError, .inaccessibleMember(type: "A", member: "x"))
        }
    }

    func testObjectSelfRequirementAndErrors() {
        let implicitFieldAccess = """
        object Person {
            private var age: Int32 := 10
            public func getAge() -> Int32 {
                return age
            }
        }
        func main() {
            let p: Person := Person()
            println(p.getAge())
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: implicitFieldAccess)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("age"))
        }

        let implicitMethodCall = """
        object Person {
            func helper() -> Int32 { return 5 }
            public func run() -> Int32 { return helper() }
        }
        func main() {
            let p: Person := Person()
            println(p.run())
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: implicitMethodCall)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedFunction("helper"))
        }

        let selfOutside = """
        func main() {
            println(self)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: selfOutside)) { error in
            XCTAssertEqual(error as? LilaCompileError, .selfOutsideObject)
        }
    }

    func testObjectMutabilityAndMutatingMethods() throws {
        // Mutating method on let variable fails
        let mutateLetObject = """
        object Counter {
            public var count: Int32 := 0
            public mutating func inc() {
                self.count := self.count + 1
            }
        }
        func main() {
            let c: Counter := Counter()
            c.inc()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: mutateLetObject)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("c"))
        }

        // Public var field assignment on let variable fails
        let assignPublicFieldOnLet = """
        object Counter {
            public var count: Int32 := 0
        }
        func main() {
            let c: Counter := Counter()
            c.count := 5
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: assignPublicFieldOnLet)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableVariable("c"))
        }

        // Mutating method on temporary fails
        let mutateTemporary = """
        object Counter {
            public var count: Int32 := 0
            public mutating func inc() {
                self.count := self.count + 1
            }
        }
        func main() {
            Counter().inc()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: mutateTemporary)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotMutateTemporary(method: "inc"))
        }

        // Mutating field inside non-mutating method fails
        let mutateInNonMutating = """
        object Counter {
            public var count: Int32 := 0
            public func badInc() {
                self.count := self.count + 1
            }
        }
        func main() {
            var c: Counter := Counter()
            c.badInc()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: mutateInNonMutating)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "count"))
        }

        // Calling self.mutatingMethod() inside non-mutating method fails
        let callMutatingFromNonMutating = """
        object Counter {
            public var count: Int32 := 0
            mutating func inc() {
                self.count := self.count + 1
            }
            public func badCaller() {
                self.inc()
            }
        }
        func main() {
            var c: Counter := Counter()
            c.badCaller()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: callMutatingFromNonMutating)) { error in
            XCTAssertEqual(error as? LilaCompileError, .mutatingInNonMutatingMethod(member: "inc"))
        }

        // Calling self.mutatingMethod() inside mutating method succeeds and propagates
        let nestedSelfMutating = """
        object Counter {
            public var count: Int32 := 0
            mutating func inc() {
                self.count := self.count + 1
            }
            public mutating func incTwice() -> Int32 {
                self.inc()
                self.inc()
                return self.count
            }
        }
        func main() {
            var c: Counter := Counter()
            println(c.incTwice())
            println(c.count)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: nestedSelfMutating), "2\n2\n")
    }

    func testObjectValueSemanticsAndNestedMutation() throws {
        let source = """
        object Person {
            private var age: Int32
            func init(age: Int32) {
                self.age := age
            }
            public func getAge() -> Int32 {
                return self.age
            }
            public mutating func setAge(age: Int32) {
                self.age := age
            }
        }
        object Wrapper {
            public var person: Person
            public let fixedPerson: Person
        }
        func tryMutateArg(p: Person) {
            // Parameter is a local mutable copy; caller should remain unaffected
            p.setAge(99)
        }
        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\n20\n30\ntrue\n20\n55\n20\n")

        // Mutating through immutable object field fails
        let nestedImmutableField = """
        object Person {
            private var age: Int32
            func init(age: Int32) { self.age := age }
            public mutating func setAge(age: Int32) { self.age := age }
        }
        object Wrapper {
            public let fixedPerson: Person
        }
        func main() {
            var w: Wrapper := Wrapper(fixedPerson: Person(20))
            w.fixedPerson.setAge(25)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: nestedImmutableField)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotAssignToImmutableField(type: "Wrapper", field: "fixedPerson"))
        }
    }

    func testInteractiveModeSupportsObjects() throws {
        let env = LilaEnvironment()
        let objDecl = """
        object Person {
            private var age: Int32 := 0
            public func init(age: Int32) {
                self.age := age
            }
            public func getAge() -> Int32 {
                return self.age
            }
            public mutating func setAge(age: Int32) {
                self.age := age
            }
        }
        """
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(source: objDecl, environment: env)
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "var p: Person := Person(25)", environment: env)
        _ = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "p.setAge(26)", environment: env)
        let (out, val) = try LilaInterpreter.runInteractiveAndCaptureOutput(source: "p.getAge()", environment: env)
        XCTAssertEqual(out, "26\n")
        XCTAssertEqual(val, .int32(26))
    }

    // MARK: - Audit: Float IEEE 754, Nested Mutation, Control Flow & Shadowing

    func testNonFiniteFloatsAndConversions() throws {
        let source = """
        func main() {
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
        XCTAssertEqual(
            try LilaInterpreter.runAndCaptureOutput(source: source),
            "inf\nnan\nfalse\ntrue\nfalse\ninf\n"
        )

        let nanToInt = """
        func main() {
            let infVal := 1.0e308 * 10.0
            let nanVal := infVal - infVal
            let i := Int(nanVal)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: nanToInt)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .conversionOverflow(from: "Float64", to: "Int64"))
        }

        let infToInt = """
        func main() {
            let infVal := 1.0e308 * 10.0
            let i := Int32(infVal)
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: infToInt)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .conversionOverflow(from: "Float64", to: "Int32"))
        }
    }

    func testNestedSelfMutationInitMethodAndControlFlowEdgeCases() throws {
        let nestedMutation = """
        struct Inner { x: Int32 }
        object Holder {
            public var inner: Inner
            public mutating func bump() {
                self.inner.x := self.inner.x + 1
            }
        }
        object Outer {
            public var holder: Holder
            public mutating func advance() {
                self.holder.bump()
                self.holder.inner.x := self.holder.inner.x + 10
            }
        }
        func main() {
            var o := Outer(holder: Holder(inner: Inner(x: 1)))
            o.advance()
            println(o.holder.inner.x)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: nestedMutation), "12\n")

        let uninitMethodReadInInit = """
        object Bad {
            private let val: Int32
            func init() {
                let x := self.readVal()
                self.val := x
            }
            func readVal() -> Int32 {
                return self.val
            }
        }
        func main() {
            let b := Bad()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: uninitMethodReadInInit)) { err in
            XCTAssertEqual(err as? LilaCompileError, .selfUsedBeforeInit(type: "Bad", uninitializedField: "val"))
        }

        let missingReturn = """
        func f(flag: Bool) -> Int {
            if flag {
                return 1
            }
        }
        func main() {
            println(f(false))
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: missingReturn)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .typeMismatch(expected: "Int64", actual: "Void"))
        }

        let globalInitFailure = """
        @sideEffects(IO.Console)
        func boom() -> Int {
            println("before boom")
            return 1 / 0
        }
        let g := boom()
        func main() {
            println("main reached")
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: globalInitFailure)) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .divisionByZero)
        }

        let whileMatchAndForBounds = """
        union Step = | Skip | Stop | Value(n: Int)
        func main() {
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
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: whileMatchAndForBounds), "4\n6\n")

        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "func main() { continue }")) { err in
            XCTAssertEqual(err as? LilaCompileError, .invalidControlFlow("continue outside of loop"))
        }
    }

    func testCrossCategoryLexicalShadowing() throws {
        let source = """
        struct Foo { x: Int }
        func main() {
            func Foo(v: Int) -> Int {
                return v * 10
            }
            println(Foo(4))
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: source), "40\n")
    }

    func testMutatingMethodReevaluatesReceiverAfterArgsAndDefaultedLetOverride() throws {
        // Receiver mutation occurring while evaluating call arguments must not be overwritten.
        let receiverMutation = """
        object Counter {
            public var n: Int
            public mutating func incAndReturn() -> Int {
                self.n := self.n + 1
                return self.n * 10
            }
            public mutating func add(delta: Int) {
                self.n := self.n + delta
            }
        }
        func main() {
            var c := Counter(n: 0)
            c.add(c.incAndReturn())
            println(c.n)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: receiverMutation), "11\n")

        // A defaulted `let` field may be overridden once in `func init`, but not twice.
        let overrideOnce = """
        object Config {
            public let port: Int := 8080
            func init(port: Int) {
                self.port := port
            }
        }
        func main() {
            let c := Config(port: 9090)
            println(c.port)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: overrideOnce), "9090\n")

        let overrideTwice = """
        object BadConfig {
            public let port: Int := 8080
            func init() {
                self.port := 1000
                self.port := 2000
            }
        }
        func main() {
            let c := BadConfig()
        }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: overrideTwice)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotAssignToImmutableField(type: "BadConfig", field: "port"))
        }
    }

    func testLoopScopeReuseAndLocalClosureIsolationAndChainedMutatingPath() throws {
        // Loop scope reuse resets local variables safely while isolating local declarations
        let loops = """
        func main() {
            var total := 0
            for i in 1..100 {
                let doubled := i * 2
                var acc := doubled
                acc := acc + 1
                total := total + acc
            }
            println(total)

            func dummy() -> Int { return -1 }
            var savedFn: () -> Int := dummy
            var j := 0
            var funcsSum := 0
            while j < 4 {
                let captured := j * 10 + 1
                func getCaptured() -> Int {
                    return captured
                }
                let f := getCaptured
                if j == 0 {
                    savedFn := f
                }
                funcsSum := funcsSum + f()
                j := j + 1
            }
            println(funcsSum)
            println(savedFn())
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: loops), "10200\n64\n1\n")

        // Chained nested mutating method call on struct->object path updates through ResolvedMutableTarget
        let chainedMutating = """
        object Leaf {
            public var count: Int
            public mutating func addAndGet(n: Int) -> Int {
                self.count := self.count + n
                return self.count
            }
        }
        struct Branch { leaf: Leaf }
        struct Root { branch: Branch }
        func main() {
            var r := Root(branch: Branch(leaf: Leaf(count: 5)))
            let res := r.branch.leaf.addAndGet(r.branch.leaf.addAndGet(3))
            println(res)
            println(r.branch.leaf.count)
        }
        """
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: chainedMutating), "16\n16\n")
    }

    func testSingleExpressionFunctions() throws {
        let source = """
        func isPositive(n: Int32) -> Bool = n > 0

        func square(n: Int32) -> Int32 = n * n

        func add(a: Int32, b: Int32) -> Int32 =
            a + b

        @sideEffects(IO.Console)
        func printHello() -> Void = println("Hello!")

        func identity<T>(x: T) -> T = x

        comptime func ctDouble(n: Int) -> Int = n * 2

        object Vec2 {
            public var x: Int32
            public var y: Int32

            public func sum() -> Int32 = self.x + self.y

            public mutating func bumpX() -> Int32 {
                self.x := self.x + 1
                return self.x
            }

            public mutating func bumpTwice() -> Int32 = self.bumpX() + self.bumpX()

            public operator +(lhs: Vec2, rhs: Vec2) -> Vec2 = Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
        }

        func apply(f: (Int32) -> Int32, x: Int32) -> Int32 = f(x)

        func main() {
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
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "true\nfalse\n36\n35\nHello!\nhi\n42\n5\n35\n7\n4\n49\n")

        // Single-expression `main` returning Void works directly.
        let singleExprMain = #"func main() -> Void = println("single-expr main")"#
        XCTAssertEqual(try LilaInterpreter.runAndCaptureOutput(source: singleExprMain), "single-expr main\n")

        // Type mismatch on return value is rejected at compile time.
        let wrongReturnType = """
        func bad(n: Int32) -> Bool = n * n
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: wrongReturnType)) { err in
            XCTAssertTrue(err is LilaCompileError)
        }

        // Returning a non-Void expression from a `-> Void` single-expression function is rejected.
        let nonVoidInVoid = """
        func bad() -> Void = 42
        func main() {}
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: nonVoidInVoid)) { err in
            XCTAssertTrue(err is LilaCompileError)
        }

        // Side-effect checking still applies to single-expression functions.
        let missingSideEffects = """
        func printHello() -> Void = println("Hello!")
        func main() { printHello() }
        """
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: missingSideEffects)) { err in
            XCTAssertTrue(err is LilaCompileError)
        }
    }
}
