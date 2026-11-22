import XCTest
@testable import LilaCompiler

final class LilaPointerTests: XCTestCase {
    private let commonDecls = """
    struct Data { value: Int }

    struct Resource {
        id: Int
        deinit { println(id) }
    }
    """ + "\n"

    private func run(_ source: String) throws -> String {
        try LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private final class FlagBox: @unchecked Sendable {
        var flag = false
    }

    private func assertPointerError(
        _ source: String,
        expectedCode: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let didExecute = FlagBox()
        let interpreter = LilaInterpreter(output: { _ in didExecute.flag = true })
        XCTAssertThrowsError(try interpreter.run(source: source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError[\(expectedCode.rawValue)], got \(error)", file: file, line: line)
                return
            }
            guard case .pointerError(let code, _) = compileError else {
                XCTFail("expected pointerError[\(expectedCode.rawValue)], got \(compileError)", file: file, line: line)
                return
            }
            XCTAssertEqual(code, expectedCode, "unexpected diagnostic: \(compileError)", file: file, line: line)
        }
        XCTAssertFalse(didExecute.flag, "program with diagnostic \(expectedCode.rawValue) must not execute", file: file, line: line)
    }

    private func assertSyntaxError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try run(source), file: file, line: line) { error in
            guard let parseError = error as? LilaParseError else {
                XCTFail("expected LilaParseError, got \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    parseError.message.contains(sub),
                    "expected parse error containing '\(sub)', got '\(parseError.message)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - Section 11.1 Accepted Conformance Examples (A1–A12)

    func testA1TemporaryReadOnlyAccessToOrdinaryVariable() throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func inspect(d: local ptr Data) { println(d.value) }

        func main() {
            var x := Data(value: 1)
            inspect(x)
        }
        """
        XCTAssertEqual(try run(src), "1\n")
    }

    func testA2TemporaryMutableAccessWithMarker() throws {
        let src = commonDecls + """
        func setTo(d: local mut ptr Data, v: Int) { d.value := v }

        func main() {
            var x := Data(value: 1)
            setTo(mut x, 5)
            println(x.value)
        }
        """
        XCTAssertEqual(try run(src), "5\n")
    }

    func testA3SinglePtrTransferAndReceiverCleanup() throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func consume(r: takes single ptr Resource) { println(100) }

        func main() {
            var r: single ptr Resource := Resource(id: 1)
            consume(takes r)
            println(200)
        }
        """
        XCTAssertEqual(try run(src), "100\n1\n200\n")
    }

    func testA4MultiplePtrAliasingAndSharedMutation() throws {
        let src = commonDecls + """
        func main() {
            var a: multiple mut ptr Data := Data(value: 1)
            var b := a
            b.value := 2
            println(a.value)
        }
        """
        XCTAssertEqual(try run(src), "2\n")
    }

    func testA5LocalMultiplePtrInferredImmutableAliases() throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func show(d: local multiple ptr Data) {
            let a := d
            let b := d
            println(a.value)
            println(b.value)
        }

        func main() {
            var x := Data(value: 3)
            show(x)
        }
        """
        XCTAssertEqual(try run(src), "3\n3\n")
    }

    func testA6PassingLocalAccessOnward() throws {
        let src = commonDecls + """
        func inner(d: local mut ptr Data) { d.value := 9 }
        func outer(d: local mut ptr Data) { inner(mut d) }

        func main() {
            var x := Data(value: 0)
            outer(mut x)
            println(x.value)
        }
        """
        XCTAssertEqual(try run(src), "9\n")
    }

    func testA7SameSourceTwiceReadOnly() throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func compare(a: local ptr Data, b: local ptr Data) { println(a.value) }

        func main() {
            var x := Data(value: 4)
            compare(x, x)
        }
        """
        XCTAssertEqual(try run(src), "4\n")
    }

    func testA8ReassigningAfterTakesWithCleanupOrder() throws {
        let src = commonDecls + """
        func eat(r: takes single ptr Resource) { }

        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            eat(takes r)
            r := Resource(id: 2)
            println(300)
        }
        """
        XCTAssertEqual(try run(src), "1\n300\n2\n")
    }

    func testA9ReverseOrderCleanupAtScopeEnd() throws {
        let src = commonDecls + """
        func main() {
            var a: single ptr Resource := Resource(id: 1)
            var b: single ptr Resource := Resource(id: 2)
            println(0)
        }
        """
        XCTAssertEqual(try run(src), "0\n2\n1\n")
    }

    func testA10ReassignmentCleansOldObjectAtAssignment() throws {
        let src = commonDecls + """
        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            r := Resource(id: 2)
            println(0)
        }
        """
        XCTAssertEqual(try run(src), "1\n0\n2\n")
    }

    func testA11NarrowingMutablePath() throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func readIt(d: multiple ptr Data) { println(d.value) }

        func main() {
            var m: multiple mut ptr Data := Data(value: 6)
            readIt(m)
        }
        """
        XCTAssertEqual(try run(src), "6\n")
    }

    func testA12ReturningSinglePtrTransfersResponsibility() throws {
        let src = commonDecls + """
        func make() -> single ptr Resource {
            var r: single ptr Resource := Resource(id: 7)
            return r
        }

        func main() {
            var r := make()
            println(0)
        }
        """
        XCTAssertEqual(try run(src), "0\n7\n")
    }

    // MARK: - Section 11.2 Rejected Conformance Examples (R1–R19, R21)

    func testR1UseAfterTakes() {
        let src = commonDecls + """
        func eat(r: takes single ptr Resource) { }
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            eat(takes r)
            println(r.id)
        }
        """
        assertPointerError(src, expectedCode: .LP001)
    }

    func testR2CopyingSinglePtr() {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var q := p
        }
        """
        assertPointerError(src, expectedCode: .LP002)
    }

    func testR3WriteThroughReadOnlyAccess() {
        let src = commonDecls + """
        func f(d: local ptr Data) { d.value := 1 }
        """
        assertPointerError(src, expectedCode: .LP003)
    }

    func testR4MutableAccessFromReadOnlySource() {
        let src = commonDecls + """
        func setTo(d: local mut ptr Data) { d.value := 1 }
        func main() {
            let x := Data(value: 1)
            setTo(mut x)
        }
        """
        assertPointerError(src, expectedCode: .LP004)
    }

    func testR5LocalAccessEscapingThroughPersistentResult() {
        let src = commonDecls + """
        func f(d: local ptr Data) -> multiple ptr Data { return d }
        """
        assertPointerError(src, expectedCode: .LP005)
    }

    func testR6LocalAccessStoredPersistently() {
        let src = commonDecls + """
        func f(d: local ptr Data) {
            var g: multiple ptr Data := d
        }
        """
        assertPointerError(src, expectedCode: .LP005)
    }

    func testR7LocalMutableMultipleAccess() {
        let src = commonDecls + """
        func f(d: local multiple mut ptr Data) { }
        """
        assertPointerError(src, expectedCode: .LP006)
    }

    func testR8ConflictingArguments() {
        let src1 = commonDecls + """
        func two(a: local ptr Data, b: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            two(x, mut x)
        }
        """
        assertPointerError(src1, expectedCode: .LP007)

        let src2 = commonDecls + """
        func swap(a: local mut ptr Data, b: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            swap(mut x, mut x)
        }
        """
        assertPointerError(src2, expectedCode: .LP007)
    }

    func testR9LocalTypeUsedAsVariableType() {
        let src = commonDecls + """
        func f(d: local multiple ptr Data) {
            let a: local multiple ptr Data := d
        }
        """
        assertPointerError(src, expectedCode: .LP008)
    }

    func testR10LocalAccessInResultType() {
        let src = commonDecls + """
        func f(d: local ptr Data) -> local ptr Data { return d }
        """
        assertPointerError(src, expectedCode: .LP008)
    }

    func testR11SinglePtrParameterWithoutTakes() {
        let src = commonDecls + """
        func f(p: single ptr Data) { }
        """
        assertPointerError(src, expectedCode: .LP012)
    }

    func testR12TakesOnOrdinaryValue() {
        let src = commonDecls + """
        func eat(r: takes single ptr Data) { }
        func main() {
            var x := Data(value: 1)
            eat(takes x)
        }
        """
        assertPointerError(src, expectedCode: .LP010)
    }

    func testR13CopyingNonCopyableValue() {
        let src = commonDecls + """
        func main() {
            var r := Resource(id: 1)
            var r2 := r
        }
        """
        assertPointerError(src, expectedCode: .LP011)
    }

    func testR14PersistentPointerFromExistingVariable() {
        let src = commonDecls + """
        func main() {
            var x := Data(value: 1)
            var p: multiple ptr Data := x
        }
        """
        assertPointerError(src, expectedCode: .LP014)
    }

    func testR15CallSiteMarkerMismatch() {
        let src1 = commonDecls + """
        func modify(d: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            modify(x)
        }
        """
        assertPointerError(src1, expectedCode: .LP015)

        let src2 = commonDecls + """
        func inspect(d: local ptr Data) { }
        func main() {
            var x := Data(value: 1)
            inspect(mut x)
        }
        """
        assertPointerError(src2, expectedCode: .LP015)
    }

    func testR16SingleToMultipleConversion() {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var m: multiple ptr Data := p
        }
        """
        assertPointerError(src, expectedCode: .LP009)
    }

    func testR17ResourceTypeBehindMultiplePtr() {
        let src = commonDecls + """
        func main() {
            var m: multiple ptr Resource := Resource(id: 1)
        }
        """
        assertPointerError(src, expectedCode: .LP013)
    }

    func testR18TakesInLoopWithoutReassignment() {
        let src = commonDecls + """
        func eat(r: takes single ptr Resource) { }
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(takes r)
                i := i + 1
            }
        }
        """
        assertPointerError(src, expectedCode: .LP001)
    }

    func testR21MutableBindingForInferredLocalAccess() {
        let src = commonDecls + """
        func f(d: local multiple ptr Data) {
            var a := d
        }
        """
        assertPointerError(src, expectedCode: .LP016)
    }

    func testR19ModifierOrderSyntaxError() {
        let src = commonDecls + """
        func f(d: mut local ptr Data) { }
        """
        assertSyntaxError(src, containing: "local, single|multiple, mut, ptr")
    }

    // MARK: - Section 3.2 & Section 1.2 Syntax and Deferred Rejections

    func testParserRulesAndDeferredRejections() {
        // Non-canonical spelling `local mut multiple ptr` parses and reports LP006
        assertPointerError(commonDecls + "func f(d: local mut multiple ptr Data) { }", expectedCode: .LP006)
        // `takes multiple ptr` -> LP012
        assertPointerError(commonDecls + "func f(d: takes multiple ptr Data) { }", expectedCode: .LP012)
        // `takes local ptr` -> LP005
        assertPointerError(commonDecls + "func f(d: takes local ptr Data) { }", expectedCode: .LP005)
        // `takes` on non-pointer -> LP012
        assertPointerError(commonDecls + "func f(d: takes Data) { }", expectedCode: .LP012)
        // Local field -> LP008
        assertPointerError(commonDecls + "struct Bad { p: local ptr Data }\nfunc main() {}", expectedCode: .LP008)
        // Pointer-to-pointer -> LP009
        assertPointerError(commonDecls + "func main() { var p: single ptr multiple ptr Data := Data(value: 1) }", expectedCode: .LP009)
        // Partial move (`takes` on a field) -> LP010
        assertPointerError(commonDecls + """
        struct Box { p: single ptr Data }
        func eat(p: takes single ptr Data) {}
        func main() {
            var b := Box(p: Data(value: 1))
            eat(takes b.p)
        }
        """, expectedCode: .LP010)
        // Bare `ptr T` -> syntax error naming canonical order
        assertSyntaxError(commonDecls + "func f(d: ptr Data) {}", containing: "local, single|multiple, mut, ptr")
        // `mut` on by-value type -> syntax error
        assertSyntaxError(commonDecls + "func f(d: mut Data) {}", containing: "canonical order")
    }

    // MARK: - Full 9x8 Conversion Matrix (Section 7)

    func testFullConversionMatrix() throws {
        struct CallerSource {
            let name: String
            let setup: String
            let expr: String
            let inLocalParam: String?
        }
        struct TargetParam {
            let name: String
            let paramDecl: String
            let marker: String
        }

        let sources: [CallerSource] = [
            CallerSource(name: "ordinaryVar", setup: "var s := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "ordinaryLet", setup: "let s := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "singlePtr", setup: "var s: single ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "singleMutPtr", setup: "var s: single mut ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "multiplePtr", setup: "var s: multiple ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "multipleMutPtr", setup: "var s: multiple mut ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "localPtr", setup: "", expr: "s", inLocalParam: "s: local ptr Data"),
            CallerSource(name: "localMutPtr", setup: "", expr: "s", inLocalParam: "s: local mut ptr Data"),
            CallerSource(name: "localMultiplePtr", setup: "", expr: "s", inLocalParam: "s: local multiple ptr Data"),
        ]

        let targets: [TargetParam] = [
            TargetParam(name: "localPtr", paramDecl: "p: local ptr Data", marker: ""),
            TargetParam(name: "localMutPtr", paramDecl: "p: local mut ptr Data", marker: "mut "),
            TargetParam(name: "localMultiplePtr", paramDecl: "p: local multiple ptr Data", marker: ""),
            TargetParam(name: "multiplePtr", paramDecl: "p: multiple ptr Data", marker: ""),
            TargetParam(name: "multipleMutPtr", paramDecl: "p: multiple mut ptr Data", marker: "mut "),
            TargetParam(name: "takesSinglePtr", paramDecl: "p: takes single ptr Data", marker: "takes "),
            TargetParam(name: "takesSingleMutPtr", paramDecl: "p: takes single mut ptr Data", marker: "takes "),
            TargetParam(name: "byValue", paramDecl: "p: Data", marker: ""),
        ]

        // Exact Section 7 matrix: nil = Y (accepted), Diagnostic = expected error code for N
        let expected: [String: [String: LilaPointerDiagnosticCode?]] = [
            "ordinaryVar": [
                "localPtr": nil, "localMutPtr": nil, "localMultiplePtr": nil,
                "multiplePtr": .LP014, "multipleMutPtr": .LP014,
                "takesSinglePtr": .LP010, "takesSingleMutPtr": .LP010, "byValue": nil,
            ],
            "ordinaryLet": [
                "localPtr": nil, "localMutPtr": .LP004, "localMultiplePtr": nil,
                "multiplePtr": .LP014, "multipleMutPtr": .LP014,
                "takesSinglePtr": .LP010, "takesSingleMutPtr": .LP010, "byValue": nil,
            ],
            "singlePtr": [
                "localPtr": nil, "localMutPtr": .LP004, "localMultiplePtr": nil,
                "multiplePtr": .LP009, "multipleMutPtr": .LP009,
                "takesSinglePtr": nil, "takesSingleMutPtr": .LP004, "byValue": .LP009,
            ],
            "singleMutPtr": [
                "localPtr": nil, "localMutPtr": nil, "localMultiplePtr": nil,
                "multiplePtr": .LP009, "multipleMutPtr": .LP009,
                "takesSinglePtr": nil, "takesSingleMutPtr": nil, "byValue": .LP009,
            ],
            "multiplePtr": [
                "localPtr": nil, "localMutPtr": .LP004, "localMultiplePtr": nil,
                "multiplePtr": nil, "multipleMutPtr": .LP004,
                "takesSinglePtr": .LP009, "takesSingleMutPtr": .LP009, "byValue": .LP009,
            ],
            "multipleMutPtr": [
                "localPtr": nil, "localMutPtr": nil, "localMultiplePtr": nil,
                "multiplePtr": nil, "multipleMutPtr": nil,
                "takesSinglePtr": .LP009, "takesSingleMutPtr": .LP009, "byValue": .LP009,
            ],
            "localPtr": [
                "localPtr": nil, "localMutPtr": .LP004, "localMultiplePtr": .LP009,
                "multiplePtr": .LP005, "multipleMutPtr": .LP005,
                "takesSinglePtr": .LP005, "takesSingleMutPtr": .LP005, "byValue": .LP009,
            ],
            "localMutPtr": [
                "localPtr": nil, "localMutPtr": nil, "localMultiplePtr": .LP009,
                "multiplePtr": .LP005, "multipleMutPtr": .LP005,
                "takesSinglePtr": .LP005, "takesSingleMutPtr": .LP005, "byValue": .LP009,
            ],
            "localMultiplePtr": [
                "localPtr": .LP009, "localMutPtr": .LP004, "localMultiplePtr": nil,
                "multiplePtr": .LP005, "multipleMutPtr": .LP005,
                "takesSinglePtr": .LP005, "takesSingleMutPtr": .LP005, "byValue": .LP009,
            ],
        ]

        for src in sources {
            for tgt in targets {
                let callerBody: String
                if let localParam = src.inLocalParam {
                    callerBody = """
                    func caller(\(localParam)) {
                        target(\(tgt.marker)\(src.expr))
                    }
                    func main() {}
                    """
                } else {
                    callerBody = """
                    func main() {
                        \(src.setup)
                        target(\(tgt.marker)\(src.expr))
                    }
                    """
                }
                let program = commonDecls + """
                func target(\(tgt.paramDecl)) {}
                \(callerBody)
                """
                let expectedOutcome = expected[src.name]![tgt.name]!
                if let code = expectedOutcome {
                    assertPointerError(program, expectedCode: code)
                } else {
                    _ = try run(program)
                }
            }
        }

        // Also test temporary (rvalue) expressions in Section 7
        _ = try run(commonDecls + "func f(p: local ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try run(commonDecls + "func f(p: local multiple ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        assertPointerError(commonDecls + "func f(p: local mut ptr Data) {}\nfunc main() { f(mut Data(value: 1)) }", expectedCode: .LP004)
        assertPointerError(commonDecls + "func f(p: multiple ptr Data) {}\nfunc main() { f(Data(value: 1)) }", expectedCode: .LP009)
        assertPointerError(commonDecls + "func f(p: multiple mut ptr Data) {}\nfunc main() { f(mut Data(value: 1)) }", expectedCode: .LP004)
    }

    // MARK: - Control Flow, Exclusivity, Cleanup, and Resource Boundaries

    func testControlFlowMoves() throws {
        // Move on one branch -> moved after join (LP001)
        let oneBranchMove = commonDecls + """
        func eat(r: takes single ptr Resource) {}
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            if true {
                eat(takes r)
            }
            println(r.id)
        }
        """
        assertPointerError(oneBranchMove, expectedCode: .LP001)

        // Move on one branch + reassignment on both paths -> OK
        let bothReassigned = commonDecls + """
        func eat(r: takes single ptr Resource) {}
        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            if true {
                eat(takes r)
                r := Resource(id: 2)
            } else {
                eat(takes r)
                r := Resource(id: 3)
            }
            println(r.id)
        }
        """
        XCTAssertEqual(try run(bothReassigned), "1\n2\n2\n")

        // Move inside early-return branch -> still alive after `if`!
        let earlyReturnMove = commonDecls + """
        func eat(r: takes single ptr Resource) {}
        @sideEffects(IO.Console)
        func test(flag: Bool) {
            var r: single ptr Resource := Resource(id: 10)
            if flag {
                eat(takes r)
                return
            }
            println(r.id)
        }
        func main() { test(false) }
        """
        XCTAssertEqual(try run(earlyReturnMove), "10\n10\n")

        // Loop move WITH reassignment before end of loop body -> OK!
        let loopReassigned = commonDecls + """
        func eat(r: takes single ptr Resource) {}
        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(takes r)
                r := Resource(id: i + 2)
                i := i + 1
            }
            println(99)
        }
        """
        XCTAssertEqual(try run(loopReassigned), "1\n2\n99\n3\n")

        // Loop move before `continue` without reassignment -> LP001
        let loopContinueMoved = commonDecls + """
        func eat(r: takes single ptr Resource) {}
        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(takes r)
                i := i + 1
                if i == 1 { continue }
                r := Resource(id: 2)
            }
        }
        """
        assertPointerError(loopContinueMoved, expectedCode: .LP001)
    }

    func testArgumentExclusivityAndAliases() throws {
        // Distinct fields do not overlap (allowed!)
        let disjointFields = commonDecls + """
        struct Pair { a: Data, b: Data }
        func bump(x: local mut ptr Data, y: local mut ptr Data) {
            x.value := 10
            y.value := 20
        }
        func main() {
            var p := Pair(a: Data(value: 1), b: Data(value: 2))
            bump(mut p.a, mut p.b)
            println(p.a.value)
            println(p.b.value)
        }
        """
        XCTAssertEqual(try run(disjointFields), "10\n20\n")

        // Overlapping prefix `p` and `p.a` with mut -> LP007
        let prefixOverlap = commonDecls + """
        struct Pair { a: Data, b: Data }
        func check(p: local ptr Pair, a: local mut ptr Data) {}
        func main() {
            var p := Pair(a: Data(value: 1), b: Data(value: 2))
            check(p, mut p.a)
        }
        """
        assertPointerError(prefixOverlap, expectedCode: .LP007)

        // Inferred local alias shares origin -> read-only overlap is allowed
        let inferredAliasOverlap = commonDecls + """
        func useTwo(a: local multiple ptr Data, b: local multiple ptr Data) {}
        func f(d: local multiple ptr Data) {
            let a := d
            useTwo(a, d)
        }
        """
        _ = try run(inferredAliasOverlap + "\nfunc main() { var x := Data(value: 1); f(x) }")

        // `takes` overlapping with read-only use of same variable -> LP007
        let takesOverlap = commonDecls + """
        func both(a: takes single ptr Data, b: local ptr Data) {}
        func main() {
            var p: single ptr Data := Data(value: 1)
            both(takes p, p)
        }
        """
        assertPointerError(takesOverlap, expectedCode: .LP007)

        // Distinct persistent pointers can both be `mut` (no alias analysis across separate vars)
        let distinctPersistentMut = commonDecls + """
        func bumpBoth(a: multiple mut ptr Data, b: multiple mut ptr Data) {
            a.value := a.value + 1
            b.value := b.value + 1
        }
        func main() {
            var a: multiple mut ptr Data := Data(value: 1)
            var b := a
            bumpBoth(mut a, mut b)
            println(a.value)
        }
        """
        XCTAssertEqual(try run(distinctPersistentMut), "3\n")
    }

    func testCleanupNestingTemporariesAndResourceBoundaries() throws {
        // Nested struct deinit runs BEFORE its fields, and fields clean in reverse declaration order
        let nestedDeinit = """
        struct Inner {
            id: Int
            deinit { println(id) }
        }
        struct Outer {
            first: Inner
            second: Inner
            deinit { println(999) }
        }
        func main() {
            var o: single ptr Outer := Outer(first: Inner(id: 1), second: Inner(id: 2))
            println(0)
        }
        """
        XCTAssertEqual(try run(nestedDeinit), "0\n999\n2\n1\n")

        // Temporary cleaned at end of enclosing statement (Rule 7)
        let tempCleanup = commonDecls + """
        func touch(r: local ptr Resource) {}
        func main() {
            touch(Resource(id: 88))
            println(99)
        }
        """
        XCTAssertEqual(try run(tempCleanup), "88\n99\n")

        // Transitive deinit struct inside wrapper struct behind multiple ptr -> LP013
        let transitiveDeinit = commonDecls + """
        struct Wrapper { r: Resource }
        func main() {
            var w: multiple ptr Wrapper := Wrapper(r: Resource(id: 1))
        }
        """
        assertPointerError(transitiveDeinit, expectedCode: .LP013)

        // Struct containing `single ptr` field behind multiple ptr -> LP013
        let singleFieldBehindMultiple = commonDecls + """
        struct Holder { p: single ptr Data }
        func main() {
            var m: multiple ptr Holder := Holder(p: Data(value: 1))
        }
        """
        assertPointerError(singleFieldBehindMultiple, expectedCode: .LP013)

        // Built-in `String` is exempt from LP013
        let stringBehindMultiple = """
        func main() {
            var s: multiple mut ptr String := "hi"
            println(s)
        }
        """
        XCTAssertEqual(try run(stringBehindMultiple), "hi\n")

        // `let` mutable pointer variable allows field mutation, rejects rebinding
        let letMutPtrFieldMutation = commonDecls + """
        func main() {
            let p: multiple mut ptr Data := Data(value: 10)
            p.value := 42
            println(p.value)
        }
        """
        XCTAssertEqual(try run(letMutPtrFieldMutation), "42\n")

        let letMutPtrRebind = commonDecls + """
        func main() {
            let p: multiple mut ptr Data := Data(value: 10)
            p := Data(value: 20)
        }
        """
        XCTAssertThrowsError(try run(letMutPtrRebind)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotAssignToImmutableVariable("p"))
        }

        // `var` read-only pointer rejects field mutation with LP003
        let varReadOnlyPtrMutation = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 10)
            p.value := 20
        }
        """
        assertPointerError(varReadOnlyPtrMutation, expectedCode: .LP003)

        // Non-copyable wrapper struct copied by value -> LP011
        let transitiveNonCopyable = commonDecls + """
        struct Box { r: Resource }
        func main() {
            var b := Box(r: Resource(id: 1))
            var b2 := b
        }
        """
        assertPointerError(transitiveNonCopyable, expectedCode: .LP011)
    }
}
