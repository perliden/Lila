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

    private func run(_ source: String) async throws -> String {
        try await LilaInterpreter.runAndCaptureOutput(source: source)
    }

    private final class FlagBox: @unchecked Sendable {
        var flag = false
    }

    private func assertPointerError(
        _ source: String,
        expectedCode: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let didExecute = FlagBox()
        let interpreter = LilaInterpreter(output: { _ in didExecute.flag = true })
        await assertThrowsAsync(try await interpreter.run(source: source), file: file, line: line) { error in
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
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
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

    // MARK: - Section 11.1 Accepted Conformance Examples (A1–A19)

    func testA1TemporaryReadOnlyAccessToOrdinaryVariable() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func inspect(d: local ptr Data) { println(d.value) }

        func main() {
            var x := Data(value: 1)
            inspect(x)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n")
    }

    func testA2TemporaryMutableAccessWithMarker() async throws {
        let src = commonDecls + """
        func setTo(d: local mut ptr Data, v: Int) { d.value := v }

        func main() {
            var x := Data(value: 1)
            setTo(mut x, 5)
            println(x.value)
        }
        """
        try await assertEqualAsync(try await run(src), "5\n")
    }

    func testA3SinglePtrTransferAndReceiverCleanup() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func consume(takes r: single ptr Resource) { println(100) }

        func main() {
            var r: single ptr Resource := Resource(id: 1)
            consume(takes r)
            println(200)
        }
        """
        try await assertEqualAsync(try await run(src), "100\n1\n200\n")
    }

    func testA4MultiplePtrAliasingAndSharedMutation() async throws {
        let src = commonDecls + """
        func main() {
            var a: multiple mut ptr Data := Data(value: 1)
            var b := a
            b.value := 2
            println(a.value)
        }
        """
        try await assertEqualAsync(try await run(src), "2\n")
    }

    func testA5LocalMultiplePtrInferredImmutableAliases() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func show(d: local multiple ptr Data) {
            var a := d
            var b := d
            println(a.value)
            println(b.value)
        }

        func main() {
            var x := Data(value: 3)
            show(x)
        }
        """
        try await assertEqualAsync(try await run(src), "3\n3\n")
    }

    func testA6PassingLocalAccessOnward() async throws {
        let src = commonDecls + """
        func inner(d: local mut ptr Data) { d.value := 9 }
        func outer(d: local mut ptr Data) { inner(mut d) }

        func main() {
            var x := Data(value: 0)
            outer(mut x)
            println(x.value)
        }
        """
        try await assertEqualAsync(try await run(src), "9\n")
    }

    func testA7SameSourceTwiceReadOnly() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func compare(a: local ptr Data, b: local ptr Data) { println(a.value) }

        func main() {
            var x := Data(value: 4)
            compare(x, x)
        }
        """
        try await assertEqualAsync(try await run(src), "4\n")
    }

    func testA8ReassigningAfterTakesWithCleanupOrder() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Resource) { }

        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            eat(takes r)
            r := Resource(id: 2)
            println(300)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n300\n2\n")
    }

    func testA9ReverseOrderCleanupAtScopeEnd() async throws {
        let src = commonDecls + """
        func main() {
            var a: single ptr Resource := Resource(id: 1)
            var b: single ptr Resource := Resource(id: 2)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n2\n1\n")
    }

    func testA10ReassignmentCleansOldObjectAtAssignment() async throws {
        let src = commonDecls + """
        func main() {
            var r: single mut ptr Resource := Resource(id: 1)
            r := Resource(id: 2)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n0\n2\n")
    }

    func testA11MutableSharedPointerPassedAsLocalReadOnlyView() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func readIt(d: local multiple ptr Data) { println(d.value) }

        func main() {
            var m: multiple mut ptr Data := Data(value: 6)
            readIt(m)
        }
        """
        try await assertEqualAsync(try await run(src), "6\n")
    }

    func testA12ReturningSinglePtrTransfersResponsibility() async throws {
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
        try await assertEqualAsync(try await run(src), "0\n7\n")
    }

    func testA13FreezeConversionSingleMutToMultipleReadOnly() async throws {
        let src = commonDecls + """
        func main() {
            var p: single mut ptr Data := Data(value: 1)
            p.value := 2
            var m: multiple ptr Data := takes p
            println(m.value)
        }
        """
        try await assertEqualAsync(try await run(src), "2\n")
    }

    func testA14DroppingMutabilityOnSinglePointer() async throws {
        let src = commonDecls + """
        func main() {
            var p: single mut ptr Data := Data(value: 1)
            p.value := 5
            var q: single ptr Data := takes p
            println(q.value)
        }
        """
        try await assertEqualAsync(try await run(src), "5\n")
    }

    func testA15OmittedKindMeansSingle() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console)
        func show(d: local ptr Data) { println(d.value) }

        func takeSingle(takes p: ptr Data) -> Int {
            return p.value
        }

        func main() {
            var p: mut ptr Data := Data(value: 8)
            p.value := 9
            show(p)
            var r: ptr Data := Data(value: 4)
            println(takeSingle(takes r))
        }
        """
        try await assertEqualAsync(try await run(src), "9\n4\n")
    }

    func testA16TemporaryPassedToTakesParameterWithoutMarker() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Resource) { }

        func main() {
            eat(Resource(id: 1))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n0\n")
    }

    func testA17SingleMutConvertedToMultipleMutThenShared() async throws {
        let src = commonDecls + """
        func main() {
            var p: single mut ptr Data := Data(value: 1)
            var m: multiple mut ptr Data := takes p
            var n := m
            n.value := 3
            println(m.value)
        }
        """
        try await assertEqualAsync(try await run(src), "3\n")
    }

    func testA18DeinitOnAnObject() async throws {
        let src = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        func main() {
            var g: single ptr Guard := Guard(id: 1)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n1\n")
    }

    func testA19CleanupOrderOwnDeinitFirstThenFieldsReverseOrder() async throws {
        let src = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        struct Pair {
            a: Guard
            b: Guard
        }

        func main() {
            var p: single ptr Pair := Pair(a: Guard(id: 1), b: Guard(id: 2))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n2\n1\n")
    }

    // MARK: - Section 11.2 Rejected Conformance Examples (R1–R32)

    func testR1UseAfterTakes() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Resource) { }
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            eat(takes r)
            println(r.id)
        }
        """
        await assertPointerError(src, expectedCode: .LP001)
    }

    func testR2CopyingSinglePtr() async throws {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var q := p
        }
        """
        await assertPointerError(src, expectedCode: .LP002)
    }

    func testR3WriteThroughReadOnlyAccess() async throws {
        let src = commonDecls + """
        func f(d: local ptr Data) { d.value := 1 }
        """
        await assertPointerError(src, expectedCode: .LP003)
    }

    func testR4MutableAccessFromReadOnlySource() async throws {
        let src = commonDecls + """
        func setTo(d: local mut ptr Data) { d.value := 1 }
        func main() {
            let x := Data(value: 1)
            setTo(mut x)
        }
        """
        await assertPointerError(src, expectedCode: .LP004)
    }

    func testR5LocalAccessEscapingThroughPersistentResult() async throws {
        let src = commonDecls + """
        func f(d: local ptr Data) -> multiple ptr Data { return d }
        """
        await assertPointerError(src, expectedCode: .LP005)
    }

    func testR6LocalAccessStoredPersistently() async throws {
        let src = commonDecls + """
        func f(d: local ptr Data) {
            var g: multiple ptr Data := d
        }
        """
        await assertPointerError(src, expectedCode: .LP005)
    }

    func testR7LocalMutableMultipleAccess() async throws {
        let src = commonDecls + """
        func f(d: local multiple mut ptr Data) { }
        """
        await assertPointerError(src, expectedCode: .LP006)
    }

    func testR8ConflictingArguments() async throws {
        let src1 = commonDecls + """
        func two(a: local ptr Data, b: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            two(x, mut x)
        }
        """
        await assertPointerError(src1, expectedCode: .LP007)

        let src2 = commonDecls + """
        func swap(a: local mut ptr Data, b: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            swap(mut x, mut x)
        }
        """
        await assertPointerError(src2, expectedCode: .LP007)
    }

    func testR9LocalTypeUsedAsVariableType() async throws {
        let src = commonDecls + """
        func f(d: local multiple ptr Data) {
            var a: local multiple ptr Data := d
        }
        """
        await assertPointerError(src, expectedCode: .LP008)
    }

    func testR10LocalAccessInResultType() async throws {
        let src = commonDecls + """
        func f(d: local ptr Data) -> local ptr Data { return d }
        """
        await assertPointerError(src, expectedCode: .LP008)
    }

    func testR11SinglePtrParameterWithoutTakes() async throws {
        await assertPointerError(commonDecls + "func f(p: single ptr Data) { }", expectedCode: .LP012)
        await assertPointerError(commonDecls + "func g(p: ptr Data) { }", expectedCode: .LP012)
    }

    func testR12TakesOnOrdinaryValue() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Data) { }
        func main() {
            var x := Data(value: 1)
            eat(takes x)
        }
        """
        await assertPointerError(src, expectedCode: .LP010)
    }

    func testR13CopyingNonCopyableValue() async throws {
        let src = commonDecls + """
        func main() {
            var r := Resource(id: 1)
            var r2 := r
        }
        """
        await assertPointerError(src, expectedCode: .LP011)
    }

    func testR14PersistentPointerFromExistingVariable() async throws {
        let src = commonDecls + """
        func main() {
            var x := Data(value: 1)
            var p: multiple ptr Data := x
        }
        """
        await assertPointerError(src, expectedCode: .LP014)
    }

    func testR15CallSiteMarkerMismatch() async throws {
        let src1 = commonDecls + """
        func modify(d: local mut ptr Data) { }
        func main() {
            var x := Data(value: 1)
            modify(x)
        }
        """
        await assertPointerError(src1, expectedCode: .LP015)

        let src2 = commonDecls + """
        func inspect(d: local ptr Data) { }
        func main() {
            var x := Data(value: 1)
            inspect(mut x)
        }
        """
        await assertPointerError(src2, expectedCode: .LP015)
    }

    func testR16SingleToMultipleWithoutTakes() async throws {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var m: multiple ptr Data := p
        }
        """
        await assertPointerError(src, expectedCode: .LP002)
    }

    func testR17ResourceTypeBehindMultiplePtr() async throws {
        let src = commonDecls + """
        func main() {
            var m: multiple ptr Resource := Resource(id: 1)
        }
        """
        await assertPointerError(src, expectedCode: .LP013)
    }

    func testR18TakesInLoopWithoutReassignment() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Resource) { }
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(takes r)
                i := i + 1
            }
        }
        """
        await assertPointerError(src, expectedCode: .LP001)
    }

    func testR19ModifierOrderSyntaxError() async throws {
        let src = commonDecls + """
        func f(d: mut local ptr Data) { }
        """
        await assertSyntaxError(src, containing: "local, single|multiple, mut, ptr")
    }

    func testR20MutationOfIteratedPathRuleB() async throws {
        // Mutating argument while iterating over `local mut ptr Array<Int>` -> LP007
        let src1 = """
        import Collections.Array
        func mutate(a: local mut ptr Array<Int>) { a.add(9) }
        func f(items: local mut ptr Array<Int>) {
            for x in items {
                mutate(mut items)
            }
        }
        func main() {}
        """
        await assertPointerError(src1, expectedCode: .LP007)

        // Mutating method call directly on iterated collection -> LP007
        let src2 = """
        import Collections.Array
        func f(items: local mut ptr Array<Int>) {
            for x in items {
                items.add(9)
            }
        }
        func main() {}
        """
        await assertPointerError(src2, expectedCode: .LP007)

        // Read-only iteration over local, single, and multiple pointers to Array<Int> succeeds
        let srcReadOnly = """
        import Collections.Array
        func sumLocal(items: local ptr Array<Int>) -> Int {
            var total := 0
            for x in items { total := total + x }
            return total
        }
        func main() {
            var a: single mut ptr Array<Int> := [1, 2, 3]
            var s := 0
            for x in a { s := s + x }
            let m: multiple ptr Array<Int> := takes a
            var ms := 0
            for x in m { ms := ms + x }
            println(sumLocal(m))
            println(s)
            println(ms)
        }
        """
        try await assertEqualAsync(try await run(srcReadOnly), "6\n6\n6\n")
    }

    func testR21WeakeningSharedMutablePointer() async throws {
        let src = commonDecls + """
        func main() {
            var m: multiple mut ptr Data := Data(value: 1)
            var r: multiple ptr Data := m
        }
        """
        await assertPointerError(src, expectedCode: .LP016)
    }

    func testR22ConversionAddingMutability() async throws {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var m: multiple mut ptr Data := takes p
        }
        """
        await assertPointerError(src, expectedCode: .LP004)
    }

    func testR23MultipleToSingle() async throws {
        let src = commonDecls + """
        func main() {
            var m: multiple ptr Data := Data(value: 1)
            var s: single ptr Data := m
        }
        """
        await assertPointerError(src, expectedCode: .LP009)
    }

    func testR24FreezingResourceType() async throws {
        let src = commonDecls + """
        func main() {
            var p: single ptr Resource := Resource(id: 1)
            var m: multiple ptr Resource := takes p
        }
        """
        await assertPointerError(src, expectedCode: .LP013)
    }

    func testR25TakesOfAField() async throws {
        let src = commonDecls + """
        struct Holder { d: single ptr Data }
        func eat(takes d: single ptr Data) { }
        func f(h: local mut ptr Holder) { eat(takes h.d) }
        """
        await assertPointerError(src, expectedCode: .LP010)
    }

    func testR26TakesMarkerOnTemporary() async throws {
        let src = commonDecls + """
        func eat(takes r: single ptr Resource) { }
        func main() {
            eat(takes Resource(id: 1))
        }
        """
        await assertPointerError(src, expectedCode: .LP010)
    }

    func testR27OldTakesPositionInParameter() async throws {
        let src = commonDecls + """
        func eat(r: takes single ptr Resource) { }
        """
        await assertSyntaxError(src, containing: "takes name: type")
    }

    func testR28ThawingReadOnlySinglePointer() async throws {
        let src = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 1)
            var q: single mut ptr Data := takes p
        }
        """
        await assertPointerError(src, expectedCode: .LP004)
    }

    func testR29CopyingObjectWithDeinit() async throws {
        let src = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        func main() {
            var g := Guard(id: 1)
            var h := g
        }
        """
        await assertPointerError(src, expectedCode: .LP011)
    }

    func testR30ObjectWithDeinitBehindMultiplePtr() async throws {
        let src = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        func main() {
            var m: multiple ptr Guard := Guard(id: 1)
        }
        """
        await assertPointerError(src, expectedCode: .LP013)
    }

    func testR31StructContainingObjectWithDeinitBehindMultiplePtr() async throws {
        let src = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        struct Holder { g: Guard }

        func main() {
            var m: multiple ptr Holder := Holder(g: Guard(id: 1))
        }
        """
        await assertPointerError(src, expectedCode: .LP013)
    }

    func testR32DeinitWithParameterSyntaxError() async throws {
        let structSrc = """
        struct Bad {
            id: Int
            deinit(x: Int) { println(x) }
        }
        """
        await assertSyntaxError(structSrc, containing: "takes no parameters")

        let objectSrc = """
        object Bad {
            let id: Int
            deinit(x: Int) { println(x) }
        }
        """
        await assertSyntaxError(objectSrc, containing: "takes no parameters")
    }

    // MARK: - Section 3.2 & Section 1.2 Syntax and Deferred Rejections

    func testParserRulesAndDeferredRejections() async throws {
        // Non-canonical spelling `local mut multiple ptr` parses and reports LP006
        await assertPointerError(commonDecls + "func f(d: local mut multiple ptr Data) { }", expectedCode: .LP006)
        // `takes multiple ptr` -> LP012
        await assertPointerError(commonDecls + "func f(takes d: multiple ptr Data) { }", expectedCode: .LP012)
        // `takes local ptr` -> LP012
        await assertPointerError(commonDecls + "func f(takes d: local ptr Data) { }", expectedCode: .LP012)
        // `takes` on non-pointer -> LP012
        await assertPointerError(commonDecls + "func f(takes d: Data) { }", expectedCode: .LP012)
        // Local field -> LP008
        await assertPointerError(commonDecls + "struct Bad { p: local ptr Data }\nfunc main() {}", expectedCode: .LP008)
        // Pointer-to-pointer -> LP009
        await assertPointerError(commonDecls + "func main() { var p: single ptr multiple ptr Data := Data(value: 1) }", expectedCode: .LP009)
        // Partial move (`takes` on a field) -> LP010
        await assertPointerError(commonDecls + """
        struct Box { p: single ptr Data }
        func eat(takes p: single ptr Data) {}
        func main() {
            var b := Box(p: Data(value: 1))
            eat(takes b.p)
        }
        """, expectedCode: .LP010)
        // `mut` on by-value type -> syntax error
        await assertSyntaxError(commonDecls + "func f(d: mut Data) {}", containing: "canonical order")

        // Type aliases to pointer types (including short-form `ptr Data`)
        let aliasPtrs = commonDecls + """
        alias OwnData = ptr Data
        alias MutShared = multiple mut ptr Data
        func readAlias(takes d: OwnData) -> Int { return d.value }
        func main() {
            var o: OwnData := Data(value: 12)
            var m: MutShared := Data(value: 30)
            println(readAlias(takes o) + m.value)
        }
        """
        try await assertEqualAsync(try await run(aliasPtrs), "42\n")

        // Invalid deinit modifiers / forms
        await assertSyntaxError("object B { public deinit {} }")
        await assertSyntaxError("object B { private deinit {} }")
        await assertSyntaxError("object B { isolated deinit {} }")
        await assertSyntaxError("object B { mutating deinit {} }")
        await assertSyntaxError("object B { @pure deinit {} }")
        await assertSyntaxError("object B { func deinit() {} }")
        await assertSyntaxError("object B { deinit -> Int { return 0 } }")
        await assertSyntaxError("object B { deinit {} deinit {} }")
        await assertSyntaxError("struct S { mutating deinit {} }")
        await assertSyntaxError("struct S { public deinit {} }")
        await assertSyntaxError("struct S { @pure deinit {} }")
        await assertSyntaxError("struct S { deinit -> Int { return 0 } }")
        await assertSyntaxError("func main() { deinit {} }")
    }

    // MARK: - Full 9x8 Conversion Matrix (Section 7.1)

    func testFullConversionMatrix() async throws {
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
            TargetParam(name: "takesSinglePtr", paramDecl: "takes p: single ptr Data", marker: "takes "),
            TargetParam(name: "takesSingleMutPtr", paramDecl: "takes p: single mut ptr Data", marker: "takes "),
            TargetParam(name: "byValue", paramDecl: "p: Data", marker: ""),
        ]

        // Exact Nov 24 Section 7.1 matrix: nil = Y (accepted), Diagnostic = expected error code for N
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
                "takesSinglePtr": .LP010, "takesSingleMutPtr": .LP010, "byValue": .LP009,
            ],
            "multipleMutPtr": [
                "localPtr": nil, "localMutPtr": nil, "localMultiplePtr": nil,
                "multiplePtr": .LP016, "multipleMutPtr": nil,
                "takesSinglePtr": .LP010, "takesSingleMutPtr": .LP010, "byValue": .LP009,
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
                "localPtr": nil, "localMutPtr": .LP004, "localMultiplePtr": nil,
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
                    await assertPointerError(program, expectedCode: code)
                } else {
                    _ = try await run(program)
                }
            }
        }

        // Temporary (rvalue) expressions in Section 7.1 & Section 5.2
        _ = try await run(commonDecls + "func f(p: local ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "func f(p: local multiple ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "func f(p: multiple ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "func f(p: multiple mut ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "func f(takes p: single ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "func f(takes p: single mut ptr Data) {}\nfunc main() { f(Data(value: 1)) }")
        await assertPointerError(commonDecls + "func f(p: local mut ptr Data) {}\nfunc main() { f(mut Data(value: 1)) }", expectedCode: .LP004)
        await assertPointerError(commonDecls + "func f(p: multiple mut ptr Data) {}\nfunc main() { f(mut Data(value: 1)) }", expectedCode: .LP004)
        await assertPointerError(commonDecls + "func f(takes p: single ptr Data) {}\nfunc main() { f(takes Data(value: 1)) }", expectedCode: .LP010)
        await assertPointerError(commonDecls + "func f(p: multiple ptr Resource) {}\nfunc main() { f(Resource(id: 1)) }", expectedCode: .LP013)
        await assertPointerError(commonDecls + "func f(p: multiple ptr Data) {}\nfunc makeM() -> multiple mut ptr Data { return Data(value: 1) }\nfunc main() { f(makeM()) }", expectedCode: .LP016)
    }

    // MARK: - Full 6x4 Matrix (Section 7.2 Declarations, Assignments & Returns)

    func testTable72DeclarationsAssignmentsReturns() async throws {
        struct SourceSpec {
            let name: String
            let setup: String
            let expr: String
            let isLocalParam: String?
        }
        struct DestSpec {
            let name: String
            let typeName: String
            let initExpr: String
        }

        let sources: [SourceSpec] = [
            SourceSpec(name: "fresh", setup: "", expr: "Data(value: 10)", isLocalParam: nil),
            SourceSpec(name: "takesSingle", setup: "var s: single ptr Data := Data(value: 10)", expr: "takes s", isLocalParam: nil),
            SourceSpec(name: "takesSingleMut", setup: "var s: single mut ptr Data := Data(value: 10)", expr: "takes s", isLocalParam: nil),
            SourceSpec(name: "multiple", setup: "var s: multiple ptr Data := Data(value: 10)", expr: "s", isLocalParam: nil),
            SourceSpec(name: "multipleMut", setup: "var s: multiple mut ptr Data := Data(value: 10)", expr: "s", isLocalParam: nil),
            SourceSpec(name: "localPtr", setup: "", expr: "s", isLocalParam: "s: local ptr Data"),
        ]

        let dests: [DestSpec] = [
            DestSpec(name: "single", typeName: "single ptr Data", initExpr: "Data(value: 0)"),
            DestSpec(name: "singleMut", typeName: "single mut ptr Data", initExpr: "Data(value: 0)"),
            DestSpec(name: "multiple", typeName: "multiple ptr Data", initExpr: "Data(value: 0)"),
            DestSpec(name: "multipleMut", typeName: "multiple mut ptr Data", initExpr: "Data(value: 0)"),
        ]

        let expected: [String: [String: LilaPointerDiagnosticCode?]] = [
            "fresh": ["single": nil, "singleMut": nil, "multiple": nil, "multipleMut": nil],
            "takesSingle": ["single": nil, "singleMut": .LP004, "multiple": nil, "multipleMut": .LP004],
            "takesSingleMut": ["single": nil, "singleMut": nil, "multiple": nil, "multipleMut": nil],
            "multiple": ["single": .LP009, "singleMut": .LP009, "multiple": nil, "multipleMut": .LP004],
            "multipleMut": ["single": .LP009, "singleMut": .LP009, "multiple": .LP016, "multipleMut": nil],
            "localPtr": ["single": .LP005, "singleMut": .LP005, "multiple": .LP005, "multipleMut": .LP005],
        ]

        for src in sources {
            for dst in dests {
                let outcome = expected[src.name]![dst.name]!
                let declProg: String
                let assignProg: String
                let retProg: String
                if let param = src.isLocalParam {
                    declProg = commonDecls + "func f(\(param)) { var d: \(dst.typeName) := \(src.expr) }\nfunc main() {}"
                    assignProg = commonDecls + "func f(\(param)) { var d: \(dst.typeName) := \(dst.initExpr)\nd := \(src.expr) }\nfunc main() {}"
                    retProg = commonDecls + "func f(\(param)) -> \(dst.typeName) { return \(src.expr) }\nfunc main() {}"
                } else {
                    declProg = commonDecls + "func main() {\n\(src.setup)\nvar d: \(dst.typeName) := \(src.expr)\n}"
                    assignProg = commonDecls + "func main() {\n\(src.setup)\nvar d: \(dst.typeName) := \(dst.initExpr)\nd := \(src.expr)\n}"
                    retProg = commonDecls + "func make() -> \(dst.typeName) {\n\(src.setup)\nreturn \(src.expr)\n}\nfunc main() { var r := make() }"
                }
                for prog in [declProg, assignProg, retProg] {
                    if let code = outcome {
                        await assertPointerError(prog, expectedCode: code)
                    } else {
                        _ = try await run(prog)
                    }
                }
            }
        }

        // Verify narrowing & freeze preserve runtime semantics and dropped mutability is enforced
        let dropMutAndWrite = commonDecls + """
        func main() {
            var p: single mut ptr Data := Data(value: 1)
            var q: single ptr Data := takes p
            q.value := 2
        }
        """
        await assertPointerError(dropMutAndWrite, expectedCode: .LP003)

        let implicitReturnFreeze = commonDecls + """
        func freezeIt(takes p: single mut ptr Data) -> multiple ptr Data {
            return p
        }
        func main() {
            var s: single mut ptr Data := Data(value: 14)
            let m := freezeIt(takes s)
            println(m.value)
        }
        """
        try await assertEqualAsync(try await run(implicitReturnFreeze), "14\n")
    }

    // MARK: - Control Flow, Exclusivity, Cleanup, and Resource Boundaries

    func testControlFlowMoves() async throws {
        // Move on one branch -> moved after join (LP001)
        let oneBranchMove = commonDecls + """
        func eat(takes r: single ptr Resource) {}
        func main() {
            var r: single ptr Resource := Resource(id: 1)
            if true {
                eat(takes r)
            }
            println(r.id)
        }
        """
        await assertPointerError(oneBranchMove, expectedCode: .LP001)

        // Move on one branch + reassignment on both paths -> OK
        let bothReassigned = commonDecls + """
        func eat(takes r: single ptr Resource) {}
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
        try await assertEqualAsync(try await run(bothReassigned), "1\n2\n2\n")

        // Move inside early-return branch -> still alive after `if`!
        let earlyReturnMove = commonDecls + """
        func eat(takes r: single ptr Resource) {}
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
        try await assertEqualAsync(try await run(earlyReturnMove), "10\n10\n")

        // Loop move WITH reassignment before end of loop body -> OK!
        let loopReassigned = commonDecls + """
        func eat(takes r: single ptr Resource) {}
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
        try await assertEqualAsync(try await run(loopReassigned), "1\n2\n99\n3\n")

        // Loop move before `continue` without reassignment -> LP001
        let loopContinueMoved = commonDecls + """
        func eat(takes r: single ptr Resource) {}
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
        await assertPointerError(loopContinueMoved, expectedCode: .LP001)
    }

    func testArgumentExclusivityAndAliases() async throws {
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
        try await assertEqualAsync(try await run(disjointFields), "10\n20\n")

        // Overlapping prefix `p` and `p.a` with mut -> LP007
        let prefixOverlap = commonDecls + """
        struct Pair { a: Data, b: Data }
        func check(p: local ptr Pair, a: local mut ptr Data) {}
        func main() {
            var p := Pair(a: Data(value: 1), b: Data(value: 2))
            check(p, mut p.a)
        }
        """
        await assertPointerError(prefixOverlap, expectedCode: .LP007)

        // Inferred local alias shares origin -> read-only overlap is allowed
        let inferredAliasOverlap = commonDecls + """
        func useTwo(a: local multiple ptr Data, b: local multiple ptr Data) {}
        func f(d: local multiple ptr Data) {
            let a := d
            useTwo(a, d)
        }
        """
        _ = try await run(inferredAliasOverlap + "\nfunc main() { var x := Data(value: 1); f(x) }")

        // `takes` overlapping with read-only use of same variable -> LP007
        let takesOverlap = commonDecls + """
        func both(takes a: single ptr Data, b: local ptr Data) {}
        func main() {
            var p: single ptr Data := Data(value: 1)
            both(takes p, p)
        }
        """
        await assertPointerError(takesOverlap, expectedCode: .LP007)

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
        try await assertEqualAsync(try await run(distinctPersistentMut), "3\n")
    }

    func testCleanupNestingTemporariesAndResourceBoundaries() async throws {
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
        try await assertEqualAsync(try await run(nestedDeinit), "0\n999\n2\n1\n")

        // Temporary cleaned at end of enclosing statement (Section 9.2 Rule 7)
        let tempCleanup = commonDecls + """
        func touch(r: local ptr Resource) {}
        func main() {
            touch(Resource(id: 88))
            println(99)
        }
        """
        try await assertEqualAsync(try await run(tempCleanup), "88\n99\n")

        // Transitive deinit struct inside wrapper struct behind multiple ptr -> LP013
        let transitiveDeinit = commonDecls + """
        struct Wrapper { r: Resource }
        func main() {
            var w: multiple ptr Wrapper := Wrapper(r: Resource(id: 1))
        }
        """
        await assertPointerError(transitiveDeinit, expectedCode: .LP013)

        // Struct containing `single ptr` field behind multiple ptr -> LP013
        let singleFieldBehindMultiple = commonDecls + """
        struct Holder { p: single ptr Data }
        func main() {
            var m: multiple ptr Holder := Holder(p: Data(value: 1))
        }
        """
        await assertPointerError(singleFieldBehindMultiple, expectedCode: .LP013)

        // Built-in `String` is exempt from LP013
        let stringBehindMultiple = """
        func main() {
            var s: multiple mut ptr String := "hi"
            println(s)
        }
        """
        try await assertEqualAsync(try await run(stringBehindMultiple), "hi\n")

        // `let` mutable pointer variable allows field mutation, rejects rebinding
        let letMutPtrFieldMutation = commonDecls + """
        func main() {
            let p: multiple mut ptr Data := Data(value: 10)
            p.value := 42
            println(p.value)
        }
        """
        try await assertEqualAsync(try await run(letMutPtrFieldMutation), "42\n")

        let letMutPtrRebind = commonDecls + """
        func main() {
            let p: multiple mut ptr Data := Data(value: 10)
            p := Data(value: 20)
        }
        """
        await assertThrowsAsync(try await run(letMutPtrRebind)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotAssignToImmutableVariable("p"))
        }

        // `var` read-only pointer rejects field mutation with LP003
        let varReadOnlyPtrMutation = commonDecls + """
        func main() {
            var p: single ptr Data := Data(value: 10)
            p.value := 20
        }
        """
        await assertPointerError(varReadOnlyPtrMutation, expectedCode: .LP003)

        // Non-copyable wrapper struct copied by value -> LP011
        let transitiveNonCopyable = commonDecls + """
        struct Box { r: Resource }
        func main() {
            var b := Box(r: Resource(id: 1))
            var b2 := b
        }
        """
        await assertPointerError(transitiveNonCopyable, expectedCode: .LP011)
    }

    // MARK: - Section 4.2.6, 4.4.6, 4.5.8, 4.6, 9.1, and Edge Case Regressions

    func testNov24SemanticsAndRegressions() async throws {
        // 1. `self` in init / object deinit / struct deinit: allowed as local[mut]ptr, LP005 on escape
        let selfLocalAllowed = """
        func bump(c: local mut ptr Counter) { c.n := c.n + 1 }
        @sideEffects(IO.Console)
        func inspect(c: local ptr Counter) { println(c.n) }
        @sideEffects(IO.Console)
        object Counter {
            public var n: Int
            public func init(n: Int) {
                self.n := n
                bump(mut self)
            }
            deinit {
                bump(mut self)
                inspect(self)
            }
        }
        func main() {
            var c := Counter(n: 10)
        }
        """
        try await assertEqualAsync(try await run(selfLocalAllowed), "12\n")

        await assertPointerError("""
        object BadInit {
            public let x: Int
            public func init(x: Int) {
                self.x := x
                let leak: single ptr BadInit := self
            }
        }
        func main() {}
        """, expectedCode: .LP005)

        await assertPointerError("""
        var slot: single ptr BadDeinit := BadDeinit(x: 0)
        @sideEffects(State)
        object BadDeinit {
            public let x: Int
            deinit {
                slot := self
            }
        }
        func main() {}
        """, expectedCode: .LP005)

        await assertPointerError("""
        func eat(takes g: single ptr BadSelfDeinitCall) {}
        object BadSelfDeinitCall {
            public let x: Int
            deinit {
                eat(takes self)
            }
        }
        func main() {}
        """, expectedCode: .LP005)

        await assertPointerError("""
        object BadSelfReturn {
            public let x: Int
            deinit {
                func inner() -> Int {
                    return self.x
                }
            }
        }
        func main() {}
        """, expectedCode: .LP005)

        await assertPointerError("""
        struct S {
            x: Int
            deinit {
                func inner() -> Int {
                    return x
                }
            }
        }
        func main() {}
        """, expectedCode: .LP005)

        // 2. Object deinit effect bound enforcement
        let badDeinitEffect = """
        object Silent {
            let id: Int
            deinit { println(self.id) }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(badDeinitEffect))

        let badExplicitDeinitEffect = """
        object Bounded {
            let id: Int
            @sideEffects(IO.Console)
            deinit { println(self.id) }
        }
        func main() {}
        """
        await assertThrowsAsync(try await run(badExplicitDeinitEffect))

        let validExplicitDeinitEffect = """
        @sideEffects(IO.Console)
        object Loud {
            let id: Int
            @sideEffects(IO.Console)
            deinit { println(self.id) }
        }
        func main() {
            let l := Loud(id: 7)
        }
        """
        try await assertEqualAsync(try await run(validExplicitDeinitEffect), "7\n")

        // 3. Generic struct & generic object with deinit
        let genericDeinitOk = """
        struct Tag {
            id: Int
            deinit { println(id) }
        }
        struct GenWrap<T> {
            item: T
            deinit { println(500) }
        }
        @sideEffects(IO.Console)
        object GenObj<T> {
            public let first: T
            public let tag: Tag
            deinit { println(600) }
        }
        func main() {
            let a := GenWrap<Tag>(item: Tag(id: 1))
            let b := GenObj<Int>(first: 42, tag: Tag(id: 2))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(genericDeinitOk), "0\n600\n2\n500\n1\n")

        let genericObjectDeinitBehindMultiple = """
        object GenObj<T> {
            public let val: T
            deinit {}
        }
        func main() {
            var m: multiple ptr GenObj<Int> := GenObj<Int>(val: 1)
        }
        """
        await assertPointerError(genericObjectDeinitBehindMultiple, expectedCode: .LP013)

        // 4. Generic `mut` invariance (§4.5.8)
        let genericMutInvariance = commonDecls + """
        object PtrBox<T> {
            public let ptrField: T
        }
        func takeRO(b: PtrBox<multiple ptr Data>) {}
        func main() {
            var m: multiple mut ptr Data := Data(value: 1)
            let box := PtrBox<multiple mut ptr Data>(ptrField: m)
            takeRO(box)
        }
        """
        await assertThrowsAsync(try await run(genericMutInvariance)) { err in
            guard case .typeMismatch = err as? LilaCompileError else {
                XCTFail("expected typeMismatch for generic mut invariance, got \(err)")
                return
            }
        }

        // 5. Shallow mutability (§4.2.6)
        let shallowMutability = """
        object Counter {
            public var count: Int
            public mutating func inc() { self.count := self.count + 1 }
        }
        struct Holder { c: mut ptr Counter }
        func main() {
            let h := Holder(c: Counter(count: 10))
            h.c.count := 20
            h.c.inc()
            println(h.c.count)
        }
        """
        try await assertEqualAsync(try await run(shallowMutability), "21\n")

        // 6. Local access to field paths (§4.4.6)
        let fieldPathBorrows = commonDecls + """
        struct Inner { v: Int }
        struct Holder { inner: Inner }
        func bumpInner(i: local mut ptr Inner) { i.v := 77 }
        func main() {
            var h := Holder(inner: Inner(v: 1))
            bumpInner(mut h.inner)
            println(h.inner.v)
        }
        """
        try await assertEqualAsync(try await run(fieldPathBorrows), "77\n")

        let readOnlyFieldPathMut = commonDecls + """
        struct Inner { v: Int }
        struct Holder { inner: Inner }
        func bumpInner(i: local mut ptr Inner) { i.v := 77 }
        func main() {
            let h := Holder(inner: Inner(v: 1))
            bumpInner(mut h.inner)
        }
        """
        await assertPointerError(readOnlyFieldPathMut, expectedCode: .LP004)

        // 7. Method call with `mut` marker write-back (with comptime block lowering)
        let methodMutWriteBack = commonDecls + """
        object Mutator {
            public var offset: Int
            public func addInto(target: local mut ptr Data) {
                target.value := target.value + self.offset
            }
        }
        comptime { let dummy := 1 + 2 }
        func main() {
            let m := Mutator(offset: 10)
            var d := Data(value: 32)
            m.addInto(mut d)
            println(d.value)
        }
        """
        try await assertEqualAsync(try await run(methodMutWriteBack), "42\n")

        // 8. Temporary object deinit on method call
        let tempMethodDeinit = """
        @sideEffects(IO.Console)
        object Guard {
            let id: Int
            public func ping() { println(self.id * 10) }
            deinit { println(self.id) }
        }
        func main() {
            Guard(id: 4).ping()
            println(99)
        }
        """
        try await assertEqualAsync(try await run(tempMethodDeinit), "40\n4\n99\n")

        // 9. `let` single ptr can be moved via `takes`, cannot use afterward (LP001)
        let letSingleTakesOk = commonDecls + """
        func eat(takes r: single ptr Resource) {}
        func main() {
            let r: single ptr Resource := Resource(id: 5)
            eat(takes r)
            println(9)
        }
        """
        try await assertEqualAsync(try await run(letSingleTakesOk), "5\n9\n")

        let letSingleUseAfterTakes = commonDecls + """
        func eat(takes r: single ptr Resource) {}
        func main() {
            let r: single ptr Resource := Resource(id: 5)
            eat(takes r)
            println(r.id)
        }
        """
        await assertPointerError(letSingleUseAfterTakes, expectedCode: .LP001)

        // 10. Reassignment cleanup ordering (Section 9.2.4: RHS evaluated BEFORE old value's deinit)
        let reassignOrder = """
        struct Item {
            id: Int
            deinit { println(id) }
        }
        @sideEffects(IO.Console)
        func makeItem(n: Int) -> Item {
            println(n * 100)
            return Item(id: n)
        }
        func main() {
            var p: mut ptr Item := makeItem(1)
            p := makeItem(2)
            println(999)
        }
        """
        try await assertEqualAsync(try await run(reassignOrder), "100\n200\n1\n999\n2\n")
    }
}
