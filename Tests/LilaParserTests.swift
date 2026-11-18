import XCTest
@testable import LilaCompiler

final class LilaParserTests: XCTestCase {

    // MARK: Required scenarios

    /// a) Operator precedence: `*` binds tighter than `+`.
    func testOperatorPrecedence() throws {
        let program = try parseLila(source: "let count: Int32 := 10 + 2 * 5")
        XCTAssertEqual(program, [
            .letDecl(
                name: "count",
                type: .int32,
                value: .binary(
                    op: .add,
                    lhs: .integer(10),
                    rhs: .binary(op: .multiply, lhs: .integer(2), rhs: .integer(5))
                )
            ),
        ])
    }

    /// b) String concatenation.
    func testStringConcatenation() throws {
        let program = try parseLila(source: #"var name: String := "Hello " ++ "world""#)
        XCTAssertEqual(program, [
            .varDecl(
                name: "name",
                type: .string,
                value: .binary(op: .concat, lhs: .string("Hello "), rhs: .string("world"))
            ),
        ])
    }

    /// c) Multi-line program with terminators, if/else and built-ins.
    func testMultiLineProgramWithIfElse() throws {
        let source = """
        let count: Int32 := 20
        var name: String := "Hello " ++ "world"
        if count == 20 {
            println(name)
        } else {
            print("No")
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(name: "count", type: .int32, value: .integer(20)),
            .varDecl(
                name: "name",
                type: .string,
                value: .binary(op: .concat, lhs: .string("Hello "), rhs: .string("world"))
            ),
            .ifElse(
                cond: .binary(op: .equal, lhs: .variable("count"), rhs: .integer(20)),
                thenBranch: [.builtInCall(name: "println", arg: .variable("name"))],
                elseBranch: [.builtInCall(name: "print", arg: .string("No"))]
            ),
        ])
    }

    // MARK: Expressions

    func testSubtractionIsLeftAssociative() throws {
        let program = try parseLila(source: "let x: Int32 := 10 - 2 - 3")
        XCTAssertEqual(program, [
            .letDecl(
                name: "x",
                type: .int32,
                value: .binary(
                    op: .subtract,
                    lhs: .binary(op: .subtract, lhs: .integer(10), rhs: .integer(2)),
                    rhs: .integer(3)
                )
            ),
        ])
    }

    func testDivisionAndMultiplicationAreLeftAssociative() throws {
        let program = try parseLila(source: "let x: Int32 := 8 / 2 * 3")
        XCTAssertEqual(program, [
            .letDecl(
                name: "x",
                type: .int32,
                value: .binary(
                    op: .multiply,
                    lhs: .binary(op: .divide, lhs: .integer(8), rhs: .integer(2)),
                    rhs: .integer(3)
                )
            ),
        ])
    }

    func testParenthesesOverridePrecedence() throws {
        let program = try parseLila(source: "let x: Int32 := (1 + 2) * 3")
        XCTAssertEqual(program, [
            .letDecl(
                name: "x",
                type: .int32,
                value: .binary(
                    op: .multiply,
                    lhs: .binary(op: .add, lhs: .integer(1), rhs: .integer(2)),
                    rhs: .integer(3)
                )
            ),
        ])
    }

    func testNewlinesAreIgnoredInsideParentheses() throws {
        let program = try parseLila(source: "let x: Int32 := (1 +\n  2) * 3")
        XCTAssertEqual(program, [
            .letDecl(
                name: "x",
                type: .int32,
                value: .binary(
                    op: .multiply,
                    lhs: .binary(op: .add, lhs: .integer(1), rhs: .integer(2)),
                    rhs: .integer(3)
                )
            ),
        ])
    }

    func testArithmeticBindsTighterThanComparison() throws {
        let program = try parseLila(source: "let b: Bool := 1 + 2 <= 3 * 4")
        XCTAssertEqual(program, [
            .letDecl(
                name: "b",
                type: .bool,
                value: .binary(
                    op: .lessThanOrEqual,
                    lhs: .binary(op: .add, lhs: .integer(1), rhs: .integer(2)),
                    rhs: .binary(op: .multiply, lhs: .integer(3), rhs: .integer(4))
                )
            ),
        ])
    }

    func testAllComparisonOperators() throws {
        let cases: [(String, LilaBinaryOp)] = [
            ("==", .equal), ("!=", .notEqual), ("<", .lessThan),
            ("<=", .lessThanOrEqual), (">", .greaterThan), (">=", .greaterThanOrEqual),
        ]
        for (symbol, op) in cases {
            let program = try parseLila(source: "let b: Bool := a \(symbol) 1")
            XCTAssertEqual(program, [
                .letDecl(name: "b", type: .bool, value: .binary(op: op, lhs: .variable("a"), rhs: .integer(1))),
            ], "operator \(symbol)")
        }
    }

    func testChainedComparisonIsRejected() {
        XCTAssertThrowsError(try parseLila(source: "let b: Bool := 1 < 2 < 3")) { error in
            XCTAssertTrue(error is LilaParseError)
        }
    }

    func testBooleanLiterals() throws {
        let program = try parseLila(source: "let a: Bool := true\nlet b: Bool := false")
        XCTAssertEqual(program, [
            .letDecl(name: "a", type: .bool, value: .boolean(true)),
            .letDecl(name: "b", type: .bool, value: .boolean(false)),
        ])
    }

    // MARK: Integers and minus

    func testNegativeLiteralVersusSubtraction() throws {
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -5"), [
            .letDecl(name: "x", type: .int32, value: .integer(-5)),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := 10 -5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .integer(10), rhs: .integer(5))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := a-5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .variable("a"), rhs: .integer(5))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := a - -5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .variable("a"), rhs: .integer(-5))),
        ])
    }

    func testInt32Bounds() throws {
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -2147483648"), [
            .letDecl(name: "x", type: .int32, value: .integer(Int32.min)),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := 2147483647"), [
            .letDecl(name: "x", type: .int32, value: .integer(Int32.max)),
        ])
        XCTAssertThrowsError(try parseLila(source: "let x: Int32 := 2147483648"))
    }

    func testUnaryMinusOnNonLiteralIsRejected() {
        XCTAssertThrowsError(try parseLila(source: "let x: Int32 := -a"))
        XCTAssertThrowsError(try parseLila(source: "let x: Int32 := -(1)"))
    }

    // MARK: Strings

    func testStringEscapes() throws {
        let program = try parseLila(source: #"print("a\nb\t\"c\"\\")"#)
        XCTAssertEqual(program, [
            .builtInCall(name: "print", arg: .string("a\nb\t\"c\"\\")),
        ])
    }

    func testInvalidStrings() {
        XCTAssertThrowsError(try parseLila(source: #"print("\q")"#))
        XCTAssertThrowsError(try parseLila(source: "print(\"a\nb\")"))
        XCTAssertThrowsError(try parseLila(source: #"print("abc)"#))
    }

    // MARK: Terminators

    func testSemicolonsBlankLinesAndCRLF() throws {
        let expected: [LilaStmt] = [
            .builtInCall(name: "print", arg: .integer(1)),
            .builtInCall(name: "print", arg: .integer(2)),
        ]
        XCTAssertEqual(try parseLila(source: "print(1); print(2)"), expected)
        XCTAssertEqual(try parseLila(source: "\n\n;print(1);;\n\n print(2) ;\n"), expected)
        XCTAssertEqual(try parseLila(source: "print(1)\r\nprint(2)\r\n"), expected)
    }

    func testEmptyAndWhitespaceOnlySource() throws {
        XCTAssertEqual(try parseLila(source: ""), [])
        XCTAssertEqual(try parseLila(source: "  \n\t\n"), [])
    }

    func testTwoStatementsOnOneLineNeedATerminator() {
        XCTAssertThrowsError(try parseLila(source: "let a: Int32 := 1 let b: Int32 := 2"))
    }

    func testStatementAfterClosingBraceNeedsATerminator() {
        XCTAssertThrowsError(try parseLila(source: "if a { print(1) } print(2)"))
    }

    // MARK: Control flow

    func testSingleLineIfAndEmptyBlock() throws {
        XCTAssertEqual(try parseLila(source: "if x { print(1) }"), [
            .ifElse(cond: .variable("x"), thenBranch: [.builtInCall(name: "print", arg: .integer(1))], elseBranch: nil),
        ])
        XCTAssertEqual(try parseLila(source: "if x {} else {}"), [
            .ifElse(cond: .variable("x"), thenBranch: [], elseBranch: []),
        ])
    }

    func testNestedIf() throws {
        let source = """
        if a {
          if b {
            print(1)
          }
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .ifElse(
                cond: .variable("a"),
                thenBranch: [
                    .ifElse(
                        cond: .variable("b"),
                        thenBranch: [.builtInCall(name: "print", arg: .integer(1))],
                        elseBranch: nil
                    ),
                ],
                elseBranch: nil
            ),
        ])
    }

    func testElseMustBeOnTheSameLineAsClosingBrace() {
        XCTAssertThrowsError(try parseLila(source: "if x {\n}\nelse {\n}"))
    }

    func testElseIfIsNotSupported() {
        XCTAssertThrowsError(try parseLila(source: "if a {\n} else if b {\n}"))
    }

    func testMissingClosingBrace() {
        XCTAssertThrowsError(try parseLila(source: "if a {\n print(1)\n"))
    }

    // MARK: Names and types

    func testKeywordsCannotBeUsedAsNames() {
        XCTAssertThrowsError(try parseLila(source: "let if: Int32 := 1"))
        XCTAssertThrowsError(try parseLila(source: "let x: Int32 := print"))
    }

    func testIdentifiersMayContainKeywordsAsPrefixes() throws {
        XCTAssertEqual(try parseLila(source: "let iffy: Int32 := letter"), [
            .letDecl(name: "iffy", type: .int32, value: .variable("letter")),
        ])
    }

    func testCustomType() throws {
        XCTAssertEqual(try parseLila(source: "let p: Point := q"), [
            .letDecl(name: "p", type: .custom("Point"), value: .variable("q")),
        ])
    }

    // MARK: Diagnostics

    func testErrorsCarryLineAndColumn() {
        do {
            _ = try parseLila(source: "let x: Int32 := 1\nlet y: Int32 :=")
            XCTFail("expected a parse error")
        } catch let error as LilaParseError {
            XCTAssertEqual(error.line, 2)
            XCTAssertEqual(error.column, 16)
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }
}
