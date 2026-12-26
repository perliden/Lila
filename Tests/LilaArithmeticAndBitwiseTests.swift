import XCTest
@testable import LilaCompiler

final class LilaArithmeticAndBitwiseTests: LilaTestCase {
    private func assertOutput(
        _ source: String,
        expectedOutput: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let vmOut = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(vmOut, expectedOutput, file: file, line: line)
    }

    private func assertRuntimeError(
        _ source: String,
        expected: LilaRuntimeError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(
            try await LilaRunner.runAndCaptureOutput(source: source),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? LilaRuntimeError,
                expected,
                "Unexpected runtime error: \(error)",
                file: file,
                line: line
            )
        }
    }

    // MARK: - 1. Integer div and mod

    func testIntegerDivAndModPositiveAndNegativeAllWidths() async throws {
        let source = """
        comptime fn ctDivMod() -> String {
            let a := -7 div 3
            let b := -7 mod 3
            if a != -2 or b != -1 {
                return "bad"
            }
            return "ok"
        }

        fn main() {
            println(7 div 2)
            println(7 mod 2)
            println(-7 div 3)
            println(-7 mod 3)
            let negThree: Int := -3
            println(7 div negThree)
            println(7 mod negThree)
            println(-7 div negThree)
            println(-7 mod negThree)

            let s8a: Int8 := -19
            let s8b: Int8 := 5
            println(s8a div s8b)
            println(s8a mod s8b)

            let u8a: UInt8 := 250
            let u8b: UInt8 := 7
            println(u8a div u8b)
            println(u8a mod u8b)

            let s16: Int16 := -1000
            println(s16 div Int16(33))
            println(s16 mod Int16(33))

            let u16: UInt16 := 65000
            println(u16 div UInt16(1000))
            println(u16 mod UInt16(1000))

            let s32: Int32 := 100
            println(s32 div Int32(-9))
            println(s32 mod Int32(-9))

            let u32: UInt32 := 100000
            println(u32 div UInt32(300))
            println(u32 mod UInt32(300))

            let u64: UInt64 := 18446744073709551615
            println(u64 div UInt64(10))
            println(u64 mod UInt64(10))

            println(comptime ctDivMod())
        }
        """
        let expected = """
        3
        1
        -2
        -1
        -2
        1
        2
        -1
        -3
        -4
        35
        5
        -30
        -10
        65
        0
        -11
        1
        333
        100
        1844674407370955161
        5
        ok

        """
        try await assertOutput(source, expectedOutput: expected)
    }

    func testIntegerDivAndModErrorsAndOverflow() async throws {
        let divByZeroCases = [
            "let x: Int8 := 10 div 0",
            "let x: Int8 := 10 mod 0",
            "let x: UInt8 := 10 div 0",
            "let x: UInt8 := 10 mod 0",
            "let x: Int32 := 10 mod 0",
            "let x: UInt64 := 10 div 0",
        ]
        for body in divByZeroCases {
            await assertRuntimeError("fn main() {\n\(body)\n}", expected: .divisionByZero)
        }

        let overflowCases = [
            "let a: Int8 := -128\nlet b := a div -1",
            "let a: Int8 := -128\nlet b := a mod -1",
            "let a: Int16 := -32768\nlet b := a div -1",
            "let a: Int16 := -32768\nlet b := a mod -1",
            "let a: Int32 := -2147483648\nlet b := a div -1",
            "let a: Int32 := -2147483648\nlet b := a mod -1",
            "let a: Int64 := -9223372036854775808\nlet b := a div -1",
            "let a: Int64 := -9223372036854775808\nlet b := a mod -1",
        ]
        for body in overflowCases {
            await assertRuntimeError("fn main() {\n\(body)\n}", expected: .integerOverflow)
        }

        // Comptime div/mod by zero and overflow
        for ctExpr in ["10 mod 0", "10 div 0", "Int8(-128) div Int8(-1)", "Int8(-128) mod Int8(-1)"] {
            let source = "fn main() { let x := comptime (\(ctExpr)) }"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .comptimeError = typedErr.kind else {
                    XCTFail("Expected comptimeError for \(ctExpr), got \(err)")
                    return
                }
            }
        }
    }

    // MARK: - 2. Floating-Point '/' and Helpful Diagnostics

    func testFloatingPointDivisionAndHelpfulDiagnostics() async throws {
        let validFloatSource = """
        fn main() {
            let a: Float32 := Float32(7.0) / Float32(2.0)
            let b: Float64 := 7.0 / 2.0
            println(a)
            println(b)
        }
        """
        try await assertOutput(validFloatSource, expectedOutput: "3.5\n3.5\n")

        await assertRuntimeError("fn main() { let x: Float32 := Float32(1.0) / Float32(0.0) }", expected: .divisionByZero)
        await assertRuntimeError("fn main() { let x := 1.0 / -0.0 }", expected: .divisionByZero)

        // Two integer operands with '/'
        let bothIntsCases = [
            "fn main() { let x := 7 / 2 }",
            "fn main() { let f: Float := 7 / 2 }",
            "fn main() { let a: Int8 := 8\nlet b: Int8 := 2\nlet c := a / b }",
            "fn main() { let a: UInt16 := 8\nlet b: UInt16 := 2\nlet c := a / b }",
        ]
        for src in bothIntsCases {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: src)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .invalidOperatorOperands(let msg) = typedErr.kind else {
                    XCTFail("Expected invalidOperatorOperands, got \(err)")
                    return
                }
                XCTAssertTrue(msg.contains("The '/' operator requires floating-point operands."))
                XCTAssertTrue(msg.contains("Both operands are integers"))
                XCTAssertTrue(msg.contains("For integer division, use 'div'."))
                XCTAssertTrue(msg.contains("For integer remainder, use 'mod'."))
            }
        }

        // One integer operand and one floating-point operand with '/'
        let mixedIntFloatCases = [
            ("fn main() { let x := 7 / 2.0 }", "Int64", "Float64", "Float64(...)"),
            ("fn main() { let x := 7.0 / 2 }", "Float64", "Int64", "Float64(...)"),
            ("fn main() { let a: Int32 := 7\nlet b: Float32 := 2.0\nlet x := a / b }", "Int32", "Float32", "Float32(...)"),
        ]
        for (src, leftDesc, rightDesc, convHint) in mixedIntFloatCases {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: src)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .invalidOperatorOperands(let msg) = typedErr.kind else {
                    XCTFail("Expected invalidOperatorOperands, got \(err)")
                    return
                }
                XCTAssertTrue(msg.contains("The '/' operator requires floating-point operands."))
                XCTAssertTrue(msg.contains(leftDesc))
                XCTAssertTrue(msg.contains(rightDesc))
                XCTAssertTrue(msg.contains(convHint))
                XCTAssertTrue(msg.contains("div"))
            }
        }

        // 'div' and 'mod' rejected on floats with helpful message
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { let x := 7.0 div 2.0 }")) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .invalidOperatorOperands(let msg) = typedErr.kind else {
                XCTFail("Expected invalidOperatorOperands, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("div"))
            XCTAssertTrue(msg.contains("integer operands"))
            XCTAssertTrue(msg.contains("'/'"))
        }

        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { let x := 7.0 mod 2 }")) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .invalidOperatorOperands(let msg) = typedErr.kind else {
                XCTFail("Expected invalidOperatorOperands, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("mod"))
            XCTAssertTrue(msg.contains("integer operands"))
        }

        // Generic T: Number rejects '/' (requires FloatingPoint)
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
        fn f<T: Number>(a: T, b: T) -> T { return a / b }
        fn main() { println(f(1.0, 2.0)) }
        """)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .invalidOperatorOperands(let msg) = typedErr.kind else {
                XCTFail("Expected invalidOperatorOperands, got \(err)")
                return
            }
            XCTAssertTrue(msg.contains("FloatingPoint"))
        }

        // Mixed integer widths with div / mod
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let a: Int8 := 10
            let b: Int16 := 2
            let c := a div b
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .mixedTypeArithmetic(op: "div", lhs: "Int8", rhs: "Int16"))
        }
    }

    // MARK: - 3. Int8 and UInt8

    func testInt8AndUInt8ArithmeticComparisonsConversionsAndCollections() async throws {
        let source = """
        open std.collections

        fn sumSigned<T: SignedInt>(a: T, b: T) -> T = a + b
        fn sumUnsigned<T: UnsignedInt>(a: T, b: T) -> T = a + b
        fn negSigned<T: SignedInt>(a: T) -> T = -a

        comptime fn ct8Bit() -> Int8 {
            let a: Int8 := 100
            let b: Int8 := 27
            return a + b
        }

        fn main() {
            let minS8: Int8 := -128
            let maxS8: Int8 := 127
            let minU8: UInt8 := 0
            let maxU8: UInt8 := 255
            println(minS8)
            println(maxS8)
            println(minU8)
            println(maxU8)

            println(sumSigned(Int8(-10), Int8(25)))
            println(sumUnsigned(UInt8(200), UInt8(55)))
            println(negSigned(Int8(-42)))
            println(comptime ct8Bit())

            // For loops including max boundary
            var sumS8: Int8 := 0
            for i in Int8(-2)..Int8(2) {
                sumS8 := sumS8 + i
            }
            println(sumS8)

            var lastU8: UInt8 := 0
            for u in UInt8(253)..UInt8(255) {
                lastU8 := u
            }
            println(lastU8)

            // Explicit conversions
            let w: Int32 := Int32(minS8)
            let back: Int8 := Int8(w)
            let asFloat: Float64 := Float64(maxU8)
            let fromFloat: UInt8 := UInt8(199.9)
            println(back)
            println(asFloat)
            println(fromFloat)

            // Hashable / Equatable / Comparable in Map and Set
            var m := Map<Int8, String>()
            let prev1 := m.set(Int8(-5), "neg5")
            let prev2 := m.set(Int8(127), "max")
            println(prev1 == None and prev2 == None)
            println(m.get(Int8(-5)) == Some("neg5"))
            println(m.get(Int8(127)) == Some("max"))

            var s := Set<UInt8>()
            let ins1 := s.insert(UInt8(0))
            let ins2 := s.insert(UInt8(255))
            println(ins1 and ins2)
            println(s.contains(UInt8(255)))
            println(Int8(10).compare(Int8(20)))
        }
        """
        let expected = """
        -128
        127
        0
        255
        15
        255
        42
        127
        0
        255
        -128
        255.0
        199
        true
        true
        true
        true
        true
        -1

        """
        try await assertOutput(source, expectedOutput: expected)

        // Out-of-range literals
        for (decl, lit, typeName) in [
            ("let x: Int8 := -129", "-129", "Int8"),
            ("let x: Int8 := 128", "128", "Int8"),
            ("let x: UInt8 := -1", "-1", "UInt8"),
            ("let x: UInt8 := 256", "256", "UInt8"),
        ] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { \(decl) }")) { err in
                XCTAssertEqual(err as? LilaCompileError, .integerLiteralOutOfRange(literal: lit, type: typeName))
            }
        }

        // Checked overflow and underflow on Int8 and UInt8
        let overflow8Cases = [
            "let a: Int8 := 127\nlet b := a + 1",
            "let a: Int8 := -128\nlet b := a - 1",
            "let a: Int8 := -128\nlet b := -a",
            "let a: Int8 := 16\nlet b := a * 8",
            "let a: UInt8 := 255\nlet b := a + 1",
            "let a: UInt8 := 0\nlet b := a - 1",
            "let a: UInt8 := 20\nlet b := a * 13",
        ]
        for body in overflow8Cases {
            await assertRuntimeError("fn main() {\n\(body)\n}", expected: .integerOverflow)
        }

        // Unary negate on UInt8 is compile error
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { let a: UInt8 := 1\nlet b := -a }")) { err in
            XCTAssertEqual(
                err as? LilaCompileError,
                .typeMismatch(expected: "signed numeric type", actual: "UInt8")
            )
        }

        // Conversion overflow
        for (expr, fromT, toT) in [
            ("Int8(128)", "Int64", "Int8"),
            ("Int8(-129)", "Int64", "Int8"),
            ("UInt8(-1)", "Int64", "UInt8"),
            ("UInt8(256)", "Int64", "UInt8"),
            ("UInt8(-0.5)", "Float64", "UInt8"),
            ("Int8(128.0)", "Float64", "Int8"),
            ("UInt8(256.0)", "Float64", "UInt8"),
        ] {
            await assertRuntimeError("fn main() { let x := \(expr) }", expected: .conversionOverflow(from: fromT, to: toT))
        }
    }

    // MARK: - 4. Non-Decimal & Underscore Literals

    func testNonDecimalAndUnderscoreLiterals() async throws {
        let source = """
        open std.collections

        fn main() {
            let b1: UInt8 := 0b1100_1010
            let b2: Int8 := -0b1000_0000
            let o1: UInt16 := 0o7_77
            let h1: Int16 := 0x7F_FF
            let h2: Int8 := -0x80
            let d1: Int := 1_000_000
            let f1: Float := 3.14_15
            let f2: Float := 1_0.5_0e1_0
            let fa: FixedArray<Int8, 0x03> := [0b1, 0o2, 0x03]
            println(b1)
            println(b2)
            println(o1)
            println(h1)
            println(h2)
            println(d1)
            println(f1)
            println(f2 > 1.0e10)
            println(fa)
        }
        """
        let expected = """
        202
        -128
        511
        32767
        -128
        1000000
        3.1415
        true
        [1, 2, 3]

        """
        try await assertOutput(source, expectedOutput: expected)

        let badLiterals: [(literal: String, message: String)] = [
            ("0b102", "invalid binary integer literal"),
            ("0b", "invalid binary integer literal"),
            ("0b_1", "invalid binary integer literal"),
            ("0o8", "invalid octal integer literal"),
            ("0xG", "invalid hexadecimal integer literal"),
            ("0x", "invalid hexadecimal integer literal"),
            ("100_", "invalid integer literal"),
            ("100u8", "invalid integer literal"),
        ]
        for item in badLiterals {
            let source = "fn main() { let x := \(item.literal) }"
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source)) { err in
                guard let parseErr = err as? LilaParseError else {
                    return XCTFail("Expected LilaParseError for \(item.literal), got \(err)")
                }
                XCTAssertEqual(parseErr.message, item.message)
                XCTAssertEqual(parseErr.line, 1)
                XCTAssertEqual(parseErr.column, 22)
                XCTAssertNotNil(parseErr.span)
            }
        }
    }

    // MARK: - 5. Boolean Operators & Short-Circuiting

    func testBooleanOperatorsAndShortCircuit() async throws {
        let source = """
        var evalCount: Int := 0

        @sideEffects(IO.Console, Blocking)
        fn hitTrue() -> Bool {
            println("hitTrue")
            return true
        }

        @sideEffects(IO.Console, Blocking)
        fn hitFalse() -> Bool {
            println("hitFalse")
            return false
        }

        @sideEffects(Globals)
        fn xorHitFalse() -> Bool {
            evalCount := evalCount + 10
            return false
        }

        fn main() {
            // Truth tables
            println(true and true)
            println(true and false)
            println(false or true)
            println(false or false)
            println(true xor true)
            println(true xor false)
            println(false xor true)
            println(false xor false)
            println(not true)
            println(not(false))

            // Short-circuiting div-by-zero guard
            let x := 0
            if x != 0 and 100 div x > 5 {
                println("bad")
            } else {
                println("safe")
            }

            // Side-effect verification: `and` and `or` short-circuit, `xor` evaluates both
            let sc1 := false and hitTrue()
            let sc2 := true or hitFalse()
            println(sc1)
            println(sc2)
            let sc2b := true and hitTrue()
            println(sc2b)
            println(evalCount)
            let sc3 := true xor xorHitFalse()
            println(sc3)
            println(evalCount)

            // Word-boundary identifiers must remain valid variable names
            let android := 1
            let order := 2
            let nothing := 3
            let xorg := 4
            let div2 := 5
            let modulo := 6
            let shl_val := 7
            println(android + order + nothing + xorg + div2 + modulo + shl_val)
        }
        """
        let expected = """
        true
        false
        true
        false
        false
        true
        true
        false
        false
        true
        safe
        false
        true
        hitTrue
        true
        0
        true
        10
        28

        """
        try await assertOutput(source, expectedOutput: expected)

        // Helpful parse errors for legacy &&, ||, !
        for (src, expectedSub) in [
            ("fn main() { let a := true && false }", "and"),
            ("fn main() { let a := true || false }", "or"),
            ("fn main() { let a := !true }", "not"),
        ] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: src)) { err in
                guard let parseErr = err as? LilaParseError else {
                    XCTFail("Expected LilaParseError, got \(err)")
                    return
                }
                XCTAssertTrue(parseErr.message.contains(expectedSub), "Parse error '\(parseErr.message)' missing '\(expectedSub)'")
            }
        }

        // Helpful compile errors for integer operands to Boolean ops
        for (src, hint) in [
            ("fn main() { let a := 1 and 2 }", "bitAnd"),
            ("fn main() { let a := 1 or 2 }", "bitOr"),
            ("fn main() { let a := 1 xor 2 }", "bitXor"),
            ("fn main() { let a := not 1 }", "bitNot"),
        ] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: src)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .invalidOperatorOperands(let msg) = typedErr.kind else {
                    XCTFail("Expected invalidOperatorOperands, got \(err)")
                    return
                }
                XCTAssertTrue(msg.contains(hint))
            }
        }
    }

    // MARK: - 6. Bitwise Operators & Shifts

    func testBitwiseOperatorsAllWidthsAndShifts() async throws {
        let source = """
        comptime fn ctBitOps() -> Int8 {
            let a: Int8 := 0b0011_1100
            let b: Int8 := 0b0000_1111
            return (a bitXor b) bitOr Int8(0b1000_0000 - 256)
        }

        fn main() {
            // Int64 default literals
            let a := 0b1100
            let b := 0b1010
            println(a bitAnd b)
            println(a bitOr b)
            println(a bitXor b)
            println(bitNot Int64(0))
            println(bitNot Int64(-1))
            println(a shl 2)
            println(a shr 2)
            println(Int64(-1) shr 1)

            // Signed Int8 fixed-width bit representation & logical right shift
            let s8: Int8 := -1
            let minS8: Int8 := -128
            println(bitNot Int8(0))
            println(bitNot s8)
            println(bitNot Int8(0b0000_1111))
            println(Int8(1) shl Int8(7))
            println(s8 shr Int8(1))
            println(minS8 shr Int8(7))
            println(minS8 shl Int8(0))
            println(minS8 shr Int8(0))

            // Unsigned UInt8
            let u8: UInt8 := 0b1000_0001
            println(bitNot UInt8(0))
            println(u8 shl UInt8(1))
            println(u8 shr UInt8(7))

            // Int16, UInt16, Int32, UInt32, UInt64
            println(Int16(-1) shr Int16(1))
            println(UInt16(0x8001) shl UInt16(1))
            println(Int32(-1) shr Int32(1))
            println(UInt32(0x8000_0001) shr UInt32(31))
            println(UInt64(1) shl UInt64(63))
            println((UInt64(1) shl UInt64(63)) shr UInt64(63))

            println(comptime ctBitOps())
        }
        """
        let expected = """
        8
        14
        6
        -1
        0
        48
        3
        9223372036854775807
        -1
        0
        -16
        -128
        127
        1
        -128
        -128
        255
        2
        1
        32767
        2
        2147483647
        1
        9223372036854775808
        1
        -77

        """
        try await assertOutput(source, expectedOutput: expected)

        // Out-of-range shift amounts at runtime
        let badShiftCases: [(String, String, String, Int)] = [
            ("let x: Int8 := 1 shl -1", "-1", "Int8", 8),
            ("let x: Int8 := 1 shr 8", "8", "Int8", 8),
            ("let x: UInt8 := 1 shl 8", "8", "UInt8", 8),
            ("let x: UInt8 := 1 shr 9", "9", "UInt8", 8),
            ("let x: Int16 := 1 shl 16", "16", "Int16", 16),
            ("let x: Int32 := 1 shr -1", "-1", "Int32", 32),
            ("let x: Int32 := 1 shl 32", "32", "Int32", 32),
            ("let x := 1 shl -1", "-1", "Int64", 64),
            ("let x := 1 shr 64", "64", "Int64", 64),
        ]
        for (body, amt, typeName, width) in badShiftCases {
            await assertRuntimeError(
                "fn main() { \(body) }",
                expected: .invalidShiftAmount(amount: amt, type: typeName, bitWidth: width)
            )
        }

        // Out-of-range shift amounts at comptime
        for expr in ["Int8(1) shl Int8(-1)", "Int8(1) shr Int8(8)", "1 shl 64"] {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: "fn main() { let x := comptime (\(expr)) }")) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .comptimeError = typedErr.kind else {
                    XCTFail("Expected comptimeError for \(expr), got \(err)")
                    return
                }
            }
        }

        // Invalid operand types for bitwise ops
        let badBitwiseSources = [
            "fn main() { let x := true bitAnd false }",
            "fn main() { let x := true bitOr false }",
            "fn main() { let x := true bitXor false }",
            "fn main() { let x := bitNot true }",
            "fn main() { let x := 1.5 bitAnd 2.5 }",
            "fn main() { let x := 1.5 shl 1.0 }",
        ]
        for src in badBitwiseSources {
            await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: src)) { err in
                guard let typedErr = err as? LilaCompileError,
                      case .invalidOperatorOperands = typedErr.kind else {
                    XCTFail("Expected invalidOperatorOperands for '\(src)', got \(err)")
                    return
                }
            }
        }

        // Mixed integer widths in bitwise/shift ops rejected
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: """
        fn main() {
            let a: UInt8 := 1
            let b: Int64 := 2
            let c := a shl b
        }
        """)) { err in
            XCTAssertEqual(err as? LilaCompileError, .mixedTypeArithmetic(op: "shl", lhs: "UInt8", rhs: "Int64"))
        }
    }

    // MARK: - 7. Precedence, Custom Operators & `where` Inference

    func testOperatorPrecedenceCustomOperatorsAndWhereInference() async throws {
        let source = """
        object Mask {
            public let bits: UInt8
            public fn init(bits: UInt8) { self.bits := bits }
            public operator bitNot(v: Self) -> Self = Mask(bits: bitNot v.bits)
            public operator bitAnd(a: Self, b: Self) -> Self = Mask(bits: a.bits bitAnd b.bits)
            public operator bitOr(a: Self, b: Self) -> Self = Mask(bits: a.bits bitOr b.bits)
            public operator bitXor(a: Self, b: Self) -> Self = Mask(bits: a.bits bitXor b.bits)
            public operator shl(a: Self, b: Self) -> Self = Mask(bits: a.bits shl b.bits)
            public operator shr(a: Self, b: Self) -> Self = Mask(bits: a.bits shr b.bits)
            public operator div(a: Self, b: Self) -> Self = Mask(bits: a.bits div b.bits)
            public operator mod(a: Self, b: Self) -> Self = Mask(bits: a.bits mod b.bits)
            public operator not(v: Self) -> Bool = v.bits == UInt8(0)
        }

        fn inferBits(a: UInt8, b: UInt8) -> UInt8 {
            return helper(a, b)
        }
        where {
            fn helper(x, y) = ((x bitAnd y) shl 1) mod 255
        }

        fn main() {
            // Precedence: Unary > Mul > Add > Shift > bitAnd > bitXor > bitOr > Comparison > and > xor > or
            println(bitNot Int8(0) bitAnd Int8(0x0F))    // (-1) bitAnd 15 = 15
            println(1 + 2 shl 1)                         // (1 + 2) shl 1 = 6
            println(0xFF bitAnd 0x0F == 15)              // (0xFF bitAnd 0x0F) == 15 -> true
            println(0b1100 bitOr 0b0010 bitAnd 0b0101)   // 0b1100 bitOr (0b0010 bitAnd 0b0101) = 12
            println(0b1100 bitOr 0b0110 bitXor 0b0101)   // 0b1100 bitOr (0b0110 bitXor 0b0101) = 15
            println(true or false and false)             // true or (false and false) = true
            println(true or true xor true)               // true or (true xor true) = true
            println(false and true xor true)             // (false and true) xor true = true

            // Custom operators
            let m1 := Mask(bits: 0b1100)
            let m2 := Mask(bits: 0b1010)
            println((m1 bitAnd m2).bits)
            println((m1 bitOr m2).bits)
            println((m1 bitXor m2).bits)
            println((bitNot Mask(bits: 0x0F)).bits)
            println((m1 shl Mask(bits: 1)).bits)
            println((m1 shr Mask(bits: 2)).bits)
            println((Mask(bits: 17) div Mask(bits: 5)).bits)
            println((Mask(bits: 17) mod Mask(bits: 5)).bits)
            println(not Mask(bits: 0))
            println(not m1)

            // `where` inference
            println(inferBits(UInt8(0b1101), UInt8(0b0111)))
        }
        """
        let expected = """
        15
        6
        true
        12
        15
        true
        true
        true
        8
        14
        6
        240
        24
        3
        3
        2
        true
        false
        10

        """
        try await assertOutput(source, expectedOutput: expected)
    }
}
