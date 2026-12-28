import XCTest
@testable import LilaCompiler

final class LilaCheckedConversionsAndAllowTests: LilaTestCase {
    private func check(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> [LilaCompileWarning] {
        try LilaRunner.checkOnlyWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            strictness: strictness,
            buildMode: buildMode
        )
    }

    private func run(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await LilaRunner.runAndCaptureOutputWithWarnings(
            source: source,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    private func assertCompileError(
        _ source: String,
        strictness: LilaStrictnessLevel = .easy,
        file: StaticString = #filePath,
        line: UInt = #line,
        check expected: (LilaCompileError) -> Void
    ) {
        do {
            _ = try self.check(source, strictness: strictness)
            XCTFail("Expected LilaCompileError", file: file, line: line)
        } catch let err as LilaCompileError {
            expected(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertParseOrCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check expected: (Error) -> Void
    ) {
        do {
            _ = try self.check(source, strictness: .easy)
            XCTFail("Expected error", file: file, line: line)
        } catch {
            expected(error)
        }
    }

    private func assertRuntimeError(
        _ source: String,
        expected: LilaRuntimeError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source, strictness: .easy)
            XCTFail("Expected runtime error \(expected)", file: file, line: line)
        } catch let err as LilaRuntimeError {
            XCTAssertEqual(err, expected, file: file, line: line)
        } catch {
            XCTFail("Expected LilaRuntimeError.\(expected), got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. std.convert Checked Numeric Conversions

    func testNumericConversionErrorEquatableAndAliases() async throws {
        let source = """
        open std.assert { assert, assertEq }
        open std.convert { NumericConversionError, tryInt, tryFloat }

        @effects(Contained)
        fn checkEq<T: Equatable>(actual: T, expected: T) {
            assertEq(actual, expected)
        }

        fn main() {
            checkEq<NumericConversionError>(NumericConversionError.OutOfRange, NumericConversionError.OutOfRange)
            checkEq<NumericConversionError>(NumericConversionError.NotANumber, NumericConversionError.NotANumber)
            checkEq<NumericConversionError>(NumericConversionError.Infinite, NumericConversionError.Infinite)
            assert(NumericConversionError.OutOfRange != NumericConversionError.NotANumber, "distinct errors")
            assert(NumericConversionError.NotANumber != NumericConversionError.Infinite, "distinct errors")
            assert(tryInt(Int32(42)) == Ok(Int64(42)), "tryInt alias")
            assert(tryFloat(Int32(7)) == Ok(Float64(7.0)), "tryFloat alias")
            let infVal := 1.0e308 * 10.0
            let nanVal := infVal - infVal
            match tryInt(nanVal) {
                Ok(_) => assert(false, "expected NotANumber")
                Err(e) => assertEq(e, NumericConversionError.NotANumber)
            }
            match tryInt(infVal) {
                Ok(_) => assert(false, "expected Infinite")
                Err(e) => assertEq(e, NumericConversionError.Infinite)
            }
            println("ok")
        }
        """
        let (out, warnings) = try await run(source, strictness: .moderate)
        XCTAssertEqual(out, "ok\n")
        XCTAssertTrue(warnings.isEmpty, "Unexpected warnings: \(warnings)")
    }

    func testCheckedConversionsAll100PairsRuntimeAndComptime() async throws {
        let source = """
        open std.assert { assert }
        open std.convert {
            NumericConversionError,
            tryConvert,
            tryInt8, tryInt16, tryInt32, tryInt64,
            tryUInt8, tryUInt16, tryUInt32, tryUInt64,
            tryFloat32, tryFloat64
        }

        @effects(Pure)
        fn assertEqRes<T: Equatable>(actual: Result<T, NumericConversionError>, expected: Result<T, NumericConversionError>) {
            match actual {
                Ok(a) => match expected {
                    Ok(e) => assert(a == e, "Ok mismatch")
                    Err(_) => assert(false, "expected Err, got Ok")
                }
                Err(a) => match expected {
                    Ok(_) => assert(false, "expected Ok, got Err")
                    Err(e) => assert(a == e, "Err mismatch")
                }
            }
        }

        @effects(Pure)
        fn verifyAllPairs() -> Bool {
            // --- Integer -> Integer (all 64 pairs: identity, widening, narrowing, cross-sign) ---
            assertEqRes(tryInt8(Int8(-128)), Ok(Int8(-128)))
            assertEqRes(tryInt8(Int8(127)), Ok(Int8(127)))
            assertEqRes(tryInt16(Int8(-128)), Ok(Int16(-128)))
            assertEqRes(tryInt32(Int8(127)), Ok(Int32(127)))
            assertEqRes(tryInt64(Int8(-128)), Ok(Int64(-128)))
            assertEqRes(tryUInt8(Int8(0)), Ok(UInt8(0)))
            assertEqRes(tryUInt8(Int8(127)), Ok(UInt8(127)))
            assertEqRes(tryUInt8(Int8(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(Int8(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(Int8(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(Int8(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(Int8(127)), Ok(UInt16(127)))
            assertEqRes(tryUInt32(Int8(127)), Ok(UInt32(127)))
            assertEqRes(tryUInt64(Int8(127)), Ok(UInt64(127)))

            assertEqRes(tryInt8(Int16(-128)), Ok(Int8(-128)))
            assertEqRes(tryInt8(Int16(127)), Ok(Int8(127)))
            assertEqRes(tryInt8(Int16(-129)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt8(Int16(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(Int16(-32768)), Ok(Int16(-32768)))
            assertEqRes(tryInt32(Int16(32767)), Ok(Int32(32767)))
            assertEqRes(tryInt64(Int16(-32768)), Ok(Int64(-32768)))
            assertEqRes(tryUInt8(Int16(255)), Ok(UInt8(255)))
            assertEqRes(tryUInt8(Int16(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt8(Int16(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(Int16(32767)), Ok(UInt16(32767)))
            assertEqRes(tryUInt16(Int16(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(Int16(32767)), Ok(UInt32(32767)))
            assertEqRes(tryUInt64(Int16(32767)), Ok(UInt64(32767)))

            assertEqRes(tryInt8(Int32(-129)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(Int32(-32768)), Ok(Int16(-32768)))
            assertEqRes(tryInt16(Int32(-32769)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(Int32(32768)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(Int32(-2147483648)), Ok(Int32(-2147483648)))
            assertEqRes(tryInt64(Int32(2147483647)), Ok(Int64(2147483647)))
            assertEqRes(tryUInt8(Int32(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(Int32(65535)), Ok(UInt16(65535)))
            assertEqRes(tryUInt16(Int32(65536)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(Int32(2147483647)), Ok(UInt32(2147483647)))
            assertEqRes(tryUInt32(Int32(-1)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(Int32(-1)), Err(NumericConversionError.OutOfRange))

            assertEqRes(tryInt8(Int64(127)), Ok(Int8(127)))
            assertEqRes(tryInt8(Int64(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(Int64(32767)), Ok(Int16(32767)))
            assertEqRes(tryInt16(Int64(32768)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(Int64(-2147483648)), Ok(Int32(-2147483648)))
            assertEqRes(tryInt32(Int64(-2147483649)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(Int64(2147483648)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt64(Int64(-9223372036854775808)), Ok(Int64(-9223372036854775808)))
            assertEqRes(tryUInt8(Int64(255)), Ok(UInt8(255)))
            assertEqRes(tryUInt8(Int64(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(Int64(65535)), Ok(UInt16(65535)))
            assertEqRes(tryUInt16(Int64(65536)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(Int64(4294967295)), Ok(UInt32(4294967295)))
            assertEqRes(tryUInt32(Int64(4294967296)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(Int64(9223372036854775807)), Ok(UInt64(9223372036854775807)))
            assertEqRes(tryUInt64(Int64(-1)), Err(NumericConversionError.OutOfRange))

            assertEqRes(tryInt8(UInt8(127)), Ok(Int8(127)))
            assertEqRes(tryInt8(UInt8(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(UInt8(255)), Ok(Int16(255)))
            assertEqRes(tryInt32(UInt8(255)), Ok(Int32(255)))
            assertEqRes(tryInt64(UInt8(255)), Ok(Int64(255)))
            assertEqRes(tryUInt8(UInt8(255)), Ok(UInt8(255)))
            assertEqRes(tryUInt16(UInt8(255)), Ok(UInt16(255)))
            assertEqRes(tryUInt32(UInt8(255)), Ok(UInt32(255)))
            assertEqRes(tryUInt64(UInt8(255)), Ok(UInt64(255)))

            assertEqRes(tryInt8(UInt16(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(UInt16(32767)), Ok(Int16(32767)))
            assertEqRes(tryInt16(UInt16(32768)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(UInt16(65535)), Ok(Int32(65535)))
            assertEqRes(tryInt64(UInt16(65535)), Ok(Int64(65535)))
            assertEqRes(tryUInt8(UInt16(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(UInt16(65535)), Ok(UInt16(65535)))
            assertEqRes(tryUInt32(UInt16(65535)), Ok(UInt32(65535)))
            assertEqRes(tryUInt64(UInt16(65535)), Ok(UInt64(65535)))

            assertEqRes(tryInt8(UInt32(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(UInt32(32768)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(UInt32(2147483647)), Ok(Int32(2147483647)))
            assertEqRes(tryInt32(UInt32(2147483648)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt64(UInt32(4294967295)), Ok(Int64(4294967295)))
            assertEqRes(tryUInt8(UInt32(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(UInt32(65536)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(UInt32(4294967295)), Ok(UInt32(4294967295)))
            assertEqRes(tryUInt64(UInt32(4294967295)), Ok(UInt64(4294967295)))

            assertEqRes(tryInt8(UInt64(128)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(UInt64(32768)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(UInt64(2147483648)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt64(UInt64(9223372036854775807)), Ok(Int64(9223372036854775807)))
            assertEqRes(tryInt64(UInt64(9223372036854775808)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt8(UInt64(256)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(UInt64(65536)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(UInt64(4294967296)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(UInt64(18446744073709551615)), Ok(UInt64(18446744073709551615)))

            // --- Integer -> Float (all 16 pairs, always Ok) ---
            assertEqRes(tryFloat32(Int8(-5)), Ok(Float32(-5.0)))
            assertEqRes(tryFloat64(Int8(-5)), Ok(Float64(-5.0)))
            assertEqRes(tryFloat32(Int16(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(Int16(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(Int32(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(Int32(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(Int64(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(Int64(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(UInt8(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(UInt8(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(UInt16(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(UInt16(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(UInt32(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(UInt32(5)), Ok(Float64(5.0)))
            assertEqRes(tryFloat32(UInt64(5)), Ok(Float32(5.0)))
            assertEqRes(tryFloat64(UInt64(5)), Ok(Float64(5.0)))

            // --- Float -> Integer (all 16 pairs) ---
            let negZero64 := 0.0 * -1.0
            let negZero32 := Float32(0.0) * Float32(-1.0)
            let inf64 := 1.0e308 * 10.0
            let negInf64 := -inf64
            let nan64 := inf64 - inf64
            @allow(trappingNumericConversion) let inf32 := Float32(inf64)
            @allow(trappingNumericConversion) let negInf32 := Float32(negInf64)
            @allow(trappingNumericConversion) let nan32 := Float32(nan64)

            assertEqRes(tryInt8(negZero64), Ok(Int8(0)))
            assertEqRes(tryUInt8(negZero64), Ok(UInt8(0)))
            assertEqRes(tryInt8(negZero32), Ok(Int8(0)))
            assertEqRes(tryUInt8(negZero32), Ok(UInt8(0)))
            assertEqRes(tryInt8(-0.5), Ok(Int8(0)))
            assertEqRes(tryUInt8(-0.5), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(-0.5), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(-0.5), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(-0.5), Err(NumericConversionError.OutOfRange))

            assertEqRes(tryInt8(-128.9), Ok(Int8(-128)))
            assertEqRes(tryInt8(127.9), Ok(Int8(127)))
            assertEqRes(tryInt8(-129.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt8(128.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt16(-32768.9), Ok(Int16(-32768)))
            assertEqRes(tryInt16(32768.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt32(Float32(-2147483648.0)), Ok(Int32(-2147483648)))
            assertEqRes(tryInt32(Float32(2147483647)), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryInt64(-9223372036854775808.0), Ok(Int64(-9223372036854775808)))
            assertEqRes(tryInt64(9223372036854775808.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt8(255.9), Ok(UInt8(255)))
            assertEqRes(tryUInt8(256.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt16(65536.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt32(4294967296.0), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryUInt64(18446744073709551616.0), Err(NumericConversionError.OutOfRange))

            // NaN checked strictly before Infinite
            assertEqRes(tryInt8(nan64), Err(NumericConversionError.NotANumber))
            assertEqRes(tryUInt64(nan64), Err(NumericConversionError.NotANumber))
            assertEqRes(tryInt32(nan32), Err(NumericConversionError.NotANumber))
            assertEqRes(tryUInt8(nan32), Err(NumericConversionError.NotANumber))
            assertEqRes(tryInt8(inf64), Err(NumericConversionError.Infinite))
            assertEqRes(tryInt8(negInf64), Err(NumericConversionError.Infinite))
            assertEqRes(tryUInt64(inf32), Err(NumericConversionError.Infinite))
            assertEqRes(tryInt64(negInf32), Err(NumericConversionError.Infinite))

            // Also cover Float32 -> remaining int widths
            assertEqRes(tryInt8(Float32(127.0)), Ok(Int8(127)))
            assertEqRes(tryInt16(Float32(32767.0)), Ok(Int16(32767)))
            assertEqRes(tryInt64(Float32(10.0)), Ok(Int64(10)))
            assertEqRes(tryUInt8(Float32(255.0)), Ok(UInt8(255)))
            assertEqRes(tryUInt16(Float32(65535.0)), Ok(UInt16(65535)))
            assertEqRes(tryUInt32(Float32(10.0)), Ok(UInt32(10)))
            assertEqRes(tryUInt64(Float32(10.0)), Ok(UInt64(10)))

            // --- Float -> Float (all 4 pairs) ---
            assertEqRes(tryFloat32(Float32(1.5)), Ok(Float32(1.5)))
            assertEqRes(tryFloat64(Float64(1.5)), Ok(Float64(1.5)))
            assertEqRes(tryFloat64(Float32(1.5)), Ok(Float64(1.5)))
            assertEqRes(tryFloat64(inf32), Ok(inf64))
            assertEqRes(tryFloat32(inf64), Ok(inf32))
            assertEqRes(tryFloat32(negInf64), Ok(negInf32))
            match tryFloat32(nan64) {
                Ok(v) => assert(v != v, "Float64 NaN -> Float32 preserves NaN")
                Err(_) => assert(false, "Float64 NaN -> Float32 must succeed")
            }

            // IEEE 754 Float64 -> Float32 overflow midpoint: (2 - 2^-24) * 2^127
            let justBelow := 340282356779733620000000000000000000000.0
            let atMidpoint := 340282356779733661637539395458142568448.0
            assertEqRes(tryFloat32(justBelow), Ok(Float32(340282346638528859811704183484516925440.0)))
            assertEqRes(tryFloat32(-justBelow), Ok(Float32(-340282346638528859811704183484516925440.0)))
            assertEqRes(tryFloat32(atMidpoint), Err(NumericConversionError.OutOfRange))
            assertEqRes(tryFloat32(-atMidpoint), Err(NumericConversionError.OutOfRange))

            // Generic tryConvert<From, To>
            assertEqRes(tryConvert<Int32, Int8>(Int32(100)), Ok(Int8(100)))
            assertEqRes(tryConvert<Int32, Int8>(Int32(200)), Err(NumericConversionError.OutOfRange))
            return true
        }

        comptime {
            let ok := verifyAllPairs()
            assert(ok, "comptime verifyAllPairs")
        }

        fn main() {
            assert(verifyAllPairs(), "runtime verifyAllPairs")
            println("all100ok")
        }
        """
        let (out, warnings) = try await run(source, strictness: .moderate)
        XCTAssertEqual(out, "all100ok\n")
        XCTAssertTrue(warnings.isEmpty, "Unexpected warnings: \(warnings)")
    }

    func testTrappingConversionsMatchCheckedErrorBoundaries() async {
        await assertRuntimeError(
            """
            fn main() {
                let x: Float32 := Float32(Int32(2147483647))
                @allow(trappingNumericConversion)
                let _y := Int32(x)
            }
            """,
            expected: .conversionOverflow(from: "Float32", to: "Int32")
        )
        await assertRuntimeError(
            """
            fn main() {
                let m := 340282356779733661637539395458142568448.0
                @allow(trappingNumericConversion)
                let _y := Float32(m)
            }
            """,
            expected: .conversionOverflow(from: "Float64", to: "Float32")
        )
        await assertRuntimeError(
            """
            fn main() {
                let d := -0.5
                @allow(trappingNumericConversion)
                let _y := UInt8(d)
            }
            """,
            expected: .conversionOverflow(from: "Float64", to: "UInt8")
        )
        await assertRuntimeError(
            """
            fn main() {
                let u: UInt64 := UInt64(9223372036854775808)
                @allow(trappingNumericConversion)
                let _y := Int64(u)
            }
            """,
            expected: .conversionOverflow(from: "UInt64", to: "Int64")
        )
    }

    // MARK: - 2. std.convert Saturating Integer Conversions

    func testSaturatingConversionsRuntimeAndComptime() async throws {
        let source = """
        open std.assert { assert, assertEq }
        open std.convert {
            saturatingConvert,
            saturatingInt,
            saturatingInt8, saturatingInt16, saturatingInt32, saturatingInt64,
            saturatingUInt8, saturatingUInt16, saturatingUInt32, saturatingUInt64
        }

        @effects(Pure)
        fn verifySat() -> Bool {
            // Under-min & over-max
            assertEq(saturatingUInt8(-5), UInt8(0))
            assertEq(saturatingUInt8(300), UInt8(255))
            assertEq(saturatingUInt8(42), UInt8(42))
            assertEq(saturatingInt8(-200), Int8(-128))
            assertEq(saturatingInt8(200), Int8(127))
            assertEq(saturatingInt8(-9223372036854775808), Int8(-128))
            assertEq(saturatingInt8(9223372036854775807), Int8(127))

            assertEq(saturatingInt16(-40000), Int16(-32768))
            assertEq(saturatingInt16(40000), Int16(32767))
            assertEq(saturatingInt32(-3000000000), Int32(-2147483648))
            assertEq(saturatingInt32(3000000000), Int32(2147483647))
            assertEq(saturatingInt64(UInt64(18446744073709551615)), Int64(9223372036854775807))
            assertEq(saturatingInt(UInt64(18446744073709551615)), Int64(9223372036854775807))

            assertEq(saturatingUInt16(-1), UInt16(0))
            assertEq(saturatingUInt16(70000), UInt16(65535))
            assertEq(saturatingUInt32(-10), UInt32(0))
            assertEq(saturatingUInt32(5000000000), UInt32(4294967295))
            assertEq(saturatingUInt64(-1), UInt64(0))

            // Cross-sign & lossless/identity
            assertEq(saturatingInt8(UInt8(255)), Int8(127))
            assertEq(saturatingInt8(UInt8(100)), Int8(100))
            assertEq(saturatingUInt8(Int8(-1)), UInt8(0))
            assertEq(saturatingUInt64(Int8(127)), UInt64(127))
            assertEq(saturatingInt64(Int8(-128)), Int64(-128))
            assertEq(saturatingInt32(Int32(1234)), Int32(1234))
            assertEq(saturatingConvert<Int64, UInt8>(500), UInt8(255))
            return true
        }

        comptime {
            assert(verifySat(), "comptime verifySat")
        }

        fn main() {
            assert(verifySat(), "runtime verifySat")
            println("satok")
        }
        """
        let (out, warnings) = try await run(source, strictness: .moderate)
        XCTAssertEqual(out, "satok\n")
        XCTAssertTrue(warnings.isEmpty, "Unexpected warnings: \(warnings)")
    }

    func testSaturatingRejectsFloats() {
        assertCompileError(
            """
            open std.convert { saturatingInt8 }
            fn main() {
                let _x := saturatingInt8(3.14)
            }
            """
        ) { err in
            guard case .constraintNotSatisfied(let type, let constraint, _) = err.kind else {
                XCTFail("Expected constraintNotSatisfied, got \(err.kind)")
                return
            }
            XCTAssertEqual(type, "Float64")
            XCTAssertEqual(constraint, "Integer")
        }

        assertCompileError(
            """
            open std.convert { saturatingConvert }
            fn main() {
                let _x := saturatingConvert<Float32, Int8>(Float32(1.0))
            }
            """
        ) { err in
            guard case .constraintNotSatisfied(let type, let constraint, _) = err.kind else {
                XCTFail("Expected constraintNotSatisfied, got \(err.kind)")
                return
            }
            XCTAssertEqual(type, "Float32")
            XCTAssertEqual(constraint, "Integer")
        }
    }

    // MARK: - 3. Bounded-Generic Numeric Conversions & [trappingNumericConversion]

    func testBoundedGenericConversionsAndLosslessSilence() async throws {
        let source = """
        @effects(Pure)
        fn widenSigned<T: SignedInt>(x: T) -> Int64 = Int64(x)

        @effects(Pure)
        fn widenUnsigned<T: UnsignedInt>(x: T) -> UInt64 = UInt64(x)

        @effects(Pure)
        fn intToF32<T: Integer>(x: T) -> Float32 = Float32(x)

        @effects(Pure)
        fn anyToF64<T: Number>(x: T) -> Float64 = Float64(x)

        @effects(Pure)
        fn litConversions() -> Float32 {
            let _a := Int8(-128)
            let _b := Int8((-1))
            let _c := Int64(-9223372036854775808)
            let _d := UInt8(255)
            return Float32(-3.14)
        }

        fn main() {
            println(widenSigned(Int8(-5)))
            println(widenUnsigned(UInt8(7)))
            println(intToF32(Int16(4)))
            println(anyToF64(Float32(2.5)))
            println(litConversions())
        }
        """
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            let warnings = try check(source, strictness: level)
            let trapping = warnings.filter { $0.message.contains("[trappingNumericConversion]") }
            XCTAssertTrue(trapping.isEmpty, "Unexpected trapping warnings in \(level): \(trapping)")
        }
        let (out, _) = try await run(source, strictness: .moderate)
        XCTAssertTrue(out.hasPrefix("-5\n7\n4.0\n2.5\n"), "Got: \(out)")
    }

    func testTrappingLintModesOutOfRangeLiteralsGenericsComptimeAndHints() async throws {
        // Silent in easy; warns in moderate & laborious (never escalates to error)
        let trappingSrc = """
        @effects(Pure)
        fn narrowInt(x: Int) -> Int8 = Int8(x)

        @effects(Pure)
        fn floatToInt(x: Float) -> Int32 = Int32(x)

        @effects(Pure)
        fn f64ToF32(x: Float64) -> Float32 = Float32(x)

        @effects(Pure)
        fn unsignedToI64<T: UnsignedInt>(x: T) -> Int64 = Int64(x)

        @effects(Pure)
        fn genericConvert<From: Number, To: Number>(x: From) -> To = To(x)

        comptime fn comptimeNarrow(x: Int) -> Int8 = Int8(x)

        comptime {
            let n: Int := 1
            let _c := Int8(n)
            let _d := comptimeNarrow(1)
        }

        fn main() {
            let _ := narrowInt(1)
            let _ := floatToInt(1.0)
            let _ := f64ToF32(1.0)
            let _ := unsignedToI64(UInt8(1))
            let _ := genericConvert<Int32, Int8>(Int32(1))
            let _ := genericConvert<Int64, Int16>(Int64(1))
        }
        """
        let easyWarnings = try check(trappingSrc, strictness: .easy)
        XCTAssertTrue(easyWarnings.filter { $0.message.contains("[trappingNumericConversion]") }.isEmpty)

        for level in [LilaStrictnessLevel.moderate, .laborious] {
            let warnings = try check(trappingSrc, strictness: level)
            let msgs = warnings.map(\.message).filter { $0.contains("[trappingNumericConversion]") }
            // Int->Int includes saturating hint
            XCTAssertTrue(
                msgs.contains { $0.contains("converting 'Int64' to 'Int8'") && $0.contains("std.convert.tryInt8") && $0.contains("std.convert.saturatingInt8") },
                "Missing int->int hint in \(level): \(msgs)"
            )
            // Float->Int omits saturating hint
            XCTAssertTrue(
                msgs.contains { $0.contains("converting 'Float64' to 'Int32'") && $0.contains("std.convert.tryInt32") && !$0.contains("saturating") },
                "Float->Int must omit saturating in \(level): \(msgs)"
            )
            // Float64->Float32 omits saturating hint
            XCTAssertTrue(
                msgs.contains { $0.contains("converting 'Float64' to 'Float32'") && $0.contains("std.convert.tryFloat32") && !$0.contains("saturating") },
                "Float64->Float32 must omit saturating in \(level): \(msgs)"
            )
            // Bounded generic T: UnsignedInt -> Int64 warns
            XCTAssertTrue(
                msgs.contains { $0.contains("to 'Int64'") && $0.contains("std.convert.tryInt64") },
                "Missing unsignedToI64 warning in \(level): \(msgs)"
            )
            // Abstract From/To emits single parametric warning pointing to tryConvert<From, To>
            let genericHits = msgs.filter { $0.contains("std.convert.tryConvert<From, To>") }
            XCTAssertEqual(genericHits.count, 1, "Expected single parametric warning for genericConvert, got: \(msgs)")
            // Comptime fn & comptime block both warn
            XCTAssertGreaterThanOrEqual(msgs.filter { $0.contains("converting 'Int64' to 'Int8'") }.count, 3)
        }

        // Out-of-range untyped literals warn (still compile, trap if executed)
        let outOfRangeSrc = """
        fn main() {
            let _a := Int8(128)
            let _b := Int8(-129)
            let _c := UInt8(-1)
            let _d := Float32(1.0e100)
        }
        """
        let oorWarnings = try check(outOfRangeSrc, strictness: .moderate)
        let oorMsgs = oorWarnings.map(\.message).filter { $0.contains("[trappingNumericConversion]") }
        XCTAssertEqual(oorMsgs.count, 4, "Expected 4 out-of-range literal warnings, got: \(oorMsgs)")

        // Newtype wrap/unwrap does NOT trigger [trappingNumericConversion]
        let newtypeSrc = """
        newtype CustomerID = Int
        @effects(Pure)
        fn roundtrip(n: Int) -> Int {
            let id := CustomerID(n)
            return Int(id)
        }
        fn main() {
            let _ := roundtrip(5)
        }
        """
        let ntWarnings = try check(newtypeSrc, strictness: .laborious)
        XCTAssertTrue(ntWarnings.filter { $0.message.contains("[trappingNumericConversion]") }.isEmpty)
    }

    // MARK: - 4. @allow(...) Always-Warning IDs

    func testAllowAlwaysWarningIDsIncludingReleaseAndWhereShadowing() async throws {
        // broadEffects, nestedNonCapturingFunction, redundantEffects, trappingNumericConversion
        let source = """
        @allow(broadEffects)
        @effects(Outside)
        fn overlyBroad() -> Int = 1

        @allow(redundantEffects)
        @effects(Pure, Pure)
        fn redundant() -> Int = 2

        @allow(nestedNonCapturingFunction)
        @effects(Pure)
        fn hasNested(x: Int) -> Int {
            @effects(Pure)
            fn addOne(v: Int) -> Int = v + 1
            return addOne(x)
        }

        @allow(trappingNumericConversion)
        @effects(Pure)
        fn narrow(x: Int) -> Int8 = Int8(x)

        fn main() {
            let _ := overlyBroad() + redundant() + hasNested(1) + Int(narrow(3))
        }
        """
        let warnings = try check(source, strictness: .laborious)
        XCTAssertTrue(warnings.isEmpty, "Expected all always-warning IDs suppressed, got: \(warnings)")

        // debugPrintInRelease in release build mode
        let debugUnsuppressed = """
        fn main() {
            Debug.println("unsuppressed")
        }
        """
        let (_, _, unsupW) = try await LilaRunner.runAndCaptureIOWithWarnings(
            source: debugUnsuppressed,
            strictness: .laborious,
            buildMode: .release
        )
        XCTAssertEqual(unsupW.filter { $0.message.contains("[debugPrintInRelease]") }.count, 1)

        let debugSuppressed = """
        fn main() {
            @allow(debugPrintInRelease)
            Debug.println("suppressed")
        }
        """
        let (_, _, supW) = try await LilaRunner.runAndCaptureIOWithWarnings(
            source: debugSuppressed,
            strictness: .laborious,
            buildMode: .release
        )
        XCTAssertTrue(supW.filter { $0.message.contains("[debugPrintInRelease]") }.isEmpty, "Got: \(supW)")

        // whereShadowing canonical ID & suppression
        let shadowUnsuppressed = """
        @effects(Pure)
        fn helper() -> Int = 1

        @effects(Pure)
        fn caller() -> Int = helper()
            where {
                fn helper() -> Int = 2
            }

        fn main() {
            let _ := caller()
        }
        """
        let shadowW = try check(shadowUnsuppressed, strictness: .easy)
        XCTAssertTrue(shadowW.contains { $0.message.contains("[whereShadowing]") }, "Got: \(shadowW)")

        let shadowSuppressed = """
        @effects(Pure)
        fn helper() -> Int = 1

        @allow(whereShadowing)
        @effects(Pure)
        fn caller() -> Int = helper()
            where {
                fn helper() -> Int = 2
            }

        fn main() {
            let _ := caller()
        }
        """
        let shadowSupW = try check(shadowSuppressed, strictness: .laborious)
        XCTAssertTrue(shadowSupW.filter { $0.message.contains("[whereShadowing]") }.isEmpty, "Got: \(shadowSupW)")
    }

    // MARK: - 5. @allow(...) Escalating IDs & "Warnings Only" Invariant

    func testAllowEscalatingIDsSuppressInModerateAndStillErrorInLaborious() throws {
        // All 8 escalating IDs suppressed in moderate
        let moderateSrc = """
        @allow(unusedOpen)
        open std.math { sqrt }

        @allow(unusedOpen)
        public open std.cmp { max }

        @allow(missingDocumentation)
        public module DocMod {
            @allow(missingDocumentation)
            @effects(Pure)
            public fn undocumented() -> Int = 1
        }

        @allow(missingEffects)
        fn noEffects(x: Int) -> Int {
            return x
        }

        newtype Meter = Int

        @allow(implicitNewtypeConversion)
        @effects(Pure)
        fn takeInt(x: Int) -> Int {
            let m := Meter(x)
            return m
        }

        @effects(Pure)
        fn returnsResult() -> Result<Int, String> = Ok(1)

        @allow(unusedLocal, unusedParameter, discardedResult, unnecessaryMutability)
        @effects(Pure)
        fn escalated(unusedArg: Int) {
            let unused := 1
            var unchanged := 2
            let _ := unchanged
            returnsResult()
        }

        fn main() {
            let _ := DocMod.undocumented() + noEffects(1) + takeInt(1)
            escalated(0)
        }
        """
        let modWarnings = try check(moderateSrc, strictness: .moderate)
        XCTAssertTrue(modWarnings.isEmpty, "Expected no warnings in moderate, got: \(modWarnings)")

        // Unused @allow(...) stays silent across easy, moderate, laborious
        let unusedAllowSrc = """
        @allow(unusedLocal, trappingNumericConversion, missingDocumentation)
        @effects(Pure)
        fn clean(x: Int) -> Int = x + 1

        fn main() {
            let _ := clean(1)
        }
        """
        for level in [LilaStrictnessLevel.easy, .moderate, .laborious] {
            let w = try check(unusedAllowSrc, strictness: level)
            XCTAssertTrue(w.isEmpty, "Unused @allow must stay silent in \(level), got: \(w)")
        }

        // In laborious, escalating IDs MUST still error even with @allow(...)
        assertCompileError(
            """
            @allow(unusedLocal)
            fn main() { let x := 1 }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessUnusedLocal(let name) = err.kind else {
                XCTFail("Expected strictnessUnusedLocal, got \(err.kind)"); return
            }
            XCTAssertEqual(name, "x")
        }

        assertCompileError(
            """
            @allow(unusedParameter)
            @effects(Pure)
            fn f(p: Int) -> Int = 1
            fn main() { let _ := f(1) }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessUnusedParameter(let name, _) = err.kind else {
                XCTFail("Expected strictnessUnusedParameter, got \(err.kind)"); return
            }
            XCTAssertEqual(name, "p")
        }

        assertCompileError(
            """
            @effects(Pure)
            fn r() -> Result<Int, String> = Ok(1)
            @allow(discardedResult)
            fn main() { r() }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessDiscardedResult = err.kind else {
                XCTFail("Expected strictnessDiscardedResult, got \(err.kind)"); return
            }
        }

        assertCompileError(
            """
            @allow(unusedOpen)
            open std.math { sqrt }
            fn main() {}
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessUnusedOpen = err.kind else {
                XCTFail("Expected strictnessUnusedOpen, got \(err.kind)"); return
            }
        }

        assertCompileError(
            """
            @allow(unnecessaryMutability)
            fn main() { var v := 1; println(v) }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessUnnecessaryMutability = err.kind else {
                XCTFail("Expected strictnessUnnecessaryMutability, got \(err.kind)"); return
            }
        }

        assertCompileError(
            """
            module docs_test
            @allow(missingDocumentation)
            @effects(Pure)
            public fn pubFn() -> Int = 1
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessMissingDocumentation = err.kind else {
                XCTFail("Expected strictnessMissingDocumentation, got \(err.kind)"); return
            }
        }

        assertCompileError(
            """
            newtype Tag = Int
            @allow(implicitNewtypeConversion)
            @effects(Pure)
            fn f(x: Int) -> Int {
                let t := Tag(x)
                return t
            }
            fn main() { let _ := f(1) }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessImplicitNewtypeConversion = err.kind else {
                XCTFail("Expected strictnessImplicitNewtypeConversion, got \(err.kind)"); return
            }
        }

        assertCompileError(
            """
            @allow(missingEffects)
            fn f(x: Int) -> Int = x
            fn main() { let _ := f(1) }
            """,
            strictness: .laborious
        ) { err in
            guard case .strictnessMissingSideEffects = err.kind else {
                XCTFail("Expected strictnessMissingSideEffects, got \(err.kind)"); return
            }
        }
    }

    // MARK: - 6. Placements, Ordering, Reflection Exclusion & Comptime Inheritance

    func testAllowPlacementsOrderingDocCommentsReflectionAndComptimeInheritance() async throws {
        let source = """
        @allow(missingDocumentation)
        @strictness(moderate)
        public module ModA {
            @effects(Pure)
            public fn a() -> Int = 1
        }

        @strictness(moderate)
        @allow(missingDocumentation)
        public module ModB {
            @effects(Pure)
            public fn b() -> Int = 2
        }

        /// Doc before @allow.
        @allow(unusedLocal, unusedLocal)
        @allow(trappingNumericConversion)
        @effects(Pure)
        public fn docBefore(x: Int) -> Int8 {
            let unused := 0
            return Int8(x)
        }

        @allow(trappingNumericConversion)
        /// Doc between attributes.
        @effects(Pure)
        public fn docBetween(x: Int) -> Int8 = Int8(x)

        @allow(trappingNumericConversion)
        @effects(Pure)
        /** Block doc after attributes. */
        public fn docAfter(x: Int) -> Int8 = Int8(x)

        @allow(missingDocumentation)
        public sealed typespec Secret for Int, String = object {}

        @allow(missingDocumentation)
        local struct LocalPair {
            a: Int
            b: Int
        }

        @allow(missingDocumentation)
        public typespec HasItem = object {
            @allow(missingDocumentation)
            type Item
            @allow(missingDocumentation)
            @effects(Pure)
            fn item() -> Item
        }

        @allow(missingDocumentation)
        @effects(Pure)
        public object Box implements HasItem {
            @allow(missingDocumentation)
            type Item = Int
            public let value: Int
            @allow(missingDocumentation)
            public var count: Int
            public fn init(v: Int) {
                self.value := v
                self.count := 0
            }
            @allow(missingDocumentation)
            @effects(Pure)
            public fn item() -> Int = self.value
            @allow(missingDocumentation)
            @effects(Pure)
            public fn get() -> Int = self.value
            @allow(missingDocumentation)
            @effects(Pure)
            public operator +(lhs: Box, rhs: Box) -> Int = lhs.value + rhs.value
        }

        @allow(trappingNumericConversion)
        @effects(Pure)
        fn fromOpt(opt: Optional<Int>) -> Int32 {
            match opt {
                Some(x) => @allow(trappingNumericConversion) return Int32(x)
                None => return 0
            }
        }

        @allow(trappingNumericConversion)
        @effects(Pure)
        fn genericComptime<T: Number>(x: T) -> Int8 {
            comptime if reflect.name(T) == "Int8" {
                return x
            }
            return Int8(x)
        }

        @effects(Pure)
        fn stmtWhereTest() -> Int {
            @allow(unusedLocal)
            let res := helper()
                where {
                    @effects(Pure)
                    fn helper() -> Int {
                        let innerUnused := 1
                        return 42
                    }
                }
            return res
        }

        @allow(trappingNumericConversion)
        @effects(Pure)
        fn reflTarget() -> Int = 1

        comptime {
            let anns := reflect.annotations(reflTarget)
            std.assert.assert(anns.count() == 1, "@allow must be excluded from reflect.annotations (only effects remains)")
            std.assert.assert(reflect.hasAnnotation(reflTarget, "effects"), "effects remains visible")
            std.assert.assert(not reflect.hasAnnotation(reflTarget, "allow"), "@allow must be excluded from reflect.hasAnnotation")
        }

        fn main() {
            let b := Box(3)
            let _ := ModA.a() + ModB.b() + Int(docBefore(1)) + Int(docBetween(2)) + Int(docAfter(3))
            let _ := b.get() + (b + b)
            let _ := fromOpt(Some(5)) + Int32(genericComptime(Int8(1))) + Int32(genericComptime(Int32(2)))
            let _ := stmtWhereTest()
            println("ok")
        }
        """
        let (out, warnings) = try await run(source, strictness: .moderate)
        XCTAssertEqual(out, "ok\n")
        XCTAssertTrue(warnings.isEmpty, "Unexpected warnings: \(warnings)")
    }

    // MARK: - 7. Rejected Positions & Validation Errors

    func testAllowRejectedPositionsAndValidationErrors() {
        // File-level before braceless module
        assertCompileError(
            """
            @allow(unusedLocal)
            module demo
            fn main() {}
            """
        ) { err in
            guard case .allowNotAllowed = err.kind else {
                XCTFail("Expected allowNotAllowed, got \(err.kind)"); return
            }
        }

        // File-level standalone
        assertCompileError(
            """
            @allow(unusedLocal)
            @strictness(easy)
            fn main() {}
            """
        ) { err in
            guard case .allowNotAllowed = err.kind else {
                XCTFail("Expected allowNotAllowed, got \(err.kind)"); return
            }
        }

        // Visibility before @allow
        assertParseOrCompileError(
            """
            public @allow(unusedLocal) fn f() {}
            fn main() {}
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("annotations must appear before 'public'"), "Got: \(err)")
        }

        // else if-level @allow
        assertParseOrCompileError(
            """
            fn main() {
                if true {
                } @allow(unusedLocal) else if false {
                }
            }
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("expected end of statement"), "Got: \(err)")
        }

        // Parameter-level @allow
        assertParseOrCompileError(
            """
            fn f(@allow(unusedParameter) x: Int) {}
            fn main() {}
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("expected parameter name") || "\(err)".contains("allow") || "\(err)".contains("SyntaxError"), "Got: \(err)")
        }

        // Pattern-level @allow
        assertParseOrCompileError(
            """
            fn main() {
                let opt: Optional<Int> := Some(1)
                match opt {
                    @allow(unusedLocal) Some(x) => { println(x) }
                    None => {}
                }
            }
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("expected") || "\(err)".contains("allow") || "\(err)".contains("SyntaxError"), "Got: \(err)")
        }

        // Expression-level @allow
        assertParseOrCompileError(
            """
            fn main() {
                let _x := @allow(trappingNumericConversion) Int32(1)
            }
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("allow") || "\(err)".contains("SyntaxError") || "\(err)".contains("expected"), "Got: \(err)")
        }

        // Anonymous closure expression
        assertParseOrCompileError(
            """
            fn main() {
                let _f := @allow(unusedParameter) fn (x: Int) -> Int = 1
            }
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("allow") || "\(err)".contains("SyntaxError") || "\(err)".contains("expected"), "Got: \(err)")
        }

        // Function type
        assertParseOrCompileError(
            """
            alias F = @allow(unusedParameter) (Int) -> Int
            fn main() {}
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("allow") || "\(err)".contains("SyntaxError") || "\(err)".contains("expected"), "Got: \(err)")
        }

        // Invocation<R> type
        assertParseOrCompileError(
            """
            fn f(inv: @allow(unusedParameter) Invocation<Int>) {}
            fn main() {}
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("allow") || "\(err)".contains("SyntaxError") || "\(err)".contains("expected"), "Got: \(err)")
        }

        // Empty @allow()
        assertParseOrCompileError(
            """
            @allow()
            fn main() {}
            """
        ) { err in
            XCTAssertTrue("\(err)".contains("expected diagnostic ID in '@allow(...)'"), "Got: \(err)")
        }

        // Unknown warning ID with exact SourceSpan
        let unknownSrc = """
        @allow(nonExistent)
        fn main() {}
        """
        assertCompileError(unknownSrc) { err in
            guard case .unknownAllowWarning(let id, let validIDs) = err.kind else {
                XCTFail("Expected unknownAllowWarning, got \(err.kind)"); return
            }
            XCTAssertEqual(id, "nonExistent")
            XCTAssertTrue(validIDs.contains("trappingNumericConversion"))
            XCTAssertTrue(validIDs.contains("whereShadowing"))
            XCTAssertEqual(err.span?.line, 1)
            XCTAssertEqual(err.span?.column, 8)
        }

        // Error-only IDs with exact SourceSpan
        for errorOnlyID in ["tryForbidden", "unexaminedResult"] {
            let src = "@allow(\(errorOnlyID))\nfn main() {}\n"
            assertCompileError(src) { err in
                guard case .allowErrorOnlyDiagnostic(let id) = err.kind else {
                    XCTFail("Expected allowErrorOnlyDiagnostic for \(errorOnlyID), got \(err.kind)"); return
                }
                XCTAssertEqual(id, errorOnlyID)
                XCTAssertEqual(err.span?.line, 1)
                XCTAssertEqual(err.span?.column, 8)
            }
        }

        // Renamed warning IDs with targeted rename hints and exact SourceSpan
        for (oldID, newID) in [
            ("missingSideEffects", "missingEffects"),
            ("broadSideEffects", "broadEffects"),
            ("redundantSideEffects", "redundantEffects"),
        ] {
            let src = "@allow(\(oldID))\nfn main() {}\n"
            assertCompileError(src) { err in
                guard case .allowRenamedWarning(let id, let to) = err.kind else {
                    XCTFail("Expected allowRenamedWarning for \(oldID), got \(err.kind)"); return
                }
                XCTAssertEqual(id, oldID)
                XCTAssertEqual(to, newID)
                XCTAssertEqual(err.span?.line, 1)
                XCTAssertEqual(err.span?.column, 8)
                XCTAssertTrue(err.description.contains("'\(oldID)' was renamed to '\(newID)'"), "got: \(err)")
            }
        }
    }
}
