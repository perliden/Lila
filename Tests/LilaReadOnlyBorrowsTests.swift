import XCTest
@testable import LilaCompiler

final class LilaReadOnlyBorrowsTests: XCTestCase {
    private func run(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func assertCompileError(
        _ source: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        validate: (LilaCompileError) -> Void
    ) async {
        do {
            _ = try await run(source)
            XCTFail("Expected compile error, but succeeded", file: file, line: line)
        } catch let err as LilaCompileError {
            validate(err)
        } catch {
            XCTFail("Expected LilaCompileError, got \(error)", file: file, line: line)
        }
    }

    private func assertPointerError(
        _ source: String,
        code expected: LilaPointerDiagnosticCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertCompileError(source, file: file, line: line) { err in
            guard case .pointerError(let actual, _) = err else {
                XCTFail("Expected pointerError(\(expected.rawValue)), got \(err)", file: file, line: line)
                return
            }
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    // MARK: - 1. Immutable-by-Default Parameters Across All Callables

    func testImmutableParametersRejectedAcrossCallables() async {
        // 1. Plain function scalar reassignment
        await assertCompileError("""
        fn inc(n: Int) -> Int {
            n := n + 1
            return n
        }
        fn main() { println(inc(1)) }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("n"))
        }

        // 2. Generic function parameter mutation
        await assertCompileError("""
        fn mutateArr<T>(xs: Array<T>, v: T) -> Int {
            xs.add(v)
            return xs.count()
        }
        fn main() {
            let a := [1, 2]
            println(mutateArr(a, 3))
        }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("xs"))
        }

        // 3. Struct field mutation on value parameter
        await assertCompileError("""
        struct Point { x: Int, y: Int }
        fn nudge(p: Point) -> Int {
            p.x := p.x + 1
            return p.x
        }
        fn main() { println(nudge(Point(1, 2))) }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("p"))
        }

        // 4. Object method parameter mutation
        await assertCompileError("""
        object Box {
            public var value: Int := 0
            public mutating fn set(v: Int) { self.value := v }
            public fn badHelper(other: Box) {
                other.set(42)
            }
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("other"))
        }

        // 5. Object initializer parameter mutation
        await assertCompileError("""
        object Box {
            public var value: Int
            public fn init(v: Int) {
                v := v + 1
                self.value := v
            }
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("v"))
        }

        // 6. Object operator parameter mutation
        await assertCompileError("""
        object Num {
            public var v: Int
            public operator +(a: Self, b: Self) -> Self {
                a.v := a.v + b.v
                return a
            }
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("a"))
        }

        // 7. Union method parameter mutation
        await assertCompileError("""
        union Tag = | A(n: Int) {
            public fn bump(x: Int) -> Int {
                x := x + 1
                return x
            }
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("x"))
        }

        // 8. `where` helper parameter mutation
        await assertCompileError("""
        fn outer(v: Int) -> Int {
            return helper(v)
        } where {
            fn helper(x: Int) -> Int {
                x := x + 1
                return x
            }
        }
        fn main() { println(outer(5)) }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("x"))
        }

        // 9. Closure parameter mutation
        await assertCompileError("""
        fn main() {
            let f := @pure fn(x: Int) -> Int {
                x := x + 1
                return x
            }
            println(f(1))
        }
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("x"))
        }

        // 10. Passing immutable value parameter to `local mut ptr` -> LP004
        await assertPointerError("""
        struct Data { v: Int }
        fn mutate(d: local mut ptr Data) { d.v := 9 }
        fn wrapper(d: Data) { mutate(mut d) }
        fn main() { wrapper(Data(v: 1)) }
        """, code: .LP004)
    }

    // MARK: - 2. Explicit Local Mutable Copy & Pointer Parameters Still Work

    func testExplicitLocalCopyAndPointerParameterMutation() async throws {
        let source = """
        struct Data { v: Int }

        fn doubledCopy(xs: Array<Int>) -> Array<Int> {
            var copy := xs
            copy.add(99)
            return copy
        }

        fn bumpLocalMut(d: local mut ptr Data) {
            d.v := d.v + 10
        }

        fn bumpMultipleMut(d: multiple mut ptr Data) {
            d.v := d.v + 20
        }

        fn consumeAndMutate(takes d: single mut ptr Data) -> Int {
            d.v := d.v + 30
            return d.v
        }

        fn main() {
            let orig := [1, 2]
            let modified := doubledCopy(orig)
            println(orig.count())
            println(modified.count())

            var d := Data(v: 1)
            bumpLocalMut(mut d)
            println(d.v)

            var mp: multiple mut ptr Data := Data(v: 2)
            bumpMultipleMut(mut mp)
            println(mp.v)

            var sp: single mut ptr Data := Data(v: 3)
            println(consumeAndMutate(takes sp))
        }
        """
        try await assertEqualAsync(try await run(source), "2\n3\n11\n22\n33\n")

        // Rebinding a pointer parameter itself is still rejected
        await assertCompileError("""
        struct Data { v: Int }
        fn rebind(takes d: single mut ptr Data) {
            d := Data(v: 9)
        }
        fn main() {}
        """) { err in
            XCTAssertEqual(err, .cannotAssignToImmutableVariable("d"))
        }
    }

    // MARK: - 3. Automatic Read-Only Borrowing & Exclusivity (LP007)

    func testMultipleSimultaneousReadOnlyBorrowsAllowed() async throws {
        let source = """
        @pure
        fn sumTwo(a: Array<Int>, b: Array<Int>) -> Int {
            var total := 0
            for x in a { total := total + x }
            for y in b { total := total + y }
            return total
        }

        @pure
        fn concatSelf(a: String, b: String) -> String = a ++ "-" ++ b

        object Bag {
            public var items: Array<Int>
            public fn countWith(other: Bag) -> Int = self.items.count() + other.items.count()
            public fn compareWith(other: Array<Int>) -> Bool = self.items.count() == other.count()
        }

        fn main() {
            var xs := [1, 2, 3]
            println(sumTwo(xs, xs))

            let s := "hi"
            println(concatSelf(s, s))

            var bag := Bag(items: [10, 20])
            println(bag.countWith(bag))
            println(bag.compareWith(bag.items))
        }
        """
        try await assertEqualAsync(try await run(source), "12\nhi-hi\n4\ntrue\n")
    }

    func testConflictingBorrowedAccessRejectedWithLP007() async throws {
        // 1. Mutating receiver overlaps addressable borrowed argument (`arr.appendAll(arr)`)
        await assertPointerError("""
        object List {
            public var items: Array<Int>
            public mutating fn appendAll(other: List) {
                for x in other.items {
                    self.items.add(x)
                }
            }
        }
        fn main() {
            var a := List(items: [1, 2])
            a.appendAll(a)
        }
        """, code: .LP007)

        // 2. Mutating receiver overlaps borrowed field of itself (`box.appendFrom(box.items)`)
        await assertPointerError("""
        object Holder {
            public var items: Array<Int>
            public mutating fn appendFrom(src: Array<Int>) {
                for x in src {
                    self.items.add(x)
                }
            }
        }
        fn main() {
            var h := Holder(items: [1, 2])
            h.appendFrom(h.items)
        }
        """, code: .LP007)

        // 3. Exclusive `mut` argument overlaps read-only borrowed argument (`foo(mut arr, arr)`)
        await assertPointerError("""
        fn merge(dst: local mut ptr Array<Int>, src: Array<Int>) {
            for x in src { dst.add(x) }
        }
        fn main() {
            var a := [1, 2]
            merge(mut a, a)
        }
        """, code: .LP007)

        // 4. Scalar field of mutating receiver AND temporary subscript are ALLOWED (not overlapping live borrows)
        let allowed = """
        object Counter {
            public var count: Int
            public mutating fn add(delta: Int) {
                self.count := self.count + delta
            }
        }
        fn main() {
            var c := Counter(count: 5)
            c.add(c.count)
            println(c.count)

            var names: Array<String> := ["alpha", "beta"]
            names.add(names[0])
            println(names.count())
            println(names[2])
        }
        """
        try await assertEqualAsync(try await run(allowed), "10\n3\nalpha\n")
    }

    // MARK: - 4. Mutable Global + @sideEffects(State) Guard

    func testMutableGlobalAliasingGuardWithStateEffect() async throws {
        // Borrowing a mutable global in an @sideEffects(State) call is rejected with LP007
        await assertPointerError("""
        var gItems: Array<Int> := [1, 2, 3]

        @sideEffects(State)
        fn inspectAndMutate(xs: Array<Int>) -> Int {
            gItems.clear()
            return xs.count()
        }

        fn main() {
            println(inspectAndMutate(gItems))
        }
        """, code: .LP007)

        // Borrowing a mutable global via `local ptr` in an @sideEffects(State) call is also rejected with LP007
        await assertPointerError("""
        struct Data { v: Int }
        var gData: Data := Data(v: 1)

        @sideEffects(State)
        fn inspectPtrAndMutate(d: local ptr Data) -> Int {
            gData.v := 99
            return d.v
        }

        fn main() {
            println(inspectPtrAndMutate(gData))
        }
        """, code: .LP007)

        // Safe cases all succeed:
        // - mutable global passed to @pure / @sideEffects(none) / @sideEffects(IO.Console)
        // - immutable `let` global passed to @sideEffects(State)
        // - explicit local snapshot of mutable global passed to @sideEffects(State)
        // - scalar mutable global passed to @sideEffects(State)
        let safeSource = """
        var gItems: Array<Int> := [10, 20, 30]
        let kFixed: Array<Int> := [1, 2]
        var gCount: Int := 7

        @pure
        fn sumAll(xs: Array<Int>) -> Int {
            var s := 0
            for x in xs { s := s + x }
            return s
        }

        @sideEffects(State)
        fn inspectWithState(xs: Array<Int>) -> Int {
            gCount := gCount + 1
            return xs.count()
        }

        @sideEffects(State)
        fn bumpScalar(n: Int) -> Int {
            gCount := gCount + n
            return gCount
        }

        fn main() {
            println(sumAll(gItems))
            println(inspectWithState(kFixed))
            let snap := gItems
            println(inspectWithState(snap))
            println(bumpScalar(gCount))
        }
        """
        try await assertEqualAsync(try await run(safeSource), "60\n2\n3\n18\n")
    }

    // MARK: - 5. IR Pass-Mode Metadata & Zero Callee Drop on Borrowed Parameters

    func testIRParamPassModesAndNoCalleeDropOnBorrowedParams() throws {
        let source = """
        struct Pair { a: Int, b: Int }
        object Box {
            public var v: Int
            public fn read() -> Int = self.v
            public mutating fn bump(d: Int) { self.v := self.v + d }
        }
        @sideEffects(none)
        synchronized object SyncBox {
            isolated var v: Int := 0
            public fn get() -> Int = self.v
        }
        union Opt2 = | Empty | Val(n: Int)

        fn inspect(
            n: Int,
            s: String,
            xs: Array<Int>,
            p: Pair,
            b: Box,
            u: Opt2,
            sb: SyncBox,
            lp: local ptr Pair,
            lmp: local mut ptr Pair,
            takes sp: single ptr Pair,
            mp: multiple ptr Pair
        ) -> Int {
            lmp.a := lmp.a + 1
            return n + xs.count() + p.a + b.v + sb.get() + lp.b + sp.a + mp.b
        }

        fn main() {
            let p := Pair(1, 2)
            var p2 := Pair(3, 4)
            let sp: single ptr Pair := Pair(5, 6)
            let mp: multiple ptr Pair := Pair(7, 8)
            var b := Box(v: 3)
            b.bump(1)
            let sb := SyncBox()
            println(inspect(0, "ok", [10], p, b, Opt2.Empty, sb, p, mut p2, takes sp, mp) + b.read())
        }
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: [LilaParsedFile(name: "main.lila", statements: parsed)],
            requireEntryFile: false
        )
        let ir = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)
        guard let fnID = ir.funcIDByName["inspect"] else {
            return XCTFail("Expected function 'inspect' in IR module")
        }
        let fn = ir.functions[fnID]
        XCTAssertEqual(fn.params.map(\.passMode), [
            .byValue,        // n: Int
            .borrowReadOnly, // s: String
            .borrowReadOnly, // xs: Array<Int>
            .borrowReadOnly, // p: Pair
            .borrowReadOnly, // b: Box
            .borrowReadOnly, // u: Opt2
            .byValue,        // sb: SyncBox (synchronized object)
            .borrowReadOnly, // lp: local ptr Pair (unified with read-only borrows)
            .borrowMutable,  // lmp: local mut ptr Pair (unified with mutable borrows)
            .ownedTransfer,  // takes sp: single ptr Pair
            .sharedPointer,  // mp: multiple ptr Pair
        ])

        // Verify object method `self` aligns onto the same borrow pass modes
        if let boxOID = ir.objectIDByName["Box"],
           let readID = ir.objects[boxOID].methods["read"]?.funcID,
           let bumpID = ir.objects[boxOID].methods["bump"]?.funcID {
            XCTAssertEqual(ir.functions[readID].params.first?.passMode, .borrowReadOnly)
            XCTAssertEqual(ir.functions[bumpID].params.first?.passMode, .borrowMutable)
        } else {
            XCTFail("Expected Box.read and Box.bump in IR module")
        }

        // Verify `inspect` emits a drop ONLY for `takes sp` (ownedTransfer) and NOT for borrowed parameters.
        let dropRegs: [IRReg] = fn.blocks.flatMap(\.instructions).compactMap { inst in
            switch inst {
            case .dropValue(let reg), .dropIfLive(let reg, _): return reg
            default: return nil
            }
        }
        XCTAssertEqual(dropRegs.count, 1, "Only the owned `takes sp` parameter should be dropped inside `inspect`")
        let dumped = ir.dump()
        XCTAssertTrue(dumped.contains("borrow xs:"), "IR dump should annotate read-only borrowed value params")
        XCTAssertTrue(dumped.contains("borrow lp:"), "IR dump should annotate local ptr as read-only borrow")
        XCTAssertTrue(dumped.contains("mut borrow lmp:"), "IR dump should annotate local mut ptr as mutable borrow")
        XCTAssertTrue(dumped.contains("takes sp:"), "IR dump should annotate single ptr as owned transfer")
    }

    // MARK: - 6. Deterministic `deinit` for Temporary Arguments & Comptime Consistency

    func testTemporaryResourceDeinitDirectInvocationAndComptime() async throws {
        let source = """
        struct Res {
            id: Int
            deinit {
                print("drop:")
                println(id)
            }
        }

        @sideEffects(IO.Console)
        fn peek(r: Res) -> Int {
            print("peek:")
            println(r.id)
            return r.id
        }

        @pure
        comptime fn sumComptime(xs: Array<Int>) -> Int {
            var total := 0
            for x in xs { total := total + x }
            return total
        }

        fn main() {
            let a := peek(Res(id: 1))
            print("after1:")
            println(a)

            let inv := invocation peek(Res(id: 2))
            println("beforeExec")
            let b := execute(takes inv)
            print("after2:")
            println(b)

            let ct := comptime sumComptime([4, 5, 6])
            print("ct:")
            println(ct)
        }
        """
        let expected = """
        peek:1
        drop:1
        after1:1
        beforeExec
        peek:2
        drop:2
        after2:2
        ct:15
        """ + "\n"
        try await assertEqualAsync(try await run(source), expected)
    }
}
