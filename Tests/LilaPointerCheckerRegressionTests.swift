import XCTest
@testable import LilaCompiler

final class LilaPointerCheckerRegressionTests: LilaTestCase {
    // MARK: - Helpers

    private func makeNewtypeFlagContext() -> LilaTypeChecker.CheckContext {
        var env = LilaTypeEnv()
        env.scopes[0].structs["LocalBorrow"] = CheckedStructDef(
            isLocal: true,
            name: "LocalBorrow",
            fields: [
                LilaStructField(name: "p", type: .pointer(.local(isMutable: true), .int64))
            ]
        )
        env.scopes[0].newtypes["WrappedBorrow"] = CheckedNewtypeDef(
            name: "WrappedBorrow",
            immediateUnderlying: .custom("LocalBorrow"),
            baseRuntimeType: .custom("LocalBorrow")
        )
        var ctx = LilaTypeChecker.CheckContext(env: env)
        ctx.program.env.pushScope()
        ctx.callable.scopeDepth = 1
        ctx.program.env.scopes[1].variables["value"] = CheckedVarBinding(
            type: .custom("WrappedBorrow"),
            isMutable: true
        )
        return ctx
    }

    private func assertPointerError(
        _ source: String,
        message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await LilaRunner.runAndCaptureOutput(source: source), file: file, line: line) { error in
            XCTAssertEqual(error as? LilaCompileError, .pointerError(message), file: file, line: line)
        }
    }

    // MARK: - PointerTransfersAndLifetimes: newtype-conversion flag propagation

    func testLocalFieldStoreFlagSurvivesImmediateNewtypeConversion() throws {
        var ctx = makeNewtypeFlagContext()
        ctx.callable.selfMode = .initializing
        let (expr, finalType, localOrigin) = try LilaTypeChecker.checkAndLowerPointerValueTransfer(
            rawValueExpr: .variable("value"),
            loweredValue: .variable("value"),
            inferredType: .custom("WrappedBorrow"),
            targetType: .custom("LocalBorrow"),
            isMutableBinding: true,
            contextDesc: "field assignment 'LocalHolder.field'",
            allowLocalFieldStore: true,
            ctx: &ctx
        )
        XCTAssertEqual(expr, .variable("value"))
        XCTAssertEqual(finalType, .custom("LocalBorrow"))
        XCTAssertNil(localOrigin)
        XCTAssertTrue(
            ctx.flow.movedVariables.contains(LilaTypeChecker.VarKey(scopeDepth: 1, name: "value"))
        )
    }

    func testLifetimeReturnFlagSurvivesImmediateNewtypeConversion() throws {
        var ctx = makeNewtypeFlagContext()
        let (expr, finalType, localOrigin) = try LilaTypeChecker.checkAndLowerPointerValueTransfer(
            rawValueExpr: .variable("value"),
            loweredValue: .variable("value"),
            inferredType: .custom("WrappedBorrow"),
            targetType: .custom("LocalBorrow"),
            isMutableBinding: false,
            contextDesc: "return statement",
            allowLocalReturn: true,
            ctx: &ctx
        )
        XCTAssertEqual(expr, .variable("value"))
        XCTAssertEqual(finalType, .custom("LocalBorrow"))
        XCTAssertNil(localOrigin)
        XCTAssertTrue(
            ctx.flow.movedVariables.contains(LilaTypeChecker.VarKey(scopeDepth: 1, name: "value"))
        )
    }

    func testNonCopyableLocalTransferWithoutFlagsStillRejected() {
        var ctx = makeNewtypeFlagContext()
        ctx.callable.selfMode = .initializing
        XCTAssertThrowsError(
            try LilaTypeChecker.checkAndLowerPointerValueTransfer(
                rawValueExpr: .variable("value"),
                loweredValue: .variable("value"),
                inferredType: .custom("WrappedBorrow"),
                targetType: .custom("LocalBorrow"),
                isMutableBinding: true,
                contextDesc: "field assignment 'LocalHolder.field'",
                ctx: &ctx
            )
        ) { error in
            XCTAssertEqual(
                error as? LilaCompileError,
                .pointerError(
                    "cannot move or copy non-copyable value of type 'LocalBorrow'; wrap it in 'single const ptr' or 'single mut ptr' and move with 'take'"
                )
            )
        }
    }

    // MARK: - PointerTypeValidation: isPointerFree generic arguments

    func testCopyableAndPointerFreeDescendsUnresolvedGenericArguments() {
        let ctx = LilaTypeChecker.CheckContext(env: LilaTypeEnv())
        let pointerArg = LilaType.pointer(.single(isMutable: false), .int64)
        XCTAssertFalse(
            LilaTypeChecker.isCopyableAndPointerFree(
                .generic(name: "UnregisteredBox", args: [pointerArg]),
                ctx: ctx
            )
        )
        XCTAssertFalse(
            LilaTypeChecker.isCopyableAndPointerFree(
                .generic(name: "UnregisteredBox", args: [.pointer(.local(isMutable: false), .int64)]),
                ctx: ctx
            )
        )
        XCTAssertTrue(
            LilaTypeChecker.isCopyableAndPointerFree(
                .generic(name: "UnregisteredBox", args: [.int64]),
                ctx: ctx
            )
        )
        XCTAssertTrue(
            LilaTypeChecker.isCopyableAndPointerFree(
                .generic(name: "UnregisteredBox", args: [.int64, .constant(.int(4))]),
                ctx: ctx
            )
        )
        XCTAssertTrue(
            LilaTypeChecker.isCopyableAndPointerFree(
                .generic(
                    name: "UnregisteredBox",
                    args: [.pointer(.multiple(isMutable: false), .int64)]
                ),
                ctx: ctx
            )
        )
    }

    // MARK: - PointerConversionAndCalls: struct-deinit take field guard

    func testStructDeinitTakeArgumentToMultipleConstPtrRejected() async {
        await assertPointerError("""
        struct Data { v: Int }
        fn share(p: multiple const ptr Data) {}
        struct Holder {
            p: single mut ptr Data
            deinit {
                share(take p)
            }
        }
        fn main() {}
        """, message: "'take' cannot move out of field 'p'")
    }

    func testStructDeinitTakeArgumentToLinkPtrRejectedInsideIsolatedObject() async {
        await assertPointerError("""
        struct Data { v: Int }
        isolated object Box {
            var x: Int := 0
            public fn init() {}
            public mutating fn f() {
                fn consume(p: link Data) {}
                struct Holder {
                    p: single mut ptr Data
                    deinit {
                        consume(take p)
                    }
                }
            }
        }
        fn main() {}
        """, message: "'take' cannot move out of field 'p'")
    }

    func testStructDeinitOptionalTakeFieldRemainsSafe() async throws {
        let source = """
        struct Data {
            v: Int
            deinit { println("drop data") }
        }
        struct Holder {
            slot: Optional<single mut ptr Data>
            deinit {
                match take slot {
                    Some(p) => { println(p.v) }
                    None => {}
                }
            }
        }
        fn main() {
            let h := Holder(slot: Some(Data(v: 7)))
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "7\ndrop data\n")
    }
}
