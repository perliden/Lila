import XCTest
@testable import LilaCompiler

final class LilaInterpreterTests: XCTestCase {

    // MARK: - Arithmetic & Expressions

    func testArithmeticEvaluation() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        let a: Int32 := 10 + 2 * 5
        let b: Int32 := (10 + 2) * 5
        let c: Int32 := 20 - 5 - 3
        let d: Int32 := 24 / 4 / 2
        println(a)
        println(b)
        println(c)
        println(d)
        """)
        XCTAssertEqual(output, "20\n60\n12\n3\n")
    }

    func testDivisionByZero() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: Int32 := 10 / 0")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .divisionByZero)
        }
    }

    func testIntegerOverflowOnAddition() {
        let maxInt = Int32.max
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: Int32 := \(maxInt) + 1")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnSubtraction() {
        let minInt = Int32.min
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: Int32 := \(minInt) - 1")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnMultiplication() {
        let maxInt = Int32.max
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: Int32 := \(maxInt) * 2")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    func testIntegerOverflowOnDivision() {
        let minInt = Int32.min
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: Int32 := \(minInt) / -1")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
        }
    }

    // MARK: - Strings and Built-ins

    func testStringConcatenationAndPrinting() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        var greeting: String := "Hello" ++ " " ++ "world!"
        print(greeting)
        println(" - Done.")
        """)
        XCTAssertEqual(output, "Hello world! - Done.\n")
    }

    // MARK: - Comparisons

    func testComparisons() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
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
        """)
        XCTAssertEqual(output, "true\nfalse\ntrue\ntrue\ntrue\nfalse\ntrue\ntrue\ntrue\ntrue\n")
    }

    func testComparisonTypeMismatch() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let b: Bool := 10 == true")) { error in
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
        let x: Int32 := 100
        if true {
            let x: Int32 := 200
            println(x)
        }
        println(x)
        """)
        XCTAssertEqual(output, "200\n100\n")
    }

    func testUndefinedVariable() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "println(unknownVar)")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .undefinedVariable("unknownVar"))
        }
    }

    func testDuplicateVariableInSameScope() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        let x: Int32 := 1
        let x: Int32 := 2
        """)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .duplicateVariable("x"))
        }
    }

    func testInnerVariableOutOfScope() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        if true {
            let inner: Int32 := 42
        }
        println(inner)
        """)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .undefinedVariable("inner"))
        }
    }

    func testDeclarationTypeMismatch() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: #"let x: Int32 := "not an int""#)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "Int32", actual: "String"))
        }
    }

    func testCustomTypeDeclarationFails() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: "let x: MyType := 10")) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "MyType", actual: "Int32"))
        }
    }

    // MARK: - Control Flow

    func testIfElseBranching() throws {
        let output = try LilaInterpreter.runAndCaptureOutput(source: """
        let flag: Bool := false
        if flag {
            println("Branch true")
        } else {
            println("Branch false")
        }
        """)
        XCTAssertEqual(output, "Branch false\n")
    }

    func testNonBooleanConditionInIf() {
        XCTAssertThrowsError(try LilaInterpreter.runAndCaptureOutput(source: """
        if 42 {
            println("bad")
        }
        """)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .typeMismatch(expected: "Bool", actual: "Int32"))
        }
    }

    func testPromptScenarioMultiLineProgram() throws {
        let source = """
        let count: Int32 := 20
        var name: String := "Hello " ++ "world"
        if count == 20 {
            println(name)
        } else {
            print("No")
        }
        """
        let output = try LilaInterpreter.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "Hello world\n")
    }
}
