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
                    lhs: .intLiteral("10"),
                    rhs: .binary(op: .multiply, lhs: .intLiteral("2"), rhs: .intLiteral("5"))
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
            .letDecl(name: "count", type: .int32, value: .intLiteral("20")),
            .varDecl(
                name: "name",
                type: .string,
                value: .binary(op: .concat, lhs: .string("Hello "), rhs: .string("world"))
            ),
            .ifElse(
                cond: .binary(op: .equal, lhs: .variable("count"), rhs: .intLiteral("20")),
                thenBranch: [.expr(.call(name: "println", args: [LilaCallArg(expr: .variable("name"))]))],
                elseBranch: [.expr(.call(name: "print", args: [LilaCallArg(expr: .string("No"))]))]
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
                    lhs: .binary(op: .subtract, lhs: .intLiteral("10"), rhs: .intLiteral("2")),
                    rhs: .intLiteral("3")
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
                    lhs: .binary(op: .divide, lhs: .intLiteral("8"), rhs: .intLiteral("2")),
                    rhs: .intLiteral("3")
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
                    lhs: .binary(op: .add, lhs: .intLiteral("1"), rhs: .intLiteral("2")),
                    rhs: .intLiteral("3")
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
                    lhs: .binary(op: .add, lhs: .intLiteral("1"), rhs: .intLiteral("2")),
                    rhs: .intLiteral("3")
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
                    lhs: .binary(op: .add, lhs: .intLiteral("1"), rhs: .intLiteral("2")),
                    rhs: .binary(op: .multiply, lhs: .intLiteral("3"), rhs: .intLiteral("4"))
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
                .letDecl(name: "b", type: .bool, value: .binary(op: op, lhs: .variable("a"), rhs: .intLiteral("1"))),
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

    // MARK: Integers, floats, and minus

    func testNegativeLiteralVersusSubtraction() throws {
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -5"), [
            .letDecl(name: "x", type: .int32, value: .intLiteral("-5")),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := 10 -5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .intLiteral("10"), rhs: .intLiteral("5"))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := a-5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .variable("a"), rhs: .intLiteral("5"))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := a - -5"), [
            .letDecl(name: "x", type: .int32, value: .binary(op: .subtract, lhs: .variable("a"), rhs: .intLiteral("-5"))),
        ])
    }

    func testBoundaryAndLargeIntegerLiteralsParse() throws {
        XCTAssertEqual(try parseLila(source: "let a: Int16 := -32768"), [
            .letDecl(name: "a", type: .int16, value: .intLiteral("-32768")),
        ])
        XCTAssertEqual(try parseLila(source: "let b: Int32 := -2147483648"), [
            .letDecl(name: "b", type: .int32, value: .intLiteral("-2147483648")),
        ])
        XCTAssertEqual(try parseLila(source: "let c: Int64 := -9223372036854775808"), [
            .letDecl(name: "c", type: .int64, value: .intLiteral("-9223372036854775808")),
        ])
        XCTAssertEqual(try parseLila(source: "let u: UInt64 := 18446744073709551615"), [
            .letDecl(name: "u", type: .uint64, value: .intLiteral("18446744073709551615")),
        ])
    }

    func testFloatLiteralsAndDisambiguationFromRanges() throws {
        XCTAssertEqual(try parseLila(source: "let pi := 3.141592653589793"), [
            .letDecl(name: "pi", type: nil, value: .floatLiteral("3.141592653589793")),
        ])
        XCTAssertEqual(try parseLila(source: "let neg := -0.5"), [
            .letDecl(name: "neg", type: nil, value: .floatLiteral("-0.5")),
        ])
        XCTAssertEqual(try parseLila(source: "let big := 1.0e20"), [
            .letDecl(name: "big", type: nil, value: .floatLiteral("1.0e20")),
        ])
        XCTAssertEqual(try parseLila(source: "for i in 1..5 { println(i) }"), [
            .forLoop(
                varName: "i",
                start: .intLiteral("1"),
                end: .intLiteral("5"),
                body: [.expr(.call(name: "println", args: [LilaCallArg(expr: .variable("i"))]))]
            ),
        ])
    }

    func testUnsupportedNumericSuffixesRejected() {
        XCTAssertThrowsError(try parseLila(source: "let a := 100u32"))
        XCTAssertThrowsError(try parseLila(source: "let b := 100u64"))
        XCTAssertThrowsError(try parseLila(source: "let c := 1.5f"))
    }

    func testNumericTypeAnnotationsAndAliases() throws {
        let source = """
        let a: Int := 1
        let b: Int16 := 2
        let c: Int32 := 3
        let d: Int64 := 4
        let e: UInt16 := 5
        let f: UInt32 := 6
        let g: UInt64 := 7
        let h: Float := 8.0
        let i: Float32 := 9.0
        let j: Float64 := 10.0
        """
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(name: "a", type: .int64, value: .intLiteral("1")),
            .letDecl(name: "b", type: .int16, value: .intLiteral("2")),
            .letDecl(name: "c", type: .int32, value: .intLiteral("3")),
            .letDecl(name: "d", type: .int64, value: .intLiteral("4")),
            .letDecl(name: "e", type: .uint16, value: .intLiteral("5")),
            .letDecl(name: "f", type: .uint32, value: .intLiteral("6")),
            .letDecl(name: "g", type: .uint64, value: .intLiteral("7")),
            .letDecl(name: "h", type: .float64, value: .floatLiteral("8.0")),
            .letDecl(name: "i", type: .float32, value: .floatLiteral("9.0")),
            .letDecl(name: "j", type: .float64, value: .floatLiteral("10.0")),
        ])
    }

    func testOptionalTypeAnnotationsAndStrictColonEquals() throws {
        XCTAssertEqual(try parseLila(source: "let a := 100\nvar b := 3.14"), [
            .letDecl(name: "a", type: nil, value: .intLiteral("100")),
            .varDecl(name: "b", type: nil, value: .floatLiteral("3.14")),
        ])
        XCTAssertThrowsError(try parseLila(source: "let a = 100"))
        XCTAssertThrowsError(try parseLila(source: "var a: Int = 100"))
    }

    func testNewtypeAndAliasParsing() throws {
        let source = """
        newtype CustomerID = Int
        newtype SpecialID = CustomerID
        alias Text = String
        alias calc = calculateSomething
        """
        XCTAssertEqual(try parseLila(source: source), [
            .newtypeDecl(name: "CustomerID", underlyingType: .int64),
            .newtypeDecl(name: "SpecialID", underlyingType: .custom("CustomerID")),
            .aliasDecl(name: "Text", target: "String"),
            .aliasDecl(name: "calc", target: "calculateSomething"),
        ])
        XCTAssertThrowsError(try parseLila(source: "newtype A := Int"))
        XCTAssertThrowsError(try parseLila(source: "alias A := Int"))
        XCTAssertThrowsError(try parseLila(source: "newtype if = Int"))
        XCTAssertThrowsError(try parseLila(source: "alias A = 123"))
    }

    func testUnaryMinusOnNonLiteralIsSupported() throws {
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -a"), [
            .letDecl(name: "x", type: .int32, value: .unary(op: .negate, expr: .variable("a"))),
        ])
        XCTAssertEqual(try parseLila(source: "let x: Int32 := -(1)"), [
            .letDecl(name: "x", type: .int32, value: .unary(op: .negate, expr: .intLiteral("1"))),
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
            .letDecl(name: "x", type: .int32, value: .intLiteral("10")),
            .letDecl(name: "y", type: .int32, value: .intLiteral("20")),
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
                value: .binary(op: .add, lhs: .intLiteral("10"), rhs: .intLiteral("5"))
            ),
        ])
    }

    func testNestedBlockComments() throws {
        let source = "/* outer /* inner /* deep */ */ back */ let x: Int32 := 42"
        XCTAssertEqual(try parseLila(source: source), [
            .letDecl(name: "x", type: .int32, value: .intLiteral("42")),
        ])
    }

    func testUnterminatedBlockComment() {
        XCTAssertThrowsError(try parseLila(source: "/* not closed"))
    }

    // MARK: Reassignment

    func testVariableReassignment() throws {
        let source = "x := 42"
        XCTAssertEqual(try parseLila(source: source), [
            .assignment(name: "x", value: .intLiteral("42")),
        ])
    }

    func testMemberReassignment() throws {
        let source = "p.x := 10"
        XCTAssertEqual(try parseLila(source: source), [
            .memberAssignment(target: .variable("p"), member: "x", value: .intLiteral("10")),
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
                cond: .binary(op: .greaterThan, lhs: .variable("count"), rhs: .intLiteral("0")),
                body: [
                    .assignment(
                        name: "count",
                        value: .binary(op: .subtract, lhs: .variable("count"), rhs: .intLiteral("1"))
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
                start: .intLiteral("1"),
                end: .intLiteral("5"),
                body: [.expr(.call(name: "println", args: [LilaCallArg(expr: .variable("i"))]))]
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
        let source = "let b: Bool := true and false or not true"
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
        fn add(a: Int32, b: Int32) -> Int32 {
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
        fn greet() {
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
                    .expr(.call(name: "println", args: [LilaCallArg(expr: .string("hi"))])),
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
                    LilaCallArg(label: nil, expr: .intLiteral("1")),
                    LilaCallArg(label: nil, expr: .intLiteral("2")),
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
                    LilaCallArg(label: "x", expr: .intLiteral("10")),
                    LilaCallArg(label: "y", expr: .intLiteral("20")),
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

            fn init(name: String, age: Int32) {
                self.name := name
                self.age := age
            }

            public fn getAge() -> Int32 {
                return self.age
            }

            public mutating fn setAge(age: Int32) {
                self.age := age
            }

            fn helper() {
                self.setAge(1)
            }
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .objectDecl(
                name: "Person",
                fields: [
                    LilaObjectField(visibility: .private, isMutable: true, name: "age", type: .int32, defaultValue: .intLiteral("0")),
                    LilaObjectField(visibility: .public, isMutable: false, name: "name", type: .string, defaultValue: nil),
                    LilaObjectField(visibility: .isolated, isMutable: true, name: "hiddenTag", type: .string, defaultValue: .string("none")),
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
                        body: [.expr(.methodCall(target: .selfRef, method: "setAge", args: [LilaCallArg(expr: .intLiteral("1"))]))]
                    ),
                ]
            ),
        ])
    }

    func testObjectInitExplicitVisibilitiesAndEmptyObject() throws {
        let source = """
        object Empty {}
        object Secret {
            private fn init() {}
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
                    target: .call(name: "Person", args: [LilaCallArg(expr: .intLiteral("30"))]),
                    method: "getAge",
                    args: []
                )
            ),
            .expr(.methodCall(target: .variable("p"), method: "setAge", args: [LilaCallArg(expr: .intLiteral("31"))])),
        ])
    }

    func testObjectSyntaxErrors() {
        XCTAssertThrowsError(try parseLila(source: "object P { private age: Int32 }"))
        XCTAssertThrowsError(try parseLila(source: "object P { public getAge() -> Int32 { return 1 } }"))
        XCTAssertThrowsError(try parseLila(source: "object P { public init() {} }"))
        XCTAssertThrowsError(try parseLila(source: "object P { mutating fn init() {} }"))
        XCTAssertThrowsError(try parseLila(source: "object P { fn init() -> Int32 {} }"))
        XCTAssertThrowsError(try parseLila(source: "object P { fn init() {}\n fn init(x: Int32) {} }"))
        XCTAssertThrowsError(try parseLila(source: "object P { var age: Int32\n fn age() {} }"))
        XCTAssertThrowsError(try parseLila(source: "object P { mutating var age: Int32 }"))
        XCTAssertThrowsError(try parseLila(source: "object P { var a: Int32 var b: Int32 }"))
        XCTAssertThrowsError(try parseLila(source: "object P { mutating fn f() { self := p } }"))
        XCTAssertThrowsError(try parseLila(source: "public var x: Int32 := 1"))
        XCTAssertThrowsError(try parseLila(source: "isolated fn foo() {}"))
        XCTAssertThrowsError(try parseLila(source: "mutating fn foo() {}"))
        XCTAssertThrowsError(try parseLila(source: "p.init()"))
    }

    // MARK: Strings

    func testStringEscapes() throws {
        let program = try parseLila(source: #"print("a\nb\t\"c\"\\")"#)
        XCTAssertEqual(program, [
            .expr(.call(name: "print", args: [LilaCallArg(expr: .string("a\nb\t\"c\"\\"))])),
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
            .expr(.call(name: "print", args: [LilaCallArg(expr: .intLiteral("1"))])),
            .expr(.call(name: "print", args: [LilaCallArg(expr: .intLiteral("2"))])),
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
            .ifElse(cond: .variable("x"), thenBranch: [.expr(.call(name: "print", args: [LilaCallArg(expr: .intLiteral("1"))]))], elseBranch: nil),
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
                        thenBranch: [.expr(.call(name: "print", args: [LilaCallArg(expr: .intLiteral("1"))]))],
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

    func testElseIfDesugarsToNestedIfElse() throws {
        XCTAssertEqual(
            try parseLila(source: "if a {\n} else if b {\n} else {\n}"),
            [
                .ifElse(
                    cond: .variable("a"),
                    thenBranch: [],
                    elseBranch: [
                        .ifElse(
                            cond: .variable("b"),
                            thenBranch: [],
                            elseBranch: [],
                            isElseIf: true
                        ),
                    ]
                ),
            ]
        )
        XCTAssertEqual(
            try parseLila(source: "if a {\n} else {\n if b {\n }\n}"),
            [
                .ifElse(
                    cond: .variable("a"),
                    thenBranch: [],
                    elseBranch: [
                        .ifElse(
                            cond: .variable("b"),
                            thenBranch: [],
                            elseBranch: nil,
                            isElseIf: false
                        ),
                    ]
                ),
            ]
        )
        XCTAssertThrowsError(try parseLila(source: "if a {\n} else\nif b {\n}"))
    }

    func testMissingClosingBrace() {
        XCTAssertThrowsError(try parseLila(source: "if a {\n print(1)\n"))
    }

    // MARK: Names and types

    func testKeywordsCannotBeUsedAsNames() throws {
        XCTAssertThrowsError(try parseLila(source: "let if: Int32 := 1"))
        XCTAssertThrowsError(try parseLila(source: "let x: Int32 := while"))
        XCTAssertThrowsError(try parseLila(source: "let fn: Int32 := 1"))
        XCTAssertEqual(try parseLila(source: "let println := 1"), [
            .letDecl(name: "println", type: nil, value: .intLiteral("1")),
        ])
        XCTAssertEqual(try parseLila(source: "let x := print"), [
            .letDecl(name: "x", type: nil, value: .variable("print")),
        ])
        XCTAssertThrowsError(try parseLila(source: "func foo() {}"))
        XCTAssertEqual(try parseLila(source: "let func: Int32 := 1"), [
            .letDecl(name: "func", type: .int32, value: .intLiteral("1")),
        ])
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

    // MARK: Step 5 - Typespecs, Generics & Operators

    func testTypespecDeclarationsParsing() throws {
        let source = """
        typespec ThreadSafe
        typespec Container<T> = object {
            type Element: Number
            public let size: Int
            fn get(index: Int) -> T
            mutating fn set(index: Int, value: T)
            operator +(a: Self, b: Self) -> Self
        }
        typespec Combo = A | B & C
        sealed typespec Official for Alpha, Beta = object {
            fn id() -> Int
        }
        """
        XCTAssertEqual(try parseLila(source: source), [
            .typespecDecl(name: "ThreadSafe", isSealed: false, typeParams: [], permittedTypes: nil, body: nil),
            .typespecDecl(
                name: "Container",
                isSealed: false,
                typeParams: [LilaTypeParam(name: "T", constraint: nil)],
                permittedTypes: nil,
                body: .behavioral(members: [
                    .associatedType(name: "Element", constraint: .named(name: "Number", typeArgs: [])),
                    .field(isMutable: false, name: "size", type: .int64),
                    .method(isMutating: false, name: "get", params: [LilaParam(name: "index", type: .int64)], returnType: .custom("T")),
                    .method(isMutating: true, name: "set", params: [
                        LilaParam(name: "index", type: .int64),
                        LilaParam(name: "value", type: .custom("T")),
                    ], returnType: .void),
                    .operatorReq(op: .add, params: [
                        LilaParam(name: "a", type: .selfType),
                        LilaParam(name: "b", type: .selfType),
                    ], returnType: .selfType),
                ])
            ),
            .typespecDecl(
                name: "Combo",
                isSealed: false,
                typeParams: [],
                permittedTypes: nil,
                body: .union(
                    .named(name: "A", typeArgs: []),
                    .intersection(.named(name: "B", typeArgs: []), .named(name: "C", typeArgs: []))
                )
            ),
            .typespecDecl(
                name: "Official",
                isSealed: true,
                typeParams: [],
                permittedTypes: ["Alpha", "Beta"],
                body: .behavioral(members: [
                    .method(isMutating: false, name: "id", params: [], returnType: .int64),
                ])
            ),
        ])
    }

    func testGenericDeclsAndNestedTypesParsing() throws {
        let source = """
        struct Pair<A, B: Printable> implements Equatable {
            first: A
            second: B
        }
        object Box<T: Number> implements Container<T> {
            type Element = T
            public let item: T
            public operator +(a: Self, b: Self) -> Self {
                return Box(item: a.item + b.item)
            }
        }
        newtype UserId = Int implements Comparable
        alias IntPair = Pair<Int, String>
        fn id<T: Number & Comparable>(x: Box<Pair<T, String>>, y: T.Element) -> T {
            let b := id<Int32>(x, 1)
            let ok := a < b and c > d
            let type: Int := 42
            return y
        }
        """
        let parsed = try parseLila(source: source)
        XCTAssertEqual(parsed.count, 5)
        if case .structDecl(_, _, let name, let tp, let conf, _, _) = parsed[0] {
            XCTAssertEqual(name, "Pair")
            XCTAssertEqual(tp.count, 2)
            XCTAssertEqual(conf, [LilaTypespecRef(name: "Equatable")])
        } else {
            XCTFail("expected structDecl")
        }
        if case .aliasTypeDecl(_, let name, let targetType) = parsed[3] {
            XCTAssertEqual(name, "IntPair")
            XCTAssertEqual(targetType, .generic(name: "Pair", args: [.int64, .string]))
        } else {
            XCTFail("expected aliasTypeDecl")
        }
        if case .funcDecl(_, _, _, let name, let tp, let params, _, _, let body, _) = parsed[4] {
            XCTAssertEqual(name, "id")
            XCTAssertEqual(tp.count, 1)
            XCTAssertEqual(params[0].type, .generic(name: "Box", args: [.generic(name: "Pair", args: [.custom("T"), .string])]))
            XCTAssertEqual(params[1].type, .associated(base: .custom("T"), member: "Element"))
            XCTAssertEqual(body[0], .letDecl(name: "b", type: nil, value: .genericCall(
                name: "id",
                typeArgs: [.int32],
                args: [LilaCallArg(expr: .variable("x")), LilaCallArg(expr: .intLiteral("1"))]
            )))
        } else {
            XCTFail("expected funcDecl")
        }
    }

    func testStep5SyntaxErrors() {
        let invalidSources = [
            "typespec Bad = A || B",
            "typespec Bad = A && B",
            "typespec Bad = object { private fn f() }",
            "typespec Bad = object { fn f() {} }",
            "typespec Bad = object { operator +(a: Self, b: Self) -> Self {} }",
            "typespec Bad = object { var x: Int := 1 }",
            "typespec Bad = object { fn init() }",
            "typespec Bad for Foo = object {}",
            "sealed fn foo() {}",
            "sealed object X {}",
            "sealed struct X { a: Int }",
            "sealed union X = | A | B",
            "sealed newtype X = Int",
            "@sideEffects(Pure) sealed object X {}",
            "fn foo<>() {}",
            "let x: Box<> := 1",
            "extend Int implements Foo {}",
            "extend Int implements Foo",
            "object X { mutating operator +(a: Self, b: Self) -> Self { return a } }",
            "object X { operator +(a: Self) -> Self { return a } }",
            "object X { operator +(a: Self, b: Self) { } }",
            "implements Foo",
            "operator +(a: Int, b: Int) -> Int { return a }",
        ]
        for bad in invalidSources {
            XCTAssertThrowsError(try parseLila(source: bad), "Expected parse error for: \(bad)") { err in
                XCTAssertTrue(err is LilaParseError)
            }
        }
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

    // MARK: Audit & Cleanup Parser Coverage

    func testAuditParserFixesAndCoverage() throws {
        // 1. Parameterized alias constraints are rejected
        XCTAssertThrowsError(try parseLila(source: "alias Bad<T: Number> = Box<T>")) { err in
            XCTAssertTrue(err is LilaParseError)
        }

        // 2. Chained call on a generic function call (`getOp<Int>()(1, 2)`)
        let chained = try parseLila(source: "let r := getOp<Int>()(1, 2)")
        XCTAssertEqual(chained, [
            .letDecl(
                name: "r",
                type: nil,
                value: .callValue(
                    callee: .genericCall(name: "getOp", typeArgs: [.int64], args: []),
                    args: [LilaCallArg(expr: .intLiteral("1")), LilaCallArg(expr: .intLiteral("2"))]
                )
            ),
        ])

        // 3. CRLF after `comptime` and valid comptime generic params
        let crlfComptime = try parseLila(source: "fn f<T, comptime\r\nN: Int, comptime cmp: (T, T) -> Bool>() {}")
        if case .funcDecl(_, _, _, _, let tp, _, _, _, _, _) = crlfComptime.first {
            XCTAssertEqual(tp, [
                LilaTypeParam(name: "T"),
                .comptime(name: "N", type: .int64),
                .comptime(name: "cmp", type: .function(params: [.custom("T"), .custom("T")], returnType: .bool)),
            ])
        } else {
            XCTFail("expected funcDecl")
        }

        // 4. Struct field separator enforcement
        XCTAssertThrowsError(try parseLila(source: "struct S { x: Int32 y: Int32 }"))
        XCTAssertThrowsError(try parseLila(source: "struct S { , x: Int32 }"))
        XCTAssertThrowsError(try parseLila(source: "struct S { x: Int32,, y: Int32 }"))
        XCTAssertEqual(
            try parseLila(source: "struct S { x: Int32, y: Int32, }"),
            [.structDecl(name: "S", fields: [
                LilaStructField(name: "x", type: .int32),
                LilaStructField(name: "y", type: .int32),
            ])]
        )

        // 5. Reserved keywords rejected as call argument labels
        XCTAssertThrowsError(try parseLila(source: "let x := foo(if: 1)"))

        // 6. `public type` rejected in `object`
        XCTAssertThrowsError(try parseLila(source: "object X { public type Elem = Int }"))

        // 7. `\r` and `\0` string escapes
        XCTAssertEqual(
            try parseLila(source: "let s := \"a\\rb\\0c\""),
            [.letDecl(name: "s", type: nil, value: .string("a\rb\0c"))]
        )

        // 8. Union, qualified generic variant, match with comma/newline arms, and function types
        let step6And7 = """
        alias PairFn = (Int, (String) -> Bool) -> Void
        union Opt<T> = | None | Some(val: T)
        let v := Opt<Int>.Some(42)
        match v {
            Opt.Some(x) => { println(x) },
            _ => { println(0) }
        }
        """
        let parsed = try parseLila(source: step6And7)
        XCTAssertEqual(parsed.count, 4)
        XCTAssertEqual(parsed[0], .aliasTypeDecl(
            name: "PairFn",
            targetType: .function(
                params: [.int64, .function(params: [.string], returnType: .bool)],
                returnType: .void
            )
        ))
        XCTAssertEqual(parsed[2], .letDecl(
            name: "v",
            type: nil,
            value: .qualifiedVariant(typeName: "Opt", typeArgs: [.int64], variant: "Some", args: [LilaCallArg(expr: .intLiteral("42"))])
        ))
    }

    func testNegativeLiteralPostfixPrecedenceAndMultilineBlockCommentTerminators() throws {
        // Negative numeric literals bind tighter than postfix calls, while unary `-` on expressions does not.
        XCTAssertEqual(
            try parseLila(source: "let a := -5.abs()\nlet b := -x.abs()"),
            [
                .letDecl(
                    name: "a",
                    type: nil,
                    value: .methodCall(target: .intLiteral("-5"), method: "abs", args: [])
                ),
                .letDecl(
                    name: "b",
                    type: nil,
                    value: .unary(
                        op: .negate,
                        expr: .methodCall(target: .variable("x"), method: "abs", args: [])
                    )
                ),
            ]
        )

        // Multi-line block comments terminate statements consistently with newlines.
        XCTAssertEqual(
            try parseLila(source: "let a := 1 /* line 1\nline 2 */ let b := 2"),
            [
                .letDecl(name: "a", type: nil, value: .intLiteral("1")),
                .letDecl(name: "b", type: nil, value: .intLiteral("2")),
            ]
        )
        XCTAssertThrowsError(try parseLila(source: "if true {} /* multi\nline */ else {}")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
    }

    func testSingleExpressionFunctionsMethodsAndOperators() throws {
        // Standalone single-expression functions desugar identically to `{ return expr }`.
        let singleExpr = """
        fn isPositive(n: Int32) -> Bool = n > 0
        fn square(n: Int32) -> Int32 = n * n
        fn add(a: Int32, b: Int32) -> Int32 = a + b
        fn printHello() -> Void = println("Hello!")
        comptime fn twice(n: Int) -> Int = n * 2
        fn id<T>(x: T) -> T =
            x
        """
        let blockEquiv = """
        fn isPositive(n: Int32) -> Bool {
            return n > 0
        }
        fn square(n: Int32) -> Int32 {
            return n * n
        }
        fn add(a: Int32, b: Int32) -> Int32 {
            return a + b
        }
        fn printHello() -> Void {
            return println("Hello!")
        }
        comptime fn twice(n: Int) -> Int {
            return n * 2
        }
        fn id<T>(x: T) -> T {
            return x
        }
        """
        func stripSingleExprFlag(_ stmts: [LilaStmt]) -> [LilaStmt] {
            stmts.map { s in
                switch s {
                case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, _, let body, let whereDecls):
                    return .funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: name, typeParams: tp, params: params, returnType: ret, isSingleExprBody: false, body: body, whereDecls: whereDecls)
                case .objectDecl(let vis, let ann, let isSync, let isIso, let isLoc, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                    let m2 = methods.map { LilaObjectMethod(annotations: $0.annotations, visibility: $0.visibility, isMutating: $0.isMutating, name: $0.name, params: $0.params, returnType: $0.returnType, isSingleExprBody: false, body: $0.body, whereDecls: $0.whereDecls, docComment: $0.docComment) }
                    let o2 = ops.map { LilaOperatorDecl(annotations: $0.annotations, visibility: $0.visibility, op: $0.op, params: $0.params, returnType: $0.returnType, isSingleExprBody: false, body: $0.body, whereDecls: $0.whereDecls, docComment: $0.docComment) }
                    return .objectDecl(visibility: vis, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLoc, name: name, typeParams: tp, conformances: conf, associatedTypes: assoc, fields: fields, initializer: initDecl, deinitDecl: deinitDecl, methods: m2, operators: o2, whereDecls: whereDecls)
                default:
                    return s
                }
            }
        }
        let parsedSingleExpr = try parseLila(source: singleExpr)
        XCTAssertTrue(parsedSingleExpr.allSatisfy {
            if case .funcDecl(_, _, _, _, _, _, _, let isSingle, _, _) = $0 { return isSingle }
            return false
        })
        XCTAssertEqual(stripSingleExprFlag(parsedSingleExpr), try parseLila(source: blockEquiv))

        // Object methods and operators also support `= expr`.
        let objSingle = """
        object Vec2 {
            public let x: Int32
            public let y: Int32
            public fn sum() -> Int32 = self.x + self.y
            public operator +(lhs: Vec2, rhs: Vec2) -> Vec2 = Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
        }
        """
        let objBlock = """
        object Vec2 {
            public let x: Int32
            public let y: Int32
            public fn sum() -> Int32 { return self.x + self.y }
            public operator +(lhs: Vec2, rhs: Vec2) -> Vec2 { return Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y) }
        }
        """
        XCTAssertEqual(stripSingleExprFlag(try parseLila(source: objSingle)), try parseLila(source: objBlock))

        // Explicit return type is required (even for Void).
        XCTAssertThrowsError(try parseLila(source: "fn square(n: Int32) = n * n")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: #"fn printHello() = println("Hello!")"#)) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: "object A { public fn f() = 1 }")) { err in
            XCTAssertTrue(err is LilaParseError)
        }

        // Missing expression or `==` typo is a syntax error.
        XCTAssertThrowsError(try parseLila(source: "fn f() -> Int32 =")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        XCTAssertThrowsError(try parseLila(source: "fn f() -> Int32 == 1")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
        // `println` is a regular identifier expression, while keywords remain rejected.
        XCTAssertEqual(try parseLila(source: "fn f() -> (Int) -> Void = println"), [
            .funcDecl(
                name: "f",
                typeParams: [],
                params: [],
                returnType: .function(params: [.int64], returnType: .void, effects: .unannotatedDefault),
                isSingleExprBody: true,
                body: [.returnStmt(.variable("println"))]
            ),
        ])
        XCTAssertThrowsError(try parseLila(source: "fn f() -> Void = else")) { err in
            XCTAssertTrue(err is LilaParseError)
        }
    }

    func testForbidSideEffectsParsingAndPlacementRejections() throws {
        // Allowed syntax positions parse cleanly.
        let allowedSource = """
        typespec Spec = object {
            @forbidSideEffects(Globals.Write)
            fn readOnly() -> Int
            @forbidSideEffects(Globals)
            operator ==(a: Self, b: Self) -> Bool
        }
        @forbidSideEffects(Globals)
        object Obj {}
        @forbidSideEffects(Globals)
        local object LocalObj {}
        @forbidSideEffects(Globals)
        isolated object IsoObj {}
        @forbidSideEffects(Globals)
        synchronized object SyncObj {}
        @forbidSideEffects(Globals.Write)
        union U = A | B
        alias Cb = @forbidSideEffects(Globals.Write) (Int) -> Bool
        alias ViewCb = view @forbidSideEffects(Globals.Write) (Int) -> Bool
        alias Inv = single const ptr @forbidSideEffects(Globals) Invocation<Int>
        @forbidSideEffects(Globals)
        fn main() {}
        """
        XCTAssertNoThrow(try parseLila(source: allowedSource))

        // Function type and Invocation<R> lower directly to subtracted SideEffectSet.
        let stmts = try parseLila(source: "alias Cb = @forbidSideEffects(Globals.Write) (Int) -> Bool")
        XCTAssertEqual(stmts, [
            .aliasTypeDecl(
                name: "Cb",
                targetType: .function(
                    params: [.int64],
                    returnType: .bool,
                    effects: .forbidding(.globalsWrite)
                )
            ),
        ])

        // Invalid arguments & mutual exclusion.
        let invalidForms = [
            "@forbidSideEffects() fn main() {}",
            "@forbidSideEffects(none) fn main() {}",
            "@forbidSideEffects(none, Time) fn main() {}",
            "@sideEffects(Pure) @forbidSideEffects(Globals) fn main() {}",
            "@forbidSideEffects(Globals) @sideEffects(Pure) fn main() {}",
            "@sideEffects(Outside) @forbidSideEffects(Globals) fn main() {}",
            "@forbidSideEffects(Globals) @sideEffects(Outside) fn main() {}",
            "@forbidSideEffects(Time) @forbidSideEffects(Random) fn main() {}",
            // Forbidden positions.
            "@forbidSideEffects(Globals) fn helper() {}",
            "@forbidSideEffects(Globals) comptime fn main() -> Int { return 1 }",
            "fn f() -> Void where {\n    @forbidSideEffects(Globals) fn main() {}\n}",
            "object O { @forbidSideEffects(Globals) public fn init() {} }",
            "object O { @forbidSideEffects(Globals) deinit {} }",
            "object O { @forbidSideEffects(Globals) public fn m() {} }",
            "object O { @forbidSideEffects(Globals) public operator ==(a: O, b: O) -> Bool { return true } }",
            "union U = A | B { @forbidSideEffects(Globals) public fn m() {} }",
            "union U = A | B { @forbidSideEffects(Globals) public operator ==(a: U, b: U) -> Bool { return true } }",
            "fn main() { let f := @forbidSideEffects(Globals) fn(x: Int) -> Int = x }",
            "fn main() { let x := 1 } where { @forbidSideEffects(Globals) fn g(n: Int) -> Int = n }",
        ]
        for bad in invalidForms {
            XCTAssertThrowsError(try parseLila(source: bad), "expected parse error for: \(bad)") { err in
                XCTAssertTrue(err is LilaParseError, "expected LilaParseError for '\(bad)', got \(err)")
            }
        }
    }
}
