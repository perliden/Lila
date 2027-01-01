import XCTest
@testable import LilaCompiler

final class LilaStep4Tests: LilaTestCase {

    // MARK: - 1. Numeric Type Boundaries & Aliases

    func testAllNumericTypeBoundariesAndAliases() async throws {
        let source = """
        fn main() -> Int {
            let i16Min: Int16 := -32768
            let i16Max: Int16 := 32767
            let i32Min: Int32 := -2147483648
            let i32Max: Int32 := 2147483647
            let i64Min: Int64 := -9223372036854775808
            let i64Max: Int64 := 9223372036854775807
            let intAlias: Int := 42

            let u16Min: UInt16 := 0
            let u16Max: UInt16 := 65535
            let u32Min: UInt32 := 0
            let u32Max: UInt32 := 4294967295
            let u64Min: UInt64 := 0
            let u64Max: UInt64 := 18446744073709551615

            let f32: Float32 := 1.5
            let f64: Float64 := 3.141592653589793
            let floatAlias: Float := 2.5

            println(i16Min)
            println(i16Max)
            println(i32Min)
            println(i32Max)
            println(i64Min)
            println(i64Max)
            println(intAlias)
            println(u16Min)
            println(u16Max)
            println(u32Min)
            println(u32Max)
            println(u64Min)
            println(u64Max)
            println(f32)
            println(f64)
            println(floatAlias)
            return 0
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, """
        -32768
        32767
        -2147483648
        2147483647
        -9223372036854775808
        9223372036854775807
        42
        0
        65535
        0
        4294967295
        0
        18446744073709551615
        1.5
        3.141592653589793
        2.5

        """)
    }

    func testMainReturningIntExitCode() async throws {
        let source = """
        fn main() -> Int {
            return 7
        }
        """
        let interpreter = LilaRunner()
        try await assertEqualAsync(try await interpreter.run(source: source), 7)

        let overflowExitCode = """
        fn main() -> Int {
            return 9223372036854775807
        }
        """
        await assertThrowsAsync(try await interpreter.run(source: overflowExitCode)) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .conversionOverflow(from: "Int64", to: "Int32"))
        }
    }

    // MARK: - 2. Minimum Signed Integer Literals

    func testMinimumSignedIntegerLiteralsAndNegationOverflow() async throws {
        let validSource = """
        fn main() {
            let a: Int16 := -32768
            let b: Int32 := -2147483648
            let c: Int64 := -9223372036854775808
            let d := -9223372036854775808
            println(a)
            println(b)
            println(c)
            println(d)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: validSource)
        XCTAssertEqual(output, "-32768\n-2147483648\n-9223372036854775808\n-9223372036854775808\n")

        for (typeName, literal) in [("Int16", "-32768"), ("Int32", "-2147483648"), ("Int64", "-9223372036854775808")] {
            let negateVar = """
            fn main() {
                let m: \(typeName) := \(literal)
                let bad: \(typeName) := -m
            }
            """
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: negateVar)) { error in
                XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
            }
        }
    }

    // MARK: - 3. Integer Literal Range Checking (Compile-Time)

    func testIntegerLiteralOutOfRangeProducesCompileError() async throws {
        let cases: [(String, String, String)] = [
            ("Int16", "32768", "Int16"),
            ("Int16", "-32769", "Int16"),
            ("Int32", "2147483648", "Int32"),
            ("Int32", "-2147483649", "Int32"),
            ("Int64", "9223372036854775808", "Int64"),
            ("Int64", "-9223372036854775809", "Int64"),
            ("UInt16", "70000", "UInt16"),
            ("UInt16", "-1", "UInt16"),
            ("UInt32", "4294967296", "UInt32"),
            ("UInt32", "-1", "UInt32"),
            ("UInt64", "18446744073709551616", "UInt64"),
            ("UInt64", "-5", "UInt64"),
        ]
        for (declType, lit, expectedErrType) in cases {
            let source = """
            fn main() {
                let v: \(declType) := \(lit)
            }
            """
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaCompileError, .integerLiteralOutOfRange(literal: lit, type: expectedErrType))
            }
        }

        // Default Int64 overflow without type annotation, even inside dead branch
        let deadBranchOverflow = """
        fn main() {
            if false {
                let x := 9223372036854775808
            }
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: deadBranchOverflow)) { error in
            XCTAssertEqual(error as? LilaCompileError, .integerLiteralOutOfRange(literal: "9223372036854775808", type: "Int64"))
        }
    }

    // MARK: - 4. Contextual Literal Typing & Unsigned Integers

    func testContextualTypingAcrossContexts() async throws {
        let source = """
        struct Pair {
            a: UInt16
            b: Int16
        }
        object Box {
            public let x: UInt32 := 100
            public let f: Float32 := 2.5
        }
        fn takeU64(v: UInt64) -> UInt64 {
            return v + 1
        }
        fn main() {
            let a := 100
            let b: Int32 := 200
            let c: UInt32 := 300
            let d: UInt64 := 400
            let e: Int16 := 500
            let pi := 3.141592653589793
            let f32: Float32 := 1.25

            let p := Pair(a: 60000, b: -30000)
            let bx := Box()
            let r := takeU64(18446744073709551614)

            var sum16: UInt16 := 0
            for i in UInt16(1)..4 {
                sum16 := sum16 + i
            }

            println(a)
            println(b)
            println(c)
            println(d)
            println(e)
            println(pi)
            println(f32)
            println(p.a)
            println(p.b)
            println(bx.x)
            println(bx.f)
            println(r)
            println(sum16)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "100\n200\n300\n400\n500\n3.141592653589793\n1.25\n60000\n-30000\n100\n2.5\n18446744073709551615\n10\n")
    }

    func testUnaryMinusRejectedOnUnsignedType() async throws {
        let source = """
        fn main() {
            let u: UInt32 := 10
            let bad := -u
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "signed numeric type", actual: "UInt32"))
        }
    }

    // MARK: - 5. Explicit Numeric Conversions & No Implicit Conversions

    func testExplicitNumericConversions() async throws {
        let source = """
        fn main() {
            let a: Int32 := 100
            let b: Int64 := Int64(a)
            let c: Float32 := Float32(3.14)
            let d: Float64 := Float64(c)
            let e: Float := Float(b)
            let u: UInt16 := UInt16(a)
            let back: Int16 := Int16(u)
            let truncInt: Int32 := Int32(3.99)
            let negTruncInt: Int32 := Int32(-3.99)
            let fromU64: Float := Float(UInt64(42))

            println(b)
            println(d > 3.13 and d < 3.15)
            println(e)
            println(back)
            println(truncInt)
            println(negTruncInt)
            println(fromU64)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "100\ntrue\n100.0\n100\n3\n-3\n42.0\n")
    }

    func testImplicitConversionsAreRejected() async throws {
        let cases: [(String, String, String)] = [
            ("let a: Int32 := 10\nlet b: Int64 := a", "Int64", "Int32"),
            ("let a: Int16 := 10\nlet b: Int32 := a", "Int32", "Int16"),
            ("let a: UInt16 := 10\nlet b: UInt32 := a", "UInt32", "UInt16"),
            ("let a: Float32 := 1.5\nlet b: Float64 := a", "Float64", "Float32"),
            ("let a: Int := 10\nlet b: Float := a", "Float64", "Int64"),
            ("let a: Float := 1.0\nlet b: Int := a", "Int64", "Float64"),
            ("let a: Float := 10", "Float64", "Int64"),
            ("let a: Int := 10.0", "Int64", "Float64"),
        ]
        for (body, expected, actual) in cases {
            let source = "fn main() {\n\(body)\n}"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: expected, actual: actual))
            }
        }
    }

    // MARK: - 6. Runtime Conversion Overflow

    func testConversionOverflowErrors() async throws {
        let cases: [(String, String, String)] = [
            ("let x := Int32(3000000000)", "Int64", "Int32"),
            ("let x := Int16(40000)", "Int64", "Int16"),
            ("let x := UInt16(-1)", "Int64", "UInt16"),
            ("let u: UInt64 := 18446744073709551615\nlet s := Int64(u)", "UInt64", "Int64"),
            ("let x := Int32(3000000000.0)", "Float64", "Int32"),
            ("let x := Int64(9223372036854775808.0)", "Float64", "Int64"),
            ("let x := UInt64(18446744073709551616.0)", "Float64", "UInt64"),
            ("let x := UInt16(-0.5)", "Float64", "UInt16"),
            ("let x := Float32(1.0e100)", "Float64", "Float32"),
        ]
        for (body, fromType, toType) in cases {
            let source = "fn main() {\n\(body)\n}"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaRuntimeError, .conversionOverflow(from: fromType, to: toType))
            }
        }
    }

    // MARK: - 7. IEEE 754 Float64 -> Float32 Rounding (Ties-to-Even)

    func testFloat64ToFloat32TiesToEvenRounding() async throws {
        // 16777216 = 2^24 (even significand)
        // 16777217.0 is halfway between 16777216 and 16777218 -> rounds to even (16777216.0)
        // 16777219.0 is halfway between 16777218 and 16777220 -> rounds to even (16777220.0)
        let source = """
        fn main() {
            let r1 := Float32(16777217.0)
            let r2 := Float32(16777219.0)
            let smallPi: Float32 := Float32(3.141592653589793)
            println(Int32(r1))
            println(Int32(r2))
            println(smallPi)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        let expectedPi = String(Float(3.141592653589793))
        XCTAssertEqual(output, "16777216\n16777220\n\(expectedPi)\n")
    }

    // MARK: - 8. Mixed-Type Arithmetic Compile-Time Errors

    func testMixedTypeArithmeticCompileErrors() async throws {
        let cases: [(String, String, String, String)] = [
            ("let a: Int32 := 10\nlet b: Int64 := 20\nlet c := a + b", "+", "Int32", "Int64"),
            ("let a: Int16 := 10\nlet b: UInt16 := 20\nlet c := a - b", "-", "Int16", "UInt16"),
            ("let a: Int := 10\nlet b: Float := 2.5\nlet c := a * b", "*", "Int64", "Float64"),
            ("let a: Float32 := 1.0\nlet b: Float64 := 2.0\nlet c := a / b", "/", "Float32", "Float64"),
            ("if false { let x := 1 + 2.5 }", "+", "Int64", "Float64"),
        ]
        for (body, op, lhs, rhs) in cases {
            let source = "fn main() {\n\(body)\n}"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaCompileError, .mixedTypeArithmetic(op: op, lhs: lhs, rhs: rhs))
            }
        }

        // Mixed-type relative comparisons also fail at compile time
        let mixedComparison = """
        fn main() {
            let a: Int32 := 1
            let b: Int64 := 2
            let c := a < b
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mixedComparison)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "Int32", actual: "Int64"))
        }
    }

    // MARK: - 9. Checked Integer Overflow Across All Integer Types

    func testIntegerOverflowAcrossAllTypes() async throws {
        let cases = [
            "let a: Int16 := 32767\nlet b := a + 1",
            "let a: Int16 := -32768\nlet b := a - 1",
            "let a: Int16 := 20000\nlet b := a * 2",
            "let a: Int16 := -32768\nlet b := a div -1",
            "let a: Int32 := 2147483647\nlet b := a + 1",
            "let a: Int64 := 9223372036854775807\nlet b := a + 1",
            "let a: Int64 := -9223372036854775808\nlet b := a div -1",
            "let a: UInt16 := 65535\nlet b := a + 1",
            "let a: UInt16 := 3\nlet b := a - 5",
            "let a: UInt32 := 4294967295\nlet b := a + 1",
            "let a: UInt32 := 0\nlet b := a - 1",
            "let a: UInt64 := 18446744073709551615\nlet b := a + 1",
            "let a: UInt64 := 0\nlet b := a - 1",
        ]
        for body in cases {
            let source = "fn main() {\n\(body)\n}"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaRuntimeError, .integerOverflow)
            }
        }
    }

    // MARK: - 10. Division by Zero & Truncation Toward Zero

    func testDivisionByZeroForIntegersAndFloats() async throws {
        let cases = [
            "let x: Int16 := 10 div 0",
            "let x: UInt32 := 10 div 0",
            "let x := 10 div 0",
            "let x := 1.0 / 0.0",
            "let x := 0.0 / 0.0",
            "let x := 1.0 / -0.0",
            "let x: Float32 := 1.0 / 0.0",
        ]
        for body in cases {
            let source = "fn main() {\n\(body)\n}"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { error in
                XCTAssertEqual(error as? LilaRuntimeError, .divisionByZero)
            }
        }
    }

    func testIntegerDivisionTruncatesTowardZero() async throws {
        let source = """
        fn main() {
            println(7 div 2)
            println(-7 div 2)
            let neg: Int := -2
            println(7 div neg)
            println(-7 div neg)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "3\n-3\n-3\n3\n")
    }

    // MARK: - 11. Newtype Specification Tests

    func testNewtypesPrimitivesStructsObjectsAndNested() async throws {
        let source = """
        newtype CustomerID = Int
        newtype SpecialCustomerID = CustomerID
        newtype EmailAddress = String
        newtype Flag = Bool
        newtype Celsius = Float

        struct Point { x: Int, y: Int }
        newtype Position = Point

        object Person {
            public let name: String
            public fn greet() -> String {
                return "Hi " ++ self.name
            }
        }
        newtype RegisteredPerson = Person

        fn toFahrenheit(temperature: Celsius) -> Float {
            return Float(temperature) * 1.8 + 32.0
        }

        fn main() {
            let cid := CustomerID(42)
            let rawCid: Int := Int(cid)

            let scid := SpecialCustomerID(99)
            let midCid: CustomerID := CustomerID(scid)
            let scidFromMid := SpecialCustomerID(midCid)
            let rawScid: Int := Int(scidFromMid)

            let email := EmailAddress("a@b.com")
            let rawEmail: String := String(email)

            let flag := Flag(true)
            let rawFlag: Bool := Bool(flag)

            let temp := Celsius(20.0)
            let fahr := toFahrenheit(temp)

            let pos := Position(Point(x: 3, y: 4))
            let rawPos: Point := Point(pos)

            let reg := RegisteredPerson(Person(name: "Bob"))
            let rawPerson: Person := Person(reg)

            println(rawCid)
            println(rawScid)
            println(rawEmail)
            println(rawFlag)
            println(fahr)
            println(rawPos.x + rawPos.y)
            println(rawPerson.greet())
            println(cid)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "42\n99\na@b.com\ntrue\n68.0\n7\nHi Bob\n42\n")
    }

    func testNewtypeNominalIdentityAndErrorCases() async throws {
        // Distinct types are not interchangeable
        let distinctAssignment = """
        newtype CustomerID = Int
        newtype OrderID = Int
        fn main() {
            let customer: CustomerID := CustomerID(123)
            let order: OrderID := customer
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: distinctAssignment)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "OrderID", actual: "CustomerID"))
        }

        // Implicit conversion from Int to CustomerID is allowed in easy, rejected in laborious
        let implicitWrap = """
        newtype CustomerID = Int
        fn process(customer: CustomerID) {}
        fn main() {
            process(123)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: implicitWrap, strictness: .laborious)) { error in
            XCTAssertEqual(error as? LilaCompileError, .strictnessImplicitNewtypeConversion(from: "Int64", to: "CustomerID"))
        }

        // Cross-newtype conversion rejected
        let crossNewtypeConv = """
        newtype CustomerID = Int
        newtype OrderID = Int
        fn main() {
            let order := OrderID(10)
            let bad := CustomerID(order)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: crossNewtypeConv)) { error in
            XCTAssertEqual(error as? LilaCompileError, .invalidConversion(from: "OrderID", to: "CustomerID"))
        }

        // No automatic operator, member, or method forwarding
        let noOperatorForward = """
        newtype Celsius = Float
        fn main() {
            let a := Celsius(10.0)
            let b := Celsius(20.0)
            let c := a + b
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: noOperatorForward)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "numeric", actual: "Celsius"))
        }

        let noMemberForward = """
        struct Point { x: Int, y: Int }
        newtype Position = Point
        fn main() {
            let pos := Position(Point(1, 2))
            println(pos.x)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: noMemberForward)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "struct or object", actual: "Position"))
        }

        let noMethodForward = """
        object Person {
            public let name: String
            public fn greet() -> String { return self.name }
        }
        newtype RegisteredPerson = Person
        fn main() {
            let rp := RegisteredPerson(Person("Alice"))
            println(rp.greet())
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: noMethodForward)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "object", actual: "RegisteredPerson"))
        }

        // Same-newtype equality works, cross-newtype equality fails
        let crossEquality = """
        newtype CustomerID = Int
        newtype OrderID = Int
        fn main() {
            let a := CustomerID(1)
            let b := OrderID(1)
            println(a == b)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: crossEquality)) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "CustomerID", actual: "OrderID"))
        }
    }

    func testNewtypeCircularAndUnresolvedDefinitions() async throws {
        let selfCycle = """
        newtype A = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: selfCycle)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularNewtype("A"))
        }

        let twoCycle = """
        newtype A = B
        newtype B = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: twoCycle)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularNewtype("A"))
        }

        let threeCycle = """
        newtype A = B
        newtype B = C
        newtype C = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: threeCycle)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularNewtype("A"))
        }

        let unresolved = """
        newtype A = DoesNotExist
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unresolved)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("DoesNotExist"))
        }

        let functionTarget = """
        fn helper() {}
        newtype A = helper
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: functionTarget)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("helper"))
        }
    }

    // MARK: - 12. Alias Specification Tests

    func testTypeAndFunctionAliases() async throws {
        let source = """
        alias CustomerID = Int
        alias CID = CustomerID
        alias Text = String
        alias ShortInt = Int16

        struct Point { x: Int, y: Int }
        alias Coord = Point

        @effects(Contained)
        object Counter {
            private var value: Int := 0
            public fn init(start: Int) { self.value := start }
            public fn current() -> Int { return self.value }
        }
        alias Tally = Counter

        newtype OrderID = Int
        alias OrderIdentifier = OrderID

        @effects(Pure)
        fn calculateSomething(value: Int) -> Int {
            return value * 2
        }
        alias calculate = calculateSomething
        alias dbl = calculate

        @effects(IO.Console, Blocking)
        fn start() -> Int {
            let id: CustomerID := 42
            let value: Int := id
            let anotherID: CID := value
            let msg: Text := "ok"
            let small: ShortInt := 300
            let c: Coord := Point(x: 1, y: 2)
            let p: Point := Coord(3, 4)
            let t: Tally := Tally(10)
            let oid: OrderIdentifier := OrderID(456)
            let oid2: OrderID := OrderIdentifier(789)

            println(anotherID)
            println(msg)
            println(small)
            println(c.x + p.y)
            println(t.current())
            println(Int(oid) + Int(oid2))
            println(calculate(21))
            println(dbl(10))
            return 0
        }

        fn main() -> Int {
            return start()
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "42\nok\n300\n5\n10\n1245\n42\n20\n")
    }

    func testFunctionAliasPreservesLexicalBindingUnderShadowing() async throws {
        let source = """
        fn greet() -> String {
            return "outer"
        }
        alias outerGreet = greet

        fn main() {
            fn greet() -> String {
                return "inner"
            }
            alias innerGreet = greet
            println(outerGreet())
            println(greet())
            println(innerGreet())
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "outer\ninner\ninner\n")
    }

    func testAliasesAreErasedWithZeroRuntimeStatements() async throws {
        let source = """
        alias MyInt = Int
        newtype SpecialInt = MyInt
        fn addOne(x: MyInt) -> MyInt {
            return x + 1
        }
        alias inc = addOne
        fn main() {
            let s := SpecialInt(10)
            println(inc(MyInt(s)))
        }
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgram(parsed)
        XCTAssertFalse(checked.statements.contains {
            if case .aliasDecl = $0 { return true }
            if case .newtypeDecl = $0 { return true }
            return false
        })
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: source), "11\n")
    }

    func testAliasErrorCases() async throws {
        let unresolved = """
        alias A = MissingSymbol
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: unresolved)) { error in
            XCTAssertEqual(error as? LilaCompileError, .unresolvedAliasTarget(alias: "A", target: "MissingSymbol"))
        }

        let selfCircular = """
        alias A = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: selfCircular)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularAlias("A"))
        }

        let twoCircular = """
        alias A = B
        alias B = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: twoCircular)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularAlias("A"))
        }

        let mixedCycle = """
        newtype A = B
        alias B = A
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: mixedCycle)) { error in
            XCTAssertEqual(error as? LilaCompileError, .circularNewtype("A"))
        }

        let aliasVariable = """
        let x := 42
        alias Bad = x
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: aliasVariable)) { error in
            XCTAssertEqual(
                error as? LilaCompileError,
                .invalidAliasTarget(alias: "Bad", target: "x", reason: "variables and constants cannot be aliased")
            )
        }

        let redefineBuiltin = """
        alias Int = Int32
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: redefineBuiltin)) { error in
            XCTAssertEqual(error as? LilaCompileError, .cannotRedefineBuiltInType("Int"))
        }

        let funcAliasAsType = """
        fn foo() -> Int { return 1 }
        alias F = foo
        fn main() {
            let x: F := 1
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: funcAliasAsType)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedType("F"))
        }

        // `alias CustomerID = Int` resolves to `OrderID`'s underlying type, so implicit conversion fails under laborious
        let aliasVsNewtypeError = """
        alias CustomerID = Int
        newtype OrderID = Int
        fn main() {
            let c: CustomerID := 123
            let o: OrderID := c
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: aliasVsNewtypeError, strictness: .laborious)) { error in
            XCTAssertEqual(error as? LilaCompileError, .strictnessImplicitNewtypeConversion(from: "Int64", to: "OrderID"))
        }
    }

    // MARK: - 13. REPL Persistence for Numeric Types, Newtype & Alias

    func testInteractiveModeSupportsNewtypeAndAlias() async throws {
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "newtype UserID = Int", session: env)
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "alias UID = UserID", session: env)
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "let u: UID := UserID(77)", session: env)

        // Implicit newtype conversion in REPL fails under laborious and leaves environment intact
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(source: "let bad: UserID := 77", session: env, strictness: .laborious)
        ) { error in
            XCTAssertEqual(error as? LilaCompileError, .strictnessImplicitNewtypeConversion(from: "Int64", to: "UserID"))
        }

        // Unrelated newtype mismatch in REPL still fails even at default easy strictness
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "newtype OtherID = Int", session: env)
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(source: "let bad2: OtherID := u", session: env)
        ) { error in
            XCTAssertEqual(error as? LilaCompileError, .typeMismatch(expected: "OtherID", actual: "UserID"))
        }

        let (out, val) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "Int(u)", session: env)
        XCTAssertEqual(out, "77\n")
        XCTAssertEqual(val, .int64(77))
    }

    // MARK: - 14. Regression Tests for Type Checker Review Findings

    func testGlobalsDeclaredAfterFunctionsAreVisibleEverywhere() async throws {
        let source = """
        fn getValue() -> Int {
            return globalValue
        }

        @effects(Globals)
        object Reader {
            @effects(Globals)
            public fn readBoth() -> Int {
                return globalValue + inferredGlobal
            }
        }

        let initialPoint: Point := makePoint()

        struct Point { x: Int, y: Int }

        fn makePoint() -> Point {
            return Point(x: 3, y: 4)
        }

        let globalValue: Int := 42
        var inferredGlobal := 8

        fn main() {
            let r := Reader()
            println(getValue())
            println(r.readBoth())
            println(initialPoint.x + initialPoint.y)
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "42\n50\n7\n")

        // Earlier global initializer referencing a later global must still fail statically.
        let forwardGlobalInit = """
        let a := b + 1
        let b := 10
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: forwardGlobalInit)) { error in
            XCTAssertEqual(error as? LilaCompileError, .undefinedVariable("b"))
        }
    }

    func testInteractiveModeFunctionAliasAcrossLines() async throws {
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "fn calculate() -> Int { return 42 }",
            session: env
        )
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "alias compute = calculate",
            session: env
        )
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "alias compute2 = compute",
            session: env
        )
        let (out1, val1) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "compute()", session: env)
        XCTAssertEqual(out1, "42\n")
        XCTAssertEqual(val1, .int64(42))

        let (out2, val2) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "compute2()", session: env)
        XCTAssertEqual(out2, "42\n")
        XCTAssertEqual(val2, .int64(42))
    }

    func testSharedNamespaceDuplicateDeclarationsAcrossCategories() async throws {
        let varBeforeFunc = """
        let calculate := 10
        fn calculate() {}
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: varBeforeFunc)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateDeclaration("calculate"))
        }

        let funcBeforeVar = """
        fn calculate() {}
        let calculate := 10
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: funcBeforeVar)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateDeclaration("calculate"))
        }

        let varBeforeType = """
        var Item := 1
        struct Item { x: Int }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: varBeforeType)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateDeclaration("Item"))
        }

        // Cross-line REPL duplicate between variable and function
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "let calc := 10", session: env)
        await assertThrowsAsync(
            try await LilaRunner.runInteractiveAndCaptureOutput(source: "fn calc() {}", session: env)
        ) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateDeclaration("calc"))
        }
    }

    func testDuplicateConstructorLabelsAndAstMembersRejected() async throws {
        let dupStructLabel = """
        struct Point { x: Int, y: Int }
        fn main() {
            let p := Point(x: 1, x: 2, y: 3)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: dupStructLabel)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateArgumentLabel(type: "Point", label: "x"))
        }

        let dupObjectLabel = """
        object Person {
            public var age: Int := 0
        }
        fn main() {
            let p := Person(age: 1, age: 2)
        }
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: dupObjectLabel)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateArgumentLabel(type: "Person", label: "age"))
        }

        // Overriding a default field value once with a single labeled argument must remain valid.
        let singleOverride = """
        object Person {
            public var age: Int := 0
        }
        fn main() {
            let p := Person(age: 40)
            println(p.age)
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: singleOverride), "40\n")

        // Defensive AST-level checks in LilaTypeChecker for duplicate fields, methods, and parameters.
        let dupStructFieldAST: [LilaStmt] = [
            .structDecl(name: "Point", fields: [
                LilaStructField(name: "x", type: .int64),
                LilaStructField(name: "x", type: .float64),
            ]),
            .funcDecl(name: "main", params: [], returnType: .void, body: []),
        ]
        XCTAssertThrowsError(try LilaTypeChecker.checkProgram(dupStructFieldAST)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateMember(type: "Point", member: "x"))
        }

        let dupObjectMethodAST: [LilaStmt] = [
            .objectDecl(
                name: "Box",
                fields: [],
                initializer: nil,
                methods: [
                    LilaObjectMethod(visibility: .public, receiverKind: .readOnly, name: "run", params: [], returnType: .void, body: []),
                    LilaObjectMethod(visibility: .public, receiverKind: .readOnly, name: "run", params: [], returnType: .void, body: []),
                ]
            ),
            .funcDecl(name: "main", params: [], returnType: .void, body: []),
        ]
        XCTAssertThrowsError(try LilaTypeChecker.checkProgram(dupObjectMethodAST)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateMember(type: "Box", member: "run"))
        }

        let dupFuncParamAST: [LilaStmt] = [
            .funcDecl(
                name: "f",
                params: [LilaParam(name: "a", type: .int64), LilaParam(name: "a", type: .int64)],
                returnType: .void,
                body: []
            ),
            .funcDecl(name: "main", params: [], returnType: .void, body: []),
        ]
        XCTAssertThrowsError(try LilaTypeChecker.checkProgram(dupFuncParamAST)) { error in
            XCTAssertEqual(error as? LilaCompileError, .duplicateParameter("a"))
        }
    }

    // MARK: - Audit: REPL Runtime Rollback, Aliases & Void/Negation Checks

    func testREPLRuntimeErrorRollbackAndParameterizedAliases() async throws {
        let env = LilaREPLSession()
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "var x: Int := 1", session: env)

        // Runtime error mid-line rolls back variable bindings and mutations
        await assertThrowsAsync(try await LilaRunner.runInteractiveAndCaptureOutput(
            source: "x := 2; let temp := 10; let crash := 1 div 0",
            session: env
        )) { err in
            XCTAssertEqual(err as? LilaRuntimeError, .divisionByZero)
        }

        let (xOut, xVal) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "x", session: env)
        XCTAssertEqual(xOut, "1\n")
        XCTAssertEqual(xVal, .int64(1))

        // `temp` from the failed line was rolled back in both runtime and type env
        _ = try await LilaRunner.runInteractiveAndCaptureOutput(source: "let temp := 99", session: env)
        let (tempOut, _) = try await LilaRunner.runInteractiveAndCaptureOutput(source: "temp", session: env)
        XCTAssertEqual(tempOut, "99\n")

        // Parameterized type alias and typespec alias
        let aliasSource = """
        typespec Whole = Integer
        alias Num = Whole
        struct Pair<A, B> { first: A, second: B }
        alias SamePair<T> = Pair<T, T>

        fn sumSame<T: Num>(p: SamePair<T>) -> T {
            return p.first + p.second
        }

        fn main() {
            let p := SamePair<Int32>(first: 10, second: 25)
            println(sumSame(p))
        }
        """
        try await assertEqualAsync(try await LilaRunner.runAndCaptureOutput(source: aliasSource), "35\n")

        // Unary `-` on `T: Number` is rejected (includes unsigned types)
        let negNumber = """
        fn neg<T: Number>(x: T) -> T { return -x }
        fn main() {}
        """
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: negNumber)) { err in
            XCTAssertEqual(err as? LilaCompileError, .typeMismatch(expected: "signed numeric type", actual: "T"))
        }

        // `Void` rejected in variables, parameters, struct fields, and generic arguments
        let voidSources = [
            "fn main() { let x: Void := 1 }",
            "fn f(x: Void) {} ; fn main() {}",
            "struct Bad { x: Void } ; fn main() {}",
            "struct Box<T> { x: T } ; fn main() { let b: Box<Void> := 1 }",
        ]
        let voidExpected: [LilaCompileError] = [
            .voidVariable("x"),
            .voidVariable("x"),
            .voidVariable("x"),
            .typeMismatch(expected: "non-Void type", actual: "Void"),
        ]
        for (bad, expected) in zip(voidSources, voidExpected) {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: bad)) { err in
                XCTAssertEqual(err as? LilaCompileError, expected)
            }
        }
    }
}
