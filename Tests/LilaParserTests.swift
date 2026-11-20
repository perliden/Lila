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

    func testUnaryMinusOnNonLiteralIsSupported() throws {
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -a"), [
            .letDecl(name: "x", type: .int32, value: .unary(op: .negate, expr: .variable("a"))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -(1)"), [
            .letDecl(name: "x", type: .int32, value: .unary(op: .negate, expr: .integer(1))),
        ])
    }

    // MARK: Comments

    func testLineComments() throws {
        let source = """
        // Leading comment
        let x: Int32 := 10 // Trailing comment
        // Middle comment
        let y: Int32 := 20
        // Trailing comment without newline
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(name: "x", type: .int32, value: .integer(10)),
            .letDecl(name: "y", type: .int32, value: .integer(20)),
        ])
    }

    func testBlockComments() throws {
        let source = """
        /* Multi-line
           comment */
        let x: /* inline comment */ Int32 := 10 + /* inline */ 5
        /* Trailing block comment */
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(
                name: "x",
                type: .int32,
                value: .binary(op: .add, lhs: .integer(10), rhs: .integer(5))
            ),
        ])
    }

    func testNestedBlockComments() throws {
        let source = "/* outer /* inner /* deep */ */ back */ let x: Int32 := 42"
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(name: "x", type: .int32, value: .integer(42)),
        ])
    }

    func testUnterminatedBlockComment() {
        XCTAssertThrowsError(try parseLila(source: "/* not closed"))
    }

    // MARK: Reassignment

    func testVariableReassignment() throws {
        let source = "x := 42"
        XCTAssertEqual(try parseLila(source: source), [
            .assignment(name: "x", value: .integer(42)),
        ])
    }

    func testMemberReassignment() throws {
        let source = "p.x := 10"
        XCTAssertEqual(try parseLila(source: source), [
            .memberAssignment(target: .variable("p"), member: "x", value: .integer(10)),
        ])
    }

    // MARK: Loops and Control Flow

    func testWhileLoopParsing() throws {
        let source = """
        while count > 0 {
            count := count - 1
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .whileLoop(
                cond: .binary(op: .greaterThan, lhs: .variable("count"), rhs: .integer(0)),
                body: [
                    .assignment(
                        name: "count",
                        value: .binary(op: .subtract, lhs: .variable("count"), rhs: .integer(1))
                    ),
                ]
            ),
        ])
    }

    func testForLoopParsing() throws {
        let source = """
        for i in 1..5 {
            println(i)
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .forLoop(
                varName: "i",
                start: .integer(1),
                end: .integer(5),
                body: [.builtInCall(name: "println", arg: .variable("i"))]
            ),
        ])
    }

    func testBreakAndContinueParsing() throws {
        let source = """
        while true {
            if false {
                continue
            }
            break
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .whileLoop(
                cond: .boolean(true),
                body: [
                    .ifElse(
                        cond: .boolean(false),
                        thenBranch: [.continueStmt],
                        elseBranch: nil
                    ),
                    .breakStmt,
                ]
            ),
        ])
    }

    // MARK: Logical Operators

    func testLogicalAndAndOrParsing() throws {
        let source = "let b: Bool := true && false || !true"
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(
                name: "b",
                type: .bool,
                value: .binary(
                    op: .logicalOr,
                    lhs: .binary(op: .logicalAnd, lhs: .boolean(true), rhs: .boolean(false)),
                    rhs: .unary(op: .not, expr: .boolean(true))
                )
            ),
        ])
    }

    // MARK: Functions

    func testFuncDeclarationParsing() throws {
        let source = """
        func add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .funcDecl(
                name: "add",
                params: [
                    LilaParam(name: "a", type: .int32),
                    LilaParam(name: "b", type: .int32),
                ],
                returnType: .int32,
                body: [
                    .returnStmt(.binary(op: .add, lhs: .variable("a"), rhs: .variable("b"))),
                ]
            ),
        ])
    }

    func testFuncDeclarationVoidParsing() throws {
        let source = """
        func greet() {
            println("hi")
            return
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .funcDecl(
                name: "greet",
                params: [],
                returnType: .void,
                body: [
                    .builtInCall(name: "println", arg: .string("hi")),
                    .returnStmt(nil),
                ]
            ),
        ])
    }

    func testFunctionCallParsing() throws {
        let source = "let x: Int32 := add(1, 2)"
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(
                name: "x",
                type: .int32,
                value: .call(name: "add", args: [
                    LilaCallArg(label: nil, expr: .integer(1)),
                    LilaCallArg(label: nil, expr: .integer(2)),
                ])
            ),
        ])
    }

    // MARK: Structs

    func testStructDeclarationCommaParsing() throws {
        let source = "struct Point { x: Int32, y: Int32 }"
        XCTAssertEqual(try parseLila(source: source), [
            .structDecl(name: "Point", fields: [
                LilaStructField(name: "x", type: .int32),
                LilaStructField(name: "y", type: .int32),
            ]),
        ])
    }

    func testStructDeclarationNewlineParsing() throws {
        let source = """
        struct Point {
            x: Int32
            y: Int32
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .structDecl(name: "Point", fields: [
                LilaStructField(name: "x", type: .int32),
                LilaStructField(name: "y", type: .int32),
            ]),
        ])
    }

    func testStructInstantiationAndMemberAccessParsing() throws {
        let source = """
        let p: Point := Point(x: 10, y: 20)
        let px: Int32 := p.x
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(
                name: "p",
                type: .custom("Point"),
                value: .call(name: "Point", args: [
                    LilaCallArg(label: "x", expr: .integer(10)),
                    LilaCallArg(label: "y", expr: .integer(20)),
                ])
            ),
            .letDecl(
                name: "px",
                type: .int32,
                value: .memberAccess(target: .variable("p"), member: "x")
            ),
        ])
    }

    // MARK: Objects

    func testObjectDeclarationParsing() throws {
        let source = """
        object Person {
            private var age: Int32 := 0
            public let name: String
            var hiddenTag: String := "none"

            func init(name: String, age: Int32) {
                self.name := name
                self.age := age
            }

            public func getAge() -> Int32 {
                return self.age
            }

            public mutating func setAge(age: Int32) {
                self.age := age
            }

            func helper() {
                self.setAge(1)
            }
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .objectDecl(
                name: "Person",
                fields: [
                    LilaObjectField(visibility: .private, isMutable: true, name: "age", type: .int32, defaultValue: .integer(0)),
                    LilaObjectField(visibility: .public, isMutable: false, name: "name", type: .string, defaultValue: nil),
                    LilaObjectField(visibility: .private, isMutable: true, name: "hiddenTag", type: .string, defaultValue: .string("none")),
                ],
                initializer: LilaObjectInit(
                    visibility: .public,
                    params: [
                        LilaParam(name: "name", type: .string),
                        LilaParam(name: "age", type: .int32),
                    ],
                    body: [
                        .memberAssignment(target: .selfRef, member: "name", value: .variable("name")),
                        .memberAssignment(target: .selfRef, member: "age", value: .variable("age")),
                    ]
                ),
                methods: [
                    LilaObjectMethod(
                        visibility: .public,
                        isMutating: false,
                        name: "getAge",
                        params: [],
                        returnType: .int32,
                        body: [.returnStmt(.memberAccess(target: .selfRef, member: "age"))]
                    ),
                    LilaObjectMethod(
                        visibility: .public,
                        isMutating: true,
                        name: "setAge",
                        params: [LilaParam(name: "age", type: .int32)],
                        returnType: .void,
                        body: [.memberAssignment(target: .selfRef, member: "age", value: .variable("age"))]
                    ),
                    LilaObjectMethod(
                        visibility: .private,
                        isMutating: false,
                        name: "helper",
                        params: [],
                        returnType: .void,
                        body: [.expr(.methodCall(target: .selfRef, method: "setAge", args: [LilaCallArg(expr: .integer(1))]))]
                    ),
                ]
            ),
        ])
    }

    func testObjectInitExplicitVisibilitiesAndEmptyObject() throws {
        let source = """
        object Empty {}
        object Secret {
            private func init() {}
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .objectDecl(name: "Empty", fields: [], initializer: nil, methods: []),
            .objectDecl(
                name: "Secret",
                fields: [],
                initializer: LilaObjectInit(visibility: .private, params: [], body: []),
                methods: []
            ),
        ])
    }

    func testMethodCallAndChainingParsing() throws {
        let source = """
        let a: Int32 := p.getAge()
        let b: Int32 := Person(30).getAge()
        p.setAge(31)
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(
                name: "a",
                type: .int32,
                value: .methodCall(target: .variable("p"), method: "getAge", args: [])
            ),
            .letDecl(
                name: "b",
                type: .int32,
                value: .methodCall(
                    target: .call(name: "Person", args: [LilaCallArg(expr: .integer(30))]),
                    method: "getAge",
                    args: []
                )
            ),
            .expr(.methodCall(target: .variable("p"), method: "setAge", args: [LilaCallArg(expr: .integer(31))])),
        ])
    }

    func testObjectSyntaxErrors() {
        // Field without let/var
        XCTAssertThrowsError(try parseLila(source: "object P { private age: Int32 }"))
        // Method without func
        XCTAssertThrowsError(try parseLila(source: "object P { public getAge() -> Int32 { return 1 } }"))
        // Init without func
        XCTAssertThrowsError(try parseLila(source: "object P { public init() {} }"))
        // Mutating init
        XCTAssertThrowsError(try parseLila(source: "object P { mutating func init() {} }"))
        // Init with return type
        XCTAssertThrowsError(try parseLila(source: "object P { func init() -> Int32 {} }"))
        // Duplicate init
        XCTAssertThrowsError(try parseLila(source: "object P { func init() {}\n func init(x: Int32) {} }"))
        // Duplicate member names (field and method)
        XCTAssertThrowsError(try parseLila(source: "object P { var age: Int32\n func age() {} }"))
        // Mutating on field
        XCTAssertThrowsError(try parseLila(source: "object P { mutating var age: Int32 }"))
        // Missing terminator between members on same line
        XCTAssertThrowsError(try parseLila(source: "object P { var a: Int32 var b: Int32 }"))
        // Assigning directly to self
        XCTAssertThrowsError(try parseLila(source: "object P { mutating func f() { self := p } }"))
        // Visibility or mutating keywords outside object
        XCTAssertThrowsError(try parseLila(source: "public let x: Int32 := 1"))
        XCTAssertThrowsError(try parseLila(source: "private func foo() {}"))
        XCTAssertThrowsError(try parseLila(source: "mutating func foo() {}"))
        // Calling p.init()
        XCTAssertThrowsError(try parseLila(source: "p.init()"))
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
