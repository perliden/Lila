import XCTest
@testable import LilaCompiler

final class LilaPointerTests: LilaTestCase {
    private let commonDecls = """
    struct Data { value: Int }

    struct Resource {
        id: Int
        deinit { println(id) }
    }
    """ + "\n"

    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private final class FlagBox: @unchecked Sendable {
        var flag = false
    }

    private func assertPointerError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let didExecute = FlagBox()
        let interpreter = LilaRunner(output: { _ in didExecute.flag = true })
        await assertThrowsAsync(try await interpreter.run(source: source), file: file, line: line) { error in
            guard let compileError = error as? LilaCompileError else {
                XCTFail("expected LilaCompileError, got \(error)", file: file, line: line)
                return
            }
            guard case .pointerError = compileError.kind else {
                XCTFail("expected pointerError, got \(compileError)", file: file, line: line)
                return
            }
        }
        XCTAssertFalse(didExecute.flag, "program with pointerError must not execute", file: file, line: line)
    }

    private func assertSyntaxError(
        _ source: String,
        containing substring: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertThrowsAsync(try await run(source), file: file, line: line) { error in
            guard let syntaxError = error as? LilaSyntaxError else {
                if let parseError = error as? LilaParseError {
                    if let sub = substring {
                        XCTAssertTrue(
                            parseError.message.contains(sub),
                            "expected parse error containing '\(sub)', got '\(parseError.message)'",
                            file: file,
                            line: line
                        )
                    }
                    return
                }
                XCTFail("expected LilaSyntaxError or LilaParseError, got \(error)", file: file, line: line)
                return
            }
            if let sub = substring {
                XCTAssertTrue(
                    syntaxError.message.contains(sub),
                    "expected syntax error containing '\(sub)', got '\(syntaxError.message)'",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertSyntaxOrCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await run(source)
            XCTFail("expected syntax or compile error, but succeeded", file: file, line: line)
        } catch is LilaCompileError {
            return
        } catch is LilaSyntaxError {
            return
        } catch is LilaParseError {
            return
        } catch {
            XCTFail("expected syntax/compile error, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Section 11.1 Accepted Conformance Examples (A1–A19)

    func testA1TemporaryReadOnlyAccessToOrdinaryVariable() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn inspect(d: view Data) { println(d.value) }

        fn main() {
            var x := Data(value: 1)
            inspect(x)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n")
    }

    func testA2TemporaryMutableAccessWithMarker() async throws {
        let src = commonDecls + """
        fn setTo(d: mut Data, v: Int) { d.value := v }

        fn main() {
            var x := Data(value: 1)
            setTo(mut x, 5)
            println(x.value)
        }
        """
        try await assertEqualAsync(try await run(src), "5\n")
    }

    func testA3SinglePtrTransferAndReceiverCleanup() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn consume(take r: single const ptr Resource) { println(100) }

        fn main() {
            var r: single const ptr Resource := Resource(id: 1)
            consume(take r)
            println(200)
        }
        """
        try await assertEqualAsync(try await run(src), "100\n1\n200\n")
    }

    func testA4MultipleConstPtrAliasingReadAndMultipleMutRemoved() async throws {
        let src = commonDecls + """
        fn main() {
            let a: multiple const ptr Data := Data(value: 2)
            let b := a
            println(a.value + b.value)
        }
        """
        try await assertEqualAsync(try await run(src), "4\n")

        await assertPointerError(commonDecls + """
        fn main() {
            var a: multiple mut ptr Data := Data(value: 1)
        }
        """)
    }

    func testA5ViewInferredImmutableAliases() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn show(d: view Data) {
            let a := d
            let b := d
            println(a.value)
            println(b.value)
        }

        fn main() {
            var x := Data(value: 3)
            show(x)
        }
        """
        try await assertEqualAsync(try await run(src), "3\n3\n")
    }

    func testA6PassingLocalAccessOnward() async throws {
        let src = commonDecls + """
        fn inner(d: mut Data) { d.value := 9 }
        fn outer(d: mut Data) { inner(mut d) }

        fn main() {
            var x := Data(value: 0)
            outer(mut x)
            println(x.value)
        }
        """
        try await assertEqualAsync(try await run(src), "9\n")
    }

    func testA7SameSourceTwiceReadOnly() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn compare(a: view Data, b: view Data) { println(a.value) }

        fn main() {
            var x := Data(value: 4)
            compare(x, x)
        }
        """
        try await assertEqualAsync(try await run(src), "4\n")
    }

    func testA8ReassigningAfterTakesWithCleanupOrder() async throws {
        let src = commonDecls + """
        fn eat(take r: single mut ptr Resource) { }

        fn main() {
            var r: single mut ptr Resource := Resource(id: 1)
            eat(take r)
            r := Resource(id: 2)
            println(300)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n300\n2\n")
    }

    func testA9ReverseOrderCleanupAtScopeEnd() async throws {
        let src = commonDecls + """
        fn main() {
            var a: single const ptr Resource := Resource(id: 1)
            var b: single const ptr Resource := Resource(id: 2)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n2\n1\n")
    }

    func testA10ReassignmentCleansOldObjectAtAssignment() async throws {
        let src = commonDecls + """
        fn main() {
            var r: single mut ptr Resource := Resource(id: 1)
            r := Resource(id: 2)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n0\n2\n")
    }

    func testA11SharedConstPointerPassedAsView() async throws {
        let src = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn readIt(d: view Data) { println(d.value) }

        fn main() {
            let m: multiple const ptr Data := Data(value: 6)
            readIt(m)
        }
        """
        try await assertEqualAsync(try await run(src), "6\n")
    }

    func testA12ReturningSinglePtrTransfersResponsibility() async throws {
        let src = commonDecls + """
        fn make() -> single const ptr Resource {
            var r: single const ptr Resource := Resource(id: 7)
            return take r
        }

        fn main() {
            var r := make()
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n7\n")
    }

    func testA13FreezeConversionSingleMutToMultipleConst() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single mut ptr Data := Data(value: 1)
            p.value := 2
            var m: multiple const ptr Data := take p
            println(m.value)
        }
        """
        try await assertEqualAsync(try await run(src), "2\n")
    }

    func testA14DroppingMutabilityOnSinglePointer() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single mut ptr Data := Data(value: 1)
            p.value := 5
            var q: single const ptr Data := take p
            println(q.value)
        }
        """
        try await assertEqualAsync(try await run(src), "5\n")
    }

    func testA15OmittedModifiersRejectedEverywhere() async throws {
        for badDecl in [
            "struct Data { value: Int }\nfn f(p: ptr Data) {}\nfn main() {}",
            "struct Data { value: Int }\nfn f(p: mut ptr Data) {}\nfn main() {}",
            "struct Data { value: Int }\nfn f(p: const ptr Data) {}\nfn main() {}",
            "struct Data { value: Int }\nfn f(p: single ptr Data) {}\nfn main() {}",
            "struct Data { value: Int }\nfn f(p: multiple ptr Data) {}\nfn main() {}",
            "struct Data { value: Int }\nfn f(p: sync ptr Data) {}\nfn main() {}",
        ] {
            await assertSyntaxError(badDecl)
        }
    }

    func testA16TemporaryPassedToTakeParameterWithoutMarker() async throws {
        let src = commonDecls + """
        fn eat(take r: single const ptr Resource) { }

        fn main() {
            eat(Resource(id: 1))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "1\n0\n")
    }

    func testA17SingleConstConvertedToMultipleConstThenShared() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 3)
            let m: multiple const ptr Data := take p
            let n := m
            println(n.value)
        }
        """
        try await assertEqualAsync(try await run(src), "3\n")
    }

    func testA18DeinitOnAnObject() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        fn main() {
            var g: single const ptr Guard := Guard(id: 1)
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n1\n")
    }

    func testA19CleanupOrderOwnDeinitFirstThenFieldsReverseOrder() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        struct Pair {
            a: Guard
            b: Guard
        }

        fn main() {
            var p: single const ptr Pair := Pair(a: Guard(id: 1), b: Guard(id: 2))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(src), "0\n2\n1\n")
    }

    // MARK: - Section 11.2 Rejected Conformance Examples (R1–R32)

    func testR1UseAfterTakes() async throws {
        let src = commonDecls + """
        fn eat(take r: single const ptr Resource) { }
        fn main() {
            var r: single const ptr Resource := Resource(id: 1)
            eat(take r)
            println(r.id)
        }
        """
        await assertPointerError(src)
    }

    func testR2CopyingSinglePtr() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 1)
            var q := p
        }
        """
        await assertPointerError(src)
    }

    func testR3WriteThroughReadOnlyAccess() async throws {
        let src = commonDecls + """
        fn f(d: view Data) { d.value := 1 }
        """
        await assertPointerError(src)
    }

    func testR4MutableAccessFromReadOnlySource() async throws {
        let src = commonDecls + """
        fn setTo(d: mut Data) { d.value := 1 }
        fn main() {
            let x := Data(value: 1)
            setTo(mut x)
        }
        """
        await assertPointerError(src)
    }

    func testR5LocalAccessEscapingThroughPersistentResult() async throws {
        let src = commonDecls + """
        fn f(d: view Data) -> multiple const ptr Data { return d }
        """
        await assertPointerError(src)
    }

    func testR6LocalAccessStoredPersistently() async throws {
        let src = commonDecls + """
        fn f(d: view Data) {
            var g: multiple const ptr Data := d
        }
        """
        await assertPointerError(src)
    }

    func testR7LocalPtrSyntaxRemoved() async throws {
        let src = commonDecls + """
        fn f(d: local multiple mut ptr Data) { }
        """
        await assertSyntaxOrCompileError(src)
    }

    func testR8ConflictingArguments() async throws {
        let src1 = commonDecls + """
        fn two(a: view Data, b: mut Data) { }
        fn main() {
            var x := Data(value: 1)
            two(x, mut x)
        }
        """
        await assertPointerError(src1)

        let src2 = commonDecls + """
        fn swap(a: mut Data, b: mut Data) { }
        fn main() {
            var x := Data(value: 1)
            swap(mut x, mut x)
        }
        """
        await assertPointerError(src2)
    }

    func testR9LocalAliasReassignedToInnerScopeOrRemovedSyntax() async throws {
        let badLegacy = commonDecls + """
        fn f(d: local multiple ptr Data) {}
        """
        await assertSyntaxOrCompileError(badLegacy)

        let src = commonDecls + """
        fn make() -> Data { return Data(value: 2) }
        fn f(d: view Data) {
            var a: view Data := d
            {
                let inner := make()
                a := inner
            }
            println(a.value)
        }
        fn main() {}
        """
        await assertPointerError(src)
    }

    func testR10LocalAccessInResultType() async throws {
        let src = commonDecls + """
        fn f(d: view Data) -> view Data { return d }
        """
        await assertPointerError(src)
    }

    func testR11SinglePtrParameterWithoutTakes() async throws {
        await assertPointerError(commonDecls + "fn f(p: single const ptr Data) { }")
        await assertSyntaxError(commonDecls + "fn g(p: ptr Data) { }")
    }

    func testR12TakesOnOrdinaryValue() async throws {
        let src = commonDecls + """
        fn eat(take r: single const ptr Data) { }
        fn main() {
            var x := Data(value: 1)
            eat(take x)
        }
        """
        await assertPointerError(src)
    }

    func testR13CopyingNonCopyableValue() async throws {
        let src = commonDecls + """
        fn main() {
            var r := Resource(id: 1)
            var r2 := r
        }
        """
        await assertPointerError(src)
    }

    func testR14PersistentPointerFromExistingVariable() async throws {
        let src = commonDecls + """
        fn main() {
            var x := Data(value: 1)
            var p: multiple const ptr Data := x
        }
        """
        await assertPointerError(src)
    }

    func testR15CallSiteMarkerMismatch() async throws {
        let src1 = commonDecls + """
        fn modify(d: mut Data) { }
        fn main() {
            var x := Data(value: 1)
            modify(x)
        }
        """
        await assertPointerError(src1)

        let src2 = commonDecls + """
        fn inspect(d: view Data) { }
        fn main() {
            var x := Data(value: 1)
            inspect(mut x)
        }
        """
        await assertPointerError(src2)
    }

    func testR16SingleToMultipleWithoutTakes() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 1)
            var m: multiple const ptr Data := p
        }
        """
        await assertPointerError(src)
    }

    func testR17ResourceTypeBehindMultiplePtr() async throws {
        let src = commonDecls + """
        fn main() {
            var m: multiple const ptr Resource := Resource(id: 1)
        }
        """
        await assertPointerError(src)
    }

    func testR18TakesInLoopWithoutReassignment() async throws {
        let src = commonDecls + """
        fn eat(take r: single const ptr Resource) { }
        fn main() {
            var r: single const ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(take r)
                i := i + 1
            }
        }
        """
        await assertPointerError(src)
    }

    func testR19ModifierOrderSyntaxError() async throws {
        let src = commonDecls + """
        fn f(d: mut single ptr Data) { }
        """
        await assertSyntaxError(src)
    }

    func testR20MutationOfIteratedPath() async throws {
        // Mutating argument while iterating over `mut Array<Int>` rejected
        let src1 = """
        open std.collections
        fn mutate(a: mut Array<Int>) { a.add(9) }
        fn f(items: mut Array<Int>) {
            for x in items {
                mutate(mut items)
            }
        }
        fn main() {}
        """
        await assertPointerError(src1)

        // Mutating method call directly on iterated collection rejected
        let src2 = """
        open std.collections
        fn f(items: mut Array<Int>) {
            for x in items {
                items.add(9)
            }
        }
        fn main() {}
        """
        await assertPointerError(src2)

        // Read-only iteration over view, single, and multiple const pointers to Array<Int> succeeds
        let srcReadOnly = """
        open std.collections
        fn sumLocal(items: view Array<Int>) -> Int {
            var total := 0
            for x in items { total := total + x }
            return total
        }
        fn main() {
            var a: single mut ptr Array<Int> := [1, 2, 3]
            var s := 0
            for x in a { s := s + x }
            let m: multiple const ptr Array<Int> := take a
            var ms := 0
            for x in m { ms := ms + x }
            println(sumLocal(m))
            println(s)
            println(ms)
        }
        """
        try await assertEqualAsync(try await run(srcReadOnly), "6\n6\n6\n")
    }

    func testR21MultipleMutPtrRemovedEverywhere() async throws {
        let src = commonDecls + """
        fn main() {
            var m: multiple mut ptr Data := Data(value: 1)
        }
        """
        await assertPointerError(src)
    }

    func testR22ConversionAddingMutability() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 1)
            var m: single mut ptr Data := take p
        }
        """
        await assertPointerError(src)
    }

    func testR23MultipleToSingle() async throws {
        let src = commonDecls + """
        fn main() {
            var m: multiple const ptr Data := Data(value: 1)
            var s: single const ptr Data := m
        }
        """
        await assertPointerError(src)
    }

    func testR24FreezingResourceType() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Resource := Resource(id: 1)
            var m: multiple const ptr Resource := take p
        }
        """
        await assertPointerError(src)
    }

    func testR25TakesOfAField() async throws {
        let src = commonDecls + """
        struct Holder { d: single const ptr Data }
        fn eat(take d: single const ptr Data) { }
        fn f(h: mut Holder) { eat(take h.d) }
        """
        await assertPointerError(src)
    }

    func testR26TakesMarkerOnTemporary() async throws {
        let src = commonDecls + """
        fn eat(take r: single const ptr Resource) { }
        fn main() {
            eat(take Resource(id: 1))
        }
        """
        await assertPointerError(src)
    }

    func testR27OldTakesPositionInParameter() async throws {
        let src = commonDecls + """
        fn eat(r: take single const ptr Resource) { }
        """
        await assertSyntaxOrCompileError(src)
    }

    func testR28ThawingReadOnlySinglePointer() async throws {
        let src = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 1)
            var q: single mut ptr Data := take p
        }
        """
        await assertPointerError(src)
    }

    func testR29CopyingObjectWithDeinit() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        fn main() {
            var g := Guard(id: 1)
            var h := g
        }
        """
        await assertPointerError(src)
    }

    func testR30ObjectWithDeinitBehindMultiplePtr() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        fn main() {
            var m: multiple const ptr Guard := Guard(id: 1)
        }
        """
        await assertPointerError(src)
    }

    func testR31StructContainingObjectWithDeinitBehindMultiplePtr() async throws {
        let src = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            deinit { println(self.id) }
        }

        struct Holder { g: Guard }

        fn main() {
            var m: multiple const ptr Holder := Holder(g: Guard(id: 1))
        }
        """
        await assertPointerError(src)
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
        // Legacy `local ... ptr` forms are rejected
        await assertSyntaxOrCompileError(commonDecls + "fn f(d: local ptr Data) { }")
        await assertSyntaxOrCompileError(commonDecls + "fn f(d: local mut multiple ptr Data) { }")
        // `take multiple const ptr` rejected
        await assertPointerError(commonDecls + "fn f(take d: multiple const ptr Data) { }")
        // `take view` rejected
        await assertPointerError(commonDecls + "fn f(take d: view Data) { }")
        // `take` on non-pointer rejected
        await assertPointerError(commonDecls + "fn f(take d: Data) { }")
        // Local field rejected in non-local struct
        await assertPointerError(commonDecls + "struct Bad { p: view Data }\nfn main() {}")
        // Pointer-to-pointer rejected
        await assertPointerError(commonDecls + "fn main() { var p: single const ptr multiple const ptr Data := Data(value: 1) }")
        // Partial move (`take` on a field of non-Optional) rejected
        await assertPointerError(commonDecls + """
        struct Box { p: single const ptr Data }
        fn eat(take p: single const ptr Data) {}
        fn main() {
            var b := Box(p: Data(value: 1))
            eat(take b.p)
        }
        """)
        // `mut` on parameter vs invalid order
        await assertSyntaxError(commonDecls + "fn f(d: mut const ptr Data) {}")

        // Type aliases to explicit V2 pointer types
        let aliasPtrs = commonDecls + """
        alias OwnData = single const ptr Data
        alias SharedRO = multiple const ptr Data
        fn readAlias(take d: OwnData) -> Int { return d.value }
        fn main() {
            var o: OwnData := Data(value: 12)
            let m: SharedRO := Data(value: 30)
            println(readAlias(take o) + m.value)
        }
        """
        try await assertEqualAsync(try await run(aliasPtrs), "42\n")

        // Invalid deinit modifiers / forms
        await assertSyntaxError("object B { public deinit {} }")
        await assertSyntaxError("object B { private deinit {} }")
        await assertSyntaxError("object B { isolated deinit {} }")
        await assertSyntaxError("object B { mutating deinit {} }")
        await assertSyntaxError("object B { @sideEffects(Pure) deinit {} }")
        await assertSyntaxError("object B { fn deinit() {} }")
        await assertSyntaxError("object B { deinit -> Int { return 0 } }")
        await assertSyntaxError("object B { deinit {} deinit {} }")
        await assertSyntaxError("struct S { mutating deinit {} }")
        await assertSyntaxError("struct S { public deinit {} }")
        await assertSyntaxError("struct S { @sideEffects(Pure) deinit {} }")
        await assertSyntaxError("struct S { deinit -> Int { return 0 } }")
        await assertSyntaxError("fn main() { deinit {} }")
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
            CallerSource(name: "singleConstPtr", setup: "var s: single const ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "singleMutPtr", setup: "var s: single mut ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "multipleConstPtr", setup: "var s: multiple const ptr Data := Data(value: 10)", expr: "s", inLocalParam: nil),
            CallerSource(name: "viewPtr", setup: "", expr: "s", inLocalParam: "s: view Data"),
            CallerSource(name: "mutPtr", setup: "", expr: "s", inLocalParam: "s: mut Data"),
        ]

        let targets: [TargetParam] = [
            TargetParam(name: "viewPtr", paramDecl: "p: view Data", marker: ""),
            TargetParam(name: "mutPtr", paramDecl: "p: mut Data", marker: "mut "),
            TargetParam(name: "multipleConstPtr", paramDecl: "p: multiple const ptr Data", marker: ""),
            TargetParam(name: "takeSingleConstPtr", paramDecl: "take p: single const ptr Data", marker: "take "),
            TargetParam(name: "takeSingleMutPtr", paramDecl: "take p: single mut ptr Data", marker: "take "),
            TargetParam(name: "byValue", paramDecl: "p: Data", marker: ""),
        ]

        // V2 conversion matrix: false = accepted, true = rejected with pointerError
        let expectedError: [String: [String: Bool]] = [
            "ordinaryVar": [
                "viewPtr": false, "mutPtr": false,
                "multipleConstPtr": true,
                "takeSingleConstPtr": true, "takeSingleMutPtr": true, "byValue": false,
            ],
            "ordinaryLet": [
                "viewPtr": false, "mutPtr": true,
                "multipleConstPtr": true,
                "takeSingleConstPtr": true, "takeSingleMutPtr": true, "byValue": false,
            ],
            "singleConstPtr": [
                "viewPtr": false, "mutPtr": true,
                "multipleConstPtr": true,
                "takeSingleConstPtr": false, "takeSingleMutPtr": true, "byValue": true,
            ],
            "singleMutPtr": [
                "viewPtr": false, "mutPtr": false,
                "multipleConstPtr": true,
                "takeSingleConstPtr": false, "takeSingleMutPtr": false, "byValue": true,
            ],
            "multipleConstPtr": [
                "viewPtr": false, "mutPtr": true,
                "multipleConstPtr": false,
                "takeSingleConstPtr": true, "takeSingleMutPtr": true, "byValue": true,
            ],
            "viewPtr": [
                "viewPtr": false, "mutPtr": true,
                "multipleConstPtr": true,
                "takeSingleConstPtr": true, "takeSingleMutPtr": true, "byValue": true,
            ],
            "mutPtr": [
                "viewPtr": false, "mutPtr": false,
                "multipleConstPtr": true,
                "takeSingleConstPtr": true, "takeSingleMutPtr": true, "byValue": true,
            ],
        ]

        for src in sources {
            for tgt in targets {
                let callerBody: String
                if let localParam = src.inLocalParam {
                    callerBody = """
                    fn caller(\(localParam)) {
                        target(\(tgt.marker)\(src.expr))
                    }
                    fn main() {}
                    """
                } else {
                    callerBody = """
                    fn main() {
                        \(src.setup)
                        target(\(tgt.marker)\(src.expr))
                    }
                    """
                }
                let program = commonDecls + """
                fn target(\(tgt.paramDecl)) {}
                \(callerBody)
                """
                if expectedError[src.name]![tgt.name]! {
                    await assertPointerError(program)
                } else {
                    _ = try await run(program)
                }
            }
        }

        // Temporary (rvalue) expressions in V2
        _ = try await run(commonDecls + "fn f(p: view Data) {}\nfn main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "fn f(p: multiple const ptr Data) {}\nfn main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "fn f(take p: single const ptr Data) {}\nfn main() { f(Data(value: 1)) }")
        _ = try await run(commonDecls + "fn f(take p: single mut ptr Data) {}\nfn main() { f(Data(value: 1)) }")
        await assertPointerError(commonDecls + "fn f(p: mut Data) {}\nfn main() { f(mut Data(value: 1)) }")
        await assertPointerError(commonDecls + "fn f(take p: single const ptr Data) {}\nfn main() { f(take Data(value: 1)) }")
        await assertPointerError(commonDecls + "fn f(p: multiple const ptr Resource) {}\nfn main() { f(Resource(id: 1)) }")
    }

    // MARK: - V2 Matrix (Declarations, Assignments & Returns)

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
            SourceSpec(name: "takeSingleConst", setup: "var s: single const ptr Data := Data(value: 10)", expr: "take s", isLocalParam: nil),
            SourceSpec(name: "takeSingleMut", setup: "var s: single mut ptr Data := Data(value: 10)", expr: "take s", isLocalParam: nil),
            SourceSpec(name: "multipleConst", setup: "var s: multiple const ptr Data := Data(value: 10)", expr: "s", isLocalParam: nil),
            SourceSpec(name: "view", setup: "", expr: "s", isLocalParam: "s: view Data"),
        ]

        let dests: [DestSpec] = [
            DestSpec(name: "singleConst", typeName: "single const ptr Data", initExpr: "Data(value: 0)"),
            DestSpec(name: "singleMut", typeName: "single mut ptr Data", initExpr: "Data(value: 0)"),
            DestSpec(name: "multipleConst", typeName: "multiple const ptr Data", initExpr: "Data(value: 0)"),
        ]

        let expectedError: [String: [String: Bool]] = [
            "fresh": ["singleConst": false, "singleMut": false, "multipleConst": false],
            "takeSingleConst": ["singleConst": false, "singleMut": true, "multipleConst": false],
            "takeSingleMut": ["singleConst": false, "singleMut": false, "multipleConst": false],
            "multipleConst": ["singleConst": true, "singleMut": true, "multipleConst": false],
            "view": ["singleConst": true, "singleMut": true, "multipleConst": true],
        ]

        for src in sources {
            for dst in dests {
                let declProg: String
                let assignProg: String
                let retProg: String
                if let param = src.isLocalParam {
                    declProg = commonDecls + "fn f(\(param)) { var d: \(dst.typeName) := \(src.expr) }\nfn main() {}"
                    assignProg = commonDecls + "fn f(\(param)) { var d: \(dst.typeName) := \(dst.initExpr)\nd := \(src.expr) }\nfn main() {}"
                    retProg = commonDecls + "fn f(\(param)) -> \(dst.typeName) { return \(src.expr) }\nfn main() {}"
                } else {
                    declProg = commonDecls + "fn main() {\n\(src.setup)\nvar d: \(dst.typeName) := \(src.expr)\n}"
                    assignProg = commonDecls + "fn main() {\n\(src.setup)\nvar d: \(dst.typeName) := \(dst.initExpr)\nd := \(src.expr)\n}"
                    retProg = commonDecls + "fn make() -> \(dst.typeName) {\n\(src.setup)\nreturn \(src.expr)\n}\nfn main() { var r := make() }"
                }
                for prog in [declProg, assignProg, retProg] {
                    if expectedError[src.name]![dst.name]! {
                        await assertPointerError(prog)
                    } else {
                        _ = try await run(prog)
                    }
                }
            }
        }

        // Verify narrowing & freeze preserve runtime semantics and dropped mutability is enforced
        let dropMutAndWrite = commonDecls + """
        fn main() {
            var p: single mut ptr Data := Data(value: 1)
            var q: single const ptr Data := take p
            q.value := 2
        }
        """
        await assertPointerError(dropMutAndWrite)

        let implicitReturnFreeze = commonDecls + """
        fn freezeIt(take p: single mut ptr Data) -> multiple const ptr Data {
            return take p
        }
        fn main() {
            var s: single mut ptr Data := Data(value: 14)
            let m := freezeIt(take s)
            println(m.value)
        }
        """
        try await assertEqualAsync(try await run(implicitReturnFreeze), "14\n")
    }

    // MARK: - Control Flow, Exclusivity, Cleanup, and Resource Boundaries

    func testControlFlowMoves() async throws {
        // Move on one branch -> moved after join
        let oneBranchMove = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            var r: single const ptr Resource := Resource(id: 1)
            if true {
                eat(take r)
            }
            println(r.id)
        }
        """
        await assertPointerError(oneBranchMove)

        // Move on one branch + reassignment on both paths -> OK
        let bothReassigned = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            var r: single mut ptr Resource := Resource(id: 1)
            if true {
                eat(take r)
                r := Resource(id: 2)
            } else {
                eat(take r)
                r := Resource(id: 3)
            }
            println(r.id)
        }
        """
        try await assertEqualAsync(try await run(bothReassigned), "1\n2\n2\n")

        // Move inside early-return branch -> still alive after `if`!
        let earlyReturnMove = commonDecls + """
        @sideEffects(IO.Console, Blocking)
        fn eat(take r: single const ptr Resource) {}
        @sideEffects(IO.Console, Blocking)
        fn test(flag: Bool) {
            var r: single const ptr Resource := Resource(id: 10)
            if flag {
                eat(take r)
                return
            }
            println(r.id)
        }
        fn main() { test(false) }
        """
        try await assertEqualAsync(try await run(earlyReturnMove), "10\n10\n")

        // Loop move WITH reassignment before end of loop body -> OK!
        let loopReassigned = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            var r: single mut ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(take r)
                r := Resource(id: i + 2)
                i := i + 1
            }
            println(99)
        }
        """
        try await assertEqualAsync(try await run(loopReassigned), "1\n2\n99\n3\n")

        // Loop move before `continue` without reassignment rejected
        let loopContinueMoved = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            var r: single mut ptr Resource := Resource(id: 1)
            var i := 0
            while i < 2 {
                eat(take r)
                i := i + 1
                if i == 1 { continue }
                r := Resource(id: 2)
            }
        }
        """
        await assertPointerError(loopContinueMoved)
    }

    func testArgumentExclusivityAndAliases() async throws {
        // Distinct fields do not overlap (allowed!)
        let disjointFields = commonDecls + """
        struct Pair { a: Data, b: Data }
        fn bump(x: mut Data, y: mut Data) {
            x.value := 10
            y.value := 20
        }
        fn main() {
            var p := Pair(a: Data(value: 1), b: Data(value: 2))
            bump(mut p.a, mut p.b)
            println(p.a.value)
            println(p.b.value)
        }
        """
        try await assertEqualAsync(try await run(disjointFields), "10\n20\n")

        // Overlapping prefix `p` and `p.a` with mut rejected
        let prefixOverlap = commonDecls + """
        struct Pair { a: Data, b: Data }
        fn check(p: view Pair, a: mut Data) {}
        fn main() {
            var p := Pair(a: Data(value: 1), b: Data(value: 2))
            check(p, mut p.a)
        }
        """
        await assertPointerError(prefixOverlap)

        // Inferred local view alias shares origin -> read-only overlap is allowed
        let inferredAliasOverlap = commonDecls + """
        fn useTwo(a: view Data, b: view Data) {}
        fn f(d: view Data) {
            let a := d
            useTwo(a, d)
        }
        """
        _ = try await run(inferredAliasOverlap + "\nfn main() { var x := Data(value: 1); f(x) }")

        // `take` overlapping with read-only use of same variable rejected
        let takesOverlap = commonDecls + """
        fn both(take a: single const ptr Data, b: view Data) {}
        fn main() {
            var p: single const ptr Data := Data(value: 1)
            both(take p, p)
        }
        """
        await assertPointerError(takesOverlap)

        // Distinct single mut ptrs can both be passed mutably
        let distinctPersistentMut = commonDecls + """
        fn bumpBoth(a: mut Data, b: mut Data) {
            a.value := a.value + 1
            b.value := b.value + 1
        }
        fn main() {
            var a: single mut ptr Data := Data(value: 1)
            var b: single mut ptr Data := Data(value: 10)
            bumpBoth(mut a, mut b)
            println(a.value + b.value)
        }
        """
        try await assertEqualAsync(try await run(distinctPersistentMut), "13\n")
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
        fn main() {
            var o: single const ptr Outer := Outer(first: Inner(id: 1), second: Inner(id: 2))
            println(0)
        }
        """
        try await assertEqualAsync(try await run(nestedDeinit), "0\n999\n2\n1\n")

        // Temporary cleaned at end of enclosing statement
        let tempCleanup = commonDecls + """
        fn touch(r: view Resource) {}
        fn main() {
            touch(Resource(id: 88))
            println(99)
        }
        """
        try await assertEqualAsync(try await run(tempCleanup), "88\n99\n")

        // Transitive deinit struct inside wrapper struct behind multiple const ptr rejected
        let transitiveDeinit = commonDecls + """
        struct Wrapper { r: Resource }
        fn main() {
            var w: multiple const ptr Wrapper := Wrapper(r: Resource(id: 1))
        }
        """
        await assertPointerError(transitiveDeinit)

        // Struct containing `single mut ptr` field behind multiple const ptr rejected
        let singleMutFieldBehindMultiple = commonDecls + """
        struct Holder { p: single mut ptr Data }
        fn main() {
            var m: multiple const ptr Holder := Holder(p: Data(value: 1))
        }
        """
        await assertPointerError(singleMutFieldBehindMultiple)

        // Built-in `String` is Frozen and allowed behind multiple const ptr
        let stringBehindMultiple = """
        fn main() {
            let s: multiple const ptr String := "hi"
            println(s)
        }
        """
        try await assertEqualAsync(try await run(stringBehindMultiple), "hi\n")

        // `let` single mut ptr variable allows field mutation, rejects rebinding
        let letMutPtrFieldMutation = commonDecls + """
        fn main() {
            let p: single mut ptr Data := Data(value: 10)
            p.value := 42
            println(p.value)
        }
        """
        try await assertEqualAsync(try await run(letMutPtrFieldMutation), "42\n")

        let letMutPtrRebind = commonDecls + """
        fn main() {
            let p: single mut ptr Data := Data(value: 10)
            p := Data(value: 20)
        }
        """
        await assertThrowsAsync(try await run(letMutPtrRebind)) { err in
            XCTAssertEqual(err as? LilaCompileError, .cannotAssignToImmutableVariable("p"))
        }

        // `var` read-only pointer rejects field mutation
        let varReadOnlyPtrMutation = commonDecls + """
        fn main() {
            var p: single const ptr Data := Data(value: 10)
            p.value := 20
        }
        """
        await assertPointerError(varReadOnlyPtrMutation)

        // Non-copyable wrapper struct copied by value rejected
        let transitiveNonCopyable = commonDecls + """
        struct Box { r: Resource }
        fn main() {
            var b := Box(r: Resource(id: 1))
            var b2 := b
        }
        """
        await assertPointerError(transitiveNonCopyable)
    }

    // MARK: - V2 Semantics and Edge Case Regressions

    func testNov24SemanticsAndRegressions() async throws {
        // 1. `self` in init / object deinit / struct deinit: allowed as mut/view, error on escape
        let selfLocalAllowed = """
        @sideEffects(Contained)
        fn bump(c: mut Counter) { c.n := c.n + 1 }
        @sideEffects(IO.Console, Blocking)
        fn inspect(c: view Counter) { println(c.n) }
        @sideEffects(IO.Console, Blocking)
        object Counter {
            public var n: Int
            public fn init(n: Int) {
                self.n := n
                bump(mut self)
            }
            deinit {
                bump(mut self)
                inspect(self)
            }
        }
        fn main() {
            var c := Counter(n: 10)
        }
        """
        try await assertEqualAsync(try await run(selfLocalAllowed), "12\n")

        await assertPointerError("""
        object BadInit {
            public let x: Int
            public fn init(x: Int) {
                self.x := x
                let leak: single const ptr BadInit := self
            }
        }
        fn main() {}
        """)

        await assertPointerError("""
        var slot: single const ptr BadDeinit := BadDeinit(x: 0)
        @sideEffects(Globals)
        object BadDeinit {
            public let x: Int
            deinit {
                slot := self
            }
        }
        fn main() {}
        """)

        await assertPointerError("""
        fn eat(take g: single const ptr BadSelfDeinitCall) {}
        object BadSelfDeinitCall {
            public let x: Int
            deinit {
                eat(take self)
            }
        }
        fn main() {}
        """)

        await assertPointerError("""
        object BadSelfReturn {
            public let x: Int
            deinit {
                fn inner() -> Int {
                    return self.x
                }
            }
        }
        fn main() {}
        """)

        await assertPointerError("""
        struct S {
            x: Int
            deinit {
                fn inner() -> Int {
                    return x
                }
            }
        }
        fn main() {}
        """)

        // 2. Object deinit effect bound enforcement
        let badDeinitEffect = """
        @sideEffects(Contained)
        object Silent {
            let id: Int
            deinit { println(self.id) }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(badDeinitEffect)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .sideEffectNotPermitted = typedErr.kind else {
                XCTFail("Expected sideEffectNotPermitted, got \(err)")
                return
            }
        }

        let badExplicitDeinitEffect = """
        @sideEffects(Contained)
        object Bounded {
            let id: Int
            @sideEffects(IO.Console, Blocking)
            deinit { println(self.id) }
        }
        fn main() {}
        """
        await assertThrowsAsync(try await run(badExplicitDeinitEffect)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .methodExceedsObjectEffects(let object, let member, _, _) = typedErr.kind else {
                XCTFail("Expected methodExceedsObjectEffects, got \(err)")
                return
            }
            XCTAssertEqual(object, "Bounded")
            XCTAssertEqual(member, "deinit")
        }

        let validExplicitDeinitEffect = """
        @sideEffects(IO.Console, Blocking)
        object Loud {
            let id: Int
            @sideEffects(IO.Console, Blocking)
            deinit { println(self.id) }
        }
        fn main() {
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
        @sideEffects(IO.Console, Blocking)
        object GenObj<T> {
            public let first: T
            public let tag: Tag
            deinit { println(600) }
        }
        fn main() {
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
        fn main() {
            var m: multiple const ptr GenObj<Int> := GenObj<Int>(val: 1)
        }
        """
        await assertPointerError(genericObjectDeinitBehindMultiple)

        // 4. Generic `mut` invariance
        let genericMutInvariance = commonDecls + """
        object PtrBox<T> {
            public let ptrField: T
        }
        fn takeRO(b: PtrBox<single const ptr Data>) {}
        fn main() {
            var m: single mut ptr Data := Data(value: 1)
            let box := PtrBox<single mut ptr Data>(ptrField: take m)
            takeRO(box)
        }
        """
        await assertThrowsAsync(try await run(genericMutInvariance)) { err in
            guard let typedErr = err as? LilaCompileError,
                  case .typeMismatch = typedErr.kind else {
                XCTFail("expected typeMismatch for generic mut invariance, got \(err)")
                return
            }
        }

        // 5. Mutability on direct `let p: single mut ptr`
        let shallowMutability = """
        object Counter {
            public var count: Int
            public mutating fn inc() { self.count := self.count + 1 }
        }
        fn main() {
            let p: single mut ptr Counter := Counter(count: 10)
            p.count := 20
            p.inc()
            println(p.count)
        }
        """
        try await assertEqualAsync(try await run(shallowMutability), "21\n")

        // 6. Borrow access to field paths
        let fieldPathBorrows = commonDecls + """
        struct Inner { v: Int }
        struct Holder { inner: Inner }
        fn bumpInner(i: mut Inner) { i.v := 77 }
        fn main() {
            var h := Holder(inner: Inner(v: 1))
            bumpInner(mut h.inner)
            println(h.inner.v)
        }
        """
        try await assertEqualAsync(try await run(fieldPathBorrows), "77\n")

        let readOnlyFieldPathMut = commonDecls + """
        struct Inner { v: Int }
        struct Holder { inner: Inner }
        fn bumpInner(i: mut Inner) { i.v := 77 }
        fn main() {
            let h := Holder(inner: Inner(v: 1))
            bumpInner(mut h.inner)
        }
        """
        await assertPointerError(readOnlyFieldPathMut)

        // 7. Method call with `mut` marker write-back (with comptime block lowering)
        let methodMutWriteBack = commonDecls + """
        object Mutator {
            public var offset: Int
            public fn addInto(target: mut Data) {
                target.value := target.value + self.offset
            }
        }
        comptime { let dummy := 1 + 2 }
        fn main() {
            let m := Mutator(offset: 10)
            var d := Data(value: 32)
            m.addInto(mut d)
            println(d.value)
        }
        """
        try await assertEqualAsync(try await run(methodMutWriteBack), "42\n")

        // 8. Temporary object deinit on method call
        let tempMethodDeinit = """
        @sideEffects(IO.Console, Blocking)
        object Guard {
            let id: Int
            public fn ping() { println(self.id * 10) }
            deinit { println(self.id) }
        }
        fn main() {
            Guard(id: 4).ping()
            println(99)
        }
        """
        try await assertEqualAsync(try await run(tempMethodDeinit), "40\n4\n99\n")

        // 9. `let` single const ptr can be moved via `take`, cannot use afterward
        let letSingleTakesOk = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            let r: single const ptr Resource := Resource(id: 5)
            eat(take r)
            println(9)
        }
        """
        try await assertEqualAsync(try await run(letSingleTakesOk), "5\n9\n")

        let letSingleUseAfterTakes = commonDecls + """
        fn eat(take r: single const ptr Resource) {}
        fn main() {
            let r: single const ptr Resource := Resource(id: 5)
            eat(take r)
            println(r.id)
        }
        """
        await assertPointerError(letSingleUseAfterTakes)

        // 10. Reassignment cleanup ordering (RHS evaluated BEFORE old value's deinit)
        let reassignOrder = """
        struct Item {
            id: Int
            deinit { println(id) }
        }
        @sideEffects(IO.Console, Blocking)
        fn makeItem(n: Int) -> Item {
            println(n * 100)
            return Item(id: n)
        }
        fn main() {
            var p: single mut ptr Item := makeItem(1)
            p := makeItem(2)
            println(999)
        }
        """
        try await assertEqualAsync(try await run(reassignOrder), "100\n200\n1\n999\n2\n")
    }
}
